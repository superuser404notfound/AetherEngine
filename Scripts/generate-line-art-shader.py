#!/usr/bin/env python3
"""Generates the line-art scaler's networks from Anime4K's GLSL (https://github.com/bloc97/Anime4K, MIT).

    python3 -I Scripts/generate-line-art-shader.py <Anime4K checkout>/glsl

Writes one Swift file per network under Sources/AetherEngine/Video/Metal/LineArt/, each an extension of
`LineArtNetwork` holding the Metal source and the pass graph. The files are checked in; rerun this only
to pick up a new revision of the shaders.

Each mpv hook pass becomes one inline Metal function: the convolutions run in half precision on
rgba16Float textures at the source size, weights unchanged. Kernels run those functions (`kernel_groups`):
passes that read the same textures share one kernel with one output each, and an upscale network's
residual passes run inside its output kernels (`FrameChainShaderSource.lineArtOutput`, which adds the
bilinear source as the GLSL's depth-to-space pass does), so no residual texture is written. A restore
network's last pass adds its input back, so it writes the restored picture. The kernels in `BLOCKS`
compute a block of neighbouring samples per thread, so the samples share their reads. The output is the
same, bit for bit, as one kernel per pass and one sample per thread.
"""
import os
import re
import sys

OUT_DIR = os.path.join(os.path.dirname(__file__), '..', 'Sources', 'AetherEngine', 'Video', 'Metal', 'LineArt')
REVISION = '7684e9586f8dcc738af08a1cdceb024cc184f426'

# (Swift name, path under glsl/, kind). VL and UL are left out: VL alone took 96 ms a frame for 1080p on
# an A15, past any frame budget.
NETWORKS = [
    (f'{family}{size}', f'{folder}/Anime4K_{stem}_{size}.glsl', kind)
    for family, folder, stem, kind in [
        ('upscale', 'Upscale', 'Upscale_CNN_x2', 'upscale'),
        ('upscaleDenoise', 'Upscale+Denoise', 'Upscale_Denoise_CNN_x2', 'upscale'),
        ('restore', 'Restore', 'Restore_CNN', 'restore'),
        ('restoreSoft', 'Restore', 'Restore_CNN_Soft', 'restore'),
    ]
    for size in ['S', 'M', 'L']
]

# Samples one thread writes, as (width, height), by network and kernel index; every kernel not listed writes
# one. A 2x2 block of a 3x3 convolution reads 16 samples for 4 outputs instead of 36.
#
# The shapes are measured, not derived: under fast math the Metal compiler may group a pass's sum
# differently in a block, and that moves bits. Each shape here is the fastest one that kept them on an
# M1 Max (macOS 27.3). `LineArtFusedKernelTests` fails for a shape that does not on the GPU it runs on; use a
# smaller block for that kernel then. Not listed because no block helped or none was exact: the L networks'
# pairs of 16-channel passes (out of registers) and the small restore networks' last pass.
BLOCKS = {
    'restoreS': {0: (1, 2), 1: (2, 2), 2: (2, 2)},
    'restoreSoftS': {0: (1, 2), 1: (2, 2), 2: (2, 2)},
    'upscaleS': {0: (1, 2), 1: (2, 2), 2: (2, 1)},
    'upscaleDenoiseS': {0: (1, 2), 1: (2, 2), 2: (2, 2)},
    'restoreM': {0: (1, 2), 1: (2, 1), 2: (2, 2), 3: (2, 2), 4: (2, 1), 5: (2, 1), 6: (2, 1)},
    'restoreSoftM': {0: (1, 2), 1: (2, 1), 2: (2, 1), 3: (2, 2), 4: (2, 2), 5: (2, 1), 6: (2, 2)},
    'upscaleM': {0: (1, 2), 1: (2, 2), 2: (2, 1), 3: (2, 1), 4: (2, 2), 5: (2, 2), 6: (2, 1)},
    'upscaleDenoiseM': {0: (1, 2), 1: (2, 2), 2: (2, 2), 3: (2, 2), 4: (2, 2), 5: (1, 2), 6: (1, 2)},
    'restoreL': {0: (2, 2)},
    'restoreSoftL': {0: (2, 1)},
    'upscaleL': {0: (2, 2)},
    'upscaleDenoiseL': {0: (2, 2)},
}

PRELUDE = """#include <metal_stdlib>
using namespace metal;

static inline half4x4 la_m4(float a, float b, float c, float d, float e, float f, float g, float h,
                            float i, float j, float k, float l, float m, float n, float o, float p) {
    return half4x4(half4(a, b, c, d), half4(e, f, g, h), half4(i, j, k, l), half4(m, n, o, p));
}

static inline half4 la_read(texture2d<half, access::read> t, int2 g, int2 lim, float2 o) {
    return t.read(uint2(clamp(g + int2(o), int2(0), lim)));
}

// Set where the picture's width or height is odd, so a 2x2 block can reach past its edge (LineArtKernels).
constant bool partialBlocks [[function_constant(1)]];
"""


def parse(path):
    header, passes, cur = [], [], None
    for line in open(path):
        if line.startswith('//!DESC'):
            cur = {'desc': line[7:].strip(), 'binds': [], 'save': None, 'lines': []}
            passes.append(cur)
        elif cur is None:
            if line.startswith('//'):
                header.append(line[2:].rstrip('\n').strip())
            elif not line.strip() and header and header[-1]:
                header.append('')
        elif line.startswith('//!BIND'):
            cur['binds'].append(line.split()[1])
        elif line.startswith('//!SAVE'):
            cur['save'] = line.split()[1]
        elif not line.startswith('//!'):
            cur['lines'].append(line.rstrip('\n'))
    return header, passes


def multiply_adds(desc):
    """Per source pixel, from the pass name: Conv-<out>x<k>x<k>x<in>."""
    m = re.search(r'Conv-(\d+)x(\d+)x(\d+)x(\d+)$', desc)
    assert m, f'not a convolution: {desc}'
    out, kh, kw, inp = map(int, m.groups())
    return out * kh * kw * inp


def conv_text(p, name):
    """The pass's GLSL body in Metal, still ending in `return <value>;`."""
    text = "\n".join(p['lines'])
    text = re.sub(r'vec4 hook\(\)\s*\{', '{', text)
    text = text.replace('mat4(', 'la_m4(').replace('vec4', 'half4').replace('vec2(x_off', 'float2(x_off')
    text = text.replace(', 0.0))', ', 0.0h))')
    assert 'vec' not in text and 'mat' not in text.replace('la_m4', ''), f'untranslated GLSL in {name}'
    assert len(re.findall(r'\breturn\b', text)) == 1, f'{name}: one return expected'
    return text


def conv_function(fname, p, text):
    """One convolution as an inline function that returns its value at `gid`."""
    defines = []
    for b in p['binds']:
        defines.append(f"    #define {b}_texOff(o) la_read({b}, g, lim, o)")
        defines.append(f"    #define {b}_tex(pos) {b}.read(gid)")
    params = [f"texture2d<half, access::read> {b}" for b in p['binds']] + ["int2 g", "int2 lim", "uint2 gid"]
    macros = sorted(set(re.findall(r'#define (go?_\d+)', text)))
    undef = ("".join(f"    #undef {b}_texOff\n    #undef {b}_tex\n" for b in p['binds'])
             + "".join(f"#undef {m}\n" for m in macros))
    return (f"static inline half4 {fname}({', '.join(params)}) {{\n" + "\n".join(defines) + "\n" + text + "\n"
            + undef + "}\n")


def call(name, i, p):
    return f"{name}_c{i}({', '.join(p['binds'] + ['g', 'lim', 'gid'])})"


def kernel_groups(convs, residuals):
    """The kernels in dispatch order, as lists of pass indices.

    - The passes that make an upscale network's residuals run inside its output kernels: those read the
      residuals only at their own sample, so the residual textures are never written.
    - Consecutive passes that read the same textures run as one kernel with one output each (the L
      networks' pairs): the shared samples are read once.

    Each pass keeps its own function and arithmetic. Folding a 3x3 pass into the 1x1 pass after it (an M
    network's last two) is not done: it moved up to 1 code in 0.1 to 1.3% of samples, so the two passes'
    arithmetic does not survive being compiled as one expression.
    """
    groups = []
    for i, p in enumerate(convs):
        if p['save'] in residuals:
            continue
        if groups:
            last = groups[-1]
            first = convs[last[0]]
            if p['binds'] == first['binds'] and not {convs[k]['save'] for k in last} & set(p['binds']):
                last.append(i)
                continue
        groups.append([i])
    return groups


def group_kernel(kname, name, convs, group):
    inputs = convs[group[0]]['binds']
    args = [f"texture2d<half, access::read> {b} [[texture({i})]]" for i, b in enumerate(inputs)]
    args += [f"texture2d<half, access::write> out{n} [[texture({len(inputs) + n})]]" for n in range(len(group))]
    args.append("uint2 gid [[thread_position_in_grid]]")
    body = ["    if (gid.x >= out0.get_width() || gid.y >= out0.get_height()) return;",
            "    const int2 g = int2(gid);",
            "    const int2 lim = int2(out0.get_width() - 1, out0.get_height() - 1);"]
    body += [f"    out{n}.write({call(name, i, convs[i])}, gid);" for n, i in enumerate(group)]
    return f"kernel void {kname}({', '.join(args)}) {{\n" + "\n".join(body) + "\n}\n", inputs


def tap_half(macro_body, name):
    """Which half of the sample a `go_` macro takes: 'p' for max(v, 0), 'n' for max(-v, 0), 's' for v."""
    if 'max(' not in macro_body:
        assert '-(' not in macro_body, f'{name}: unknown tap {macro_body}'
        return 's'
    return 'n' if 'max(-' in macro_body else 'p'


def tap_function(fname, p, text):
    """A 3x3 pass as an inline function of its taps, for a kernel that shares them between samples.
    Returns the function and its taps as (half, x, y), x and y 0...2, in the order the pass adds them up."""
    assert len(p['binds']) == 1, f'{fname}: a block kernel reads one texture'
    halves = {n: tap_half(body, fname) for n, body in re.findall(r'#define (go_\d+)\(x_off, y_off\) (.*)', text)}
    taps = []

    def tap(m):
        key = (halves[m.group(1)], int(float(m.group(2))) + 1, int(float(m.group(3))) + 1)
        assert key not in taps and max(key[1:]) <= 2 and min(key[1:]) >= 0, f'{fname}: not a 3x3 pass'
        taps.append(key)
        return '{}_{}_{}'.format(*key)

    body = re.sub(r'\b(go_\d+)\((-?[\d.]+), (-?[\d.]+)\)', tap, re.sub(r'#define .*\n', '', text))
    assert len(taps) == 9 * len(halves) and 'go_' not in body and '_tex' not in body, f'{fname}: not a 3x3 pass'
    params = ', '.join('half4 {}_{}_{}'.format(*t) for t in taps)
    # Forced inline: called once per sample of the block, the compiler could otherwise keep it out of line,
    # and under fast math that alone moves bits.
    return f"static inline __attribute__((always_inline)) half4 {fname}({params})\n{body}\n", taps


def block_kernel(kname, name, convs, group, taps, block):
    """`group`'s passes at `block` samples per thread. The samples are read in the order the pass adds its
    taps up (half, then x, then y): the compiler groups a sum by the order its inputs appear, so another
    order moves bits."""
    source = convs[group[0]]['binds'][0]
    bw, bh = block
    args = [f"texture2d<half, access::read> {source} [[texture(0)]]"]
    args += [f"texture2d<half, access::write> out{n} [[texture({1 + n})]]" for n in range(len(group))]
    args.append("uint2 gid [[thread_position_in_grid]]")
    body = [f"    const int2 g = int2(gid) * int2({bw}, {bh});",
            "    const int2 lim = int2(out0.get_width() - 1, out0.get_height() - 1);",
            "    if (g.x > lim.x || g.y > lim.y) return;"]
    order = taps[group[0]]
    assert all(taps[i] == order for i in group), f'{kname}: passes with different taps'
    read = set()
    for half in dict.fromkeys(t[0] for t in order):
        for x in range(bw + 2):
            for y in range(bh + 2):
                v = f"s_{x}_{y}"
                if v not in read:
                    read.add(v)
                    body.append(f"    const half4 {v} = {source}.read(uint2(clamp(g + int2({x - 1}, {y - 1}), int2(0), lim)));")
                if half != 's':
                    body.append(f"    const half4 {half}_{x}_{y} = max({'-' if half == 'n' else ''}{v}, 0.0h);")
    samples = [(x, y) for x in range(bw) for y in range(bh)]
    for n, i in enumerate(group):
        for x, y in samples:
            values = ', '.join(f"{h}_{tx + x}_{ty + y}" for h, tx, ty in order)
            body.append(f"    const half4 r{n}_{x}_{y} = {name}_c{i}({values});")
    # A block at the right or bottom edge of an odd-sized picture reaches past it. Its samples out there write
    # the neighbour inside again instead: same value, same place. `partialBlocks` compiles that away for an
    # even-sized picture, where it cost a third to a half of what the blocks save. Writes under a condition
    # cost about as much there, and slowed the L networks as well.
    if bw > 1:
        body.append("    const int inX = partialBlocks ? min(1, lim.x - g.x) : 1;")
    if bh > 1:
        body.append("    const int inY = partialBlocks ? min(1, lim.y - g.y) : 1;")
    for n in range(len(group)):
        for x, y in samples:
            value = f"r{n}_{x}_{y}"
            if y:
                value = f"(inY ? {value} : r{n}_{x}_0)"
            if x:
                value = f"(inX ? {value} : {f'(inY ? r{n}_0_1 : r{n}_0_0)' if y else f'r{n}_0_0'})"
            at = f"int2({'inX' if x else 0}, {'inY' if y else 0})"
            body.append(f"    out{n}.write({value}, uint2(g + {at}));")
    return f"kernel void {kname}({', '.join(args)}) {{\n" + "\n".join(body) + "\n}\n", [source]


def residual_function(name, convs, residuals, texts):
    """The residuals at one source sample, for the output kernels FrameChain appends
    (`FrameChainShaderSource.lineArtOutput`), and the two macros those kernels use. One residual adds the
    same value to R, G and B (S, M); three add one each (L)."""
    roots = [next(i for i, p in enumerate(convs) if p['save'] == r) for r in residuals]
    for i in roots:
        readers = [j for j, p in enumerate(convs) if convs[i]['save'] in p['binds']]
        assert not readers, f'{convs[i]["save"]} is read by another pass'
    inputs = []
    for i in roots:
        inputs += [b for b in convs[i]['binds'] if b not in inputs]
    assert 'MAIN' not in inputs, 'a residual pass reads only features'
    calls = [call(name, i, convs[i]) for i in roots]
    if len(roots) == 1:
        lines = [f"    r = {calls[0]};", "    rg = r;", "    rb = r;"]
    else:
        assert len(roots) == 3, 'a depth-to-space step reads one or three residuals'
        lines = [f"    r = {calls[0]};", f"    rg = {calls[1]};", f"    rb = {calls[2]};"]
    params = [f"texture2d<half, access::read> {b}" for b in inputs]
    fn = (f"static inline void {name}_residuals({', '.join(params)}, int2 g, int2 lim, uint2 gid, "
          f"thread half4 &r, thread half4 &rg, thread half4 &rb) {{\n" + "\n".join(lines) + "\n}\n")
    slots = ", ".join(f"texture2d<half, access::read> {b} [[texture({4 + i})]]" for i, b in enumerate(inputs))
    macros = (f"#define LA_FEATURE_TEXTURES {slots}\n"
              f"#define LA_RESIDUALS(r, rg, rb) {name}_residuals({', '.join(inputs)}, g, lim, gid, r, rg, rb)\n")
    return fn + "\n" + macros, inputs


def swift_strings(items):
    return "[" + ", ".join(f'"{x}"' for x in items) + "]"


def generate(name, path, kind):
    header, passes = parse(path)
    convs = passes[:-1] if kind == 'upscale' else passes
    macs = sum(multiply_adds(p['desc']) for p in convs)
    texts = [conv_text(p, f"{name}_c{i}") for i, p in enumerate(convs)]
    residuals = []
    if kind == 'upscale':
        last = passes[-1]
        assert last['desc'].endswith('Depth-to-Space'), f'{path}: the last pass is not depth-to-space'
        residuals = [b for b in last['binds'] if b != 'MAIN']
    else:
        assert convs[-1]['save'] == 'MAIN' and 'MAIN' in convs[-1]['binds'], \
            f'{path}: a restore network ends in a pass that adds its input back'
    groups = kernel_groups(convs, residuals)
    blocks = BLOCKS.get(name, {})
    assert all(n < len(groups) for n in blocks), f'{name}: a block shape for a kernel it does not have'
    in_block = {i for n in blocks for i in groups[n]}
    functions, taps = [], {}
    for i, p in enumerate(convs):
        if i in in_block:
            text, taps[i] = tap_function(f"{name}_c{i}", p, texts[i])
        else:
            text = conv_function(f"{name}_c{i}", p, texts[i])
        functions.append(text)
    kernels, entries = [], []
    for n, group in enumerate(groups):
        kname = f"{name}_k{n}"
        if n in blocks:
            text, inputs = block_kernel(kname, name, convs, group, taps, blocks[n])
        else:
            text, inputs = group_kernel(kname, name, convs, group)
        kernels.append(text)
        outputs = [convs[i]['save'] for i in group]
        block = f", block: ({blocks[n][0]}, {blocks[n][1]})" if n in blocks else ""
        entries.append(f'.init(kernel: "{kname}", inputs: {swift_strings(inputs)}, '
                       f'outputs: {swift_strings(outputs)}{block})')
    if kind == 'upscale':
        text, out_inputs = residual_function(name, convs, residuals, texts)
        kernels.append(text)
        tail = f'isUpscale: true, outputInputs: {swift_strings(out_inputs)}'
    else:
        tail = 'isUpscale: false, outputInputs: []'
    relative = os.path.relpath(path, os.path.dirname(os.path.dirname(path)))
    license_text = "\n".join("/// " + l if l else "///" for l in header)
    metal = PRELUDE + "\n" + "\n".join(functions) + "\n" + "\n".join(kernels)
    graph_text = ",\n            ".join(entries)
    swift = f"""// Generated by Scripts/generate-line-art-shader.py from Anime4K {REVISION}
// glsl/{relative}. Do not edit by hand.

/// Anime4K's {os.path.basename(path)[:-5]}, one inline function per mpv hook pass, weights unchanged, and
/// the kernels that run them (see the generator for how passes are fused
/// and which kernels write a block of samples per thread).
/// The original notice:
///
{license_text}
extension LineArtNetwork {{
    static let {name} = LineArtNetwork(
        name: "{name}", multiplyAdds: {macs},
        passes: [
            {graph_text}
        ],
        {tail},
        source: #\"\"\"
{metal}\"\"\"#)
}}
"""
    file_name = f"LineArtNetwork+{name[0].upper()}{name[1:]}.swift"
    open(os.path.join(OUT_DIR, file_name), 'w').write(swift)
    print('wrote', file_name, f'({len(convs)} passes in {len(entries)} kernels'
          f'{" + output" if kind == "upscale" else ""}, {macs} multiply-adds per pixel)')


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    for name, rel, kind in NETWORKS:
        generate(name, os.path.join(sys.argv[1], rel), kind)


if __name__ == '__main__':
    main()
