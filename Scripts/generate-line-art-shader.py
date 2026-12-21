#!/usr/bin/env python3
"""Generates the line-art scaler's networks from Anime4K's GLSL (https://github.com/bloc97/Anime4K, MIT).

    python3 -I Scripts/generate-line-art-shader.py <Anime4K checkout>/glsl

Writes one Swift file per network under Sources/AetherEngine/Video/Metal/LineArt/, each an extension of
`LineArtNetwork` holding the Metal source and the pass graph. The files are checked in; rerun this only
to pick up a new revision of the shaders.

Each mpv hook pass becomes one Metal compute kernel: the convolutions run in half precision on rgba16Float
textures at the source size, weights unchanged. An upscale network's depth-to-space pass writes the 2x
output and adds the bilinear source, exactly as the GLSL does. A restore network's last pass adds its
input back, so it writes the restored picture.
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

PRELUDE = """#include <metal_stdlib>
using namespace metal;

static inline half4x4 la_m4(float a, float b, float c, float d, float e, float f, float g, float h,
                            float i, float j, float k, float l, float m, float n, float o, float p) {
    return half4x4(half4(a, b, c, d), half4(e, f, g, h), half4(i, j, k, l), half4(m, n, o, p));
}

static inline half4 la_read(texture2d<half, access::read> t, int2 g, int2 lim, float2 o) {
    return t.read(uint2(clamp(g + int2(o), int2(0), lim)));
}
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


def conv_kernel(name, p):
    binds = p['binds']
    args = [f"texture2d<half, access::read> {b} [[texture({i})]]" for i, b in enumerate(binds)]
    args.append(f"texture2d<half, access::write> out [[texture({len(binds)})]]")
    args.append("uint2 gid [[thread_position_in_grid]]")
    body = ["    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;",
            "    const int2 g = int2(gid);",
            "    const int2 lim = int2(out.get_width() - 1, out.get_height() - 1);"]
    for b in binds:
        body.append(f"    #define {b}_texOff(o) la_read({b}, g, lim, o)")
        body.append(f"    #define {b}_tex(pos) {b}.read(gid)")
    text = "\n".join(p['lines'])
    text = re.sub(r'vec4 hook\(\)\s*\{', '{', text)
    text = text.replace('mat4(', 'la_m4(').replace('vec4', 'half4').replace('vec2(x_off', 'float2(x_off')
    text = text.replace(', 0.0))', ', 0.0h))')
    text = re.sub(r'return (.*);', r'out.write(\1, gid); return;', text)
    assert 'vec' not in text and 'mat' not in text.replace('la_m4', ''), f'untranslated GLSL in {name}'
    macros = sorted(set(re.findall(r'#define (go?_\d+)', text)))
    undef = "".join(f"    #undef {b}_texOff\n    #undef {b}_tex\n" for b in binds) + "".join(f"#undef {m}\n" for m in macros)
    return f"kernel void {name}({', '.join(args)}) {{\n" + "\n".join(body) + "\n" + text + "\n" + undef + "}\n"


def depth_to_space_kernel(name, residuals):
    """One residual texture adds the same value to R, G and B (S, M); three add one each (L)."""
    args = "".join(f"                      texture2d<half, access::read> r{i} [[texture({i + 1})]],\n"
                   for i in range(len(residuals)))
    i = "(gid.y & 1) * 2 + (gid.x & 1)"
    if len(residuals) == 1:
        value = f"half4(r0.read(gid / 2)[{i}])"
    else:
        assert len(residuals) == 3, 'a depth-to-space step reads one or three textures'
        value = f"half4(r0.read(gid / 2)[{i}], r1.read(gid / 2)[{i}], r2.read(gid / 2)[{i}], r2.read(gid / 2)[{i}])"
    out_index = len(residuals) + 1
    return f"""kernel void {name}(texture2d<half, access::sample> MAIN [[texture(0)]],
{args}                      texture2d<half, access::write> out [[texture({out_index})]],
                      uint2 gid [[thread_position_in_grid]]) {{
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
    out.write({value} + MAIN.sample(bilinear, uv), gid);
}}
"""


def swift_strings(items):
    return "[" + ", ".join(f'"{x}"' for x in items) + "]"


def generate(name, path, kind):
    header, passes = parse(path)
    kernels, graph, macs = [], [], 0
    convs = passes[:-1] if kind == 'upscale' else passes
    for i, p in enumerate(convs):
        kernel = f"{name}_p{i}"
        kernels.append(conv_kernel(kernel, p))
        graph.append(f'.init(kernel: "{kernel}", inputs: {swift_strings(p["binds"])}, output: "{p["save"]}")')
        macs += multiply_adds(p['desc'])
    if kind == 'upscale':
        last = passes[-1]
        assert last['desc'].endswith('Depth-to-Space'), f'{path}: the last pass is not depth-to-space'
        residuals = [b for b in last['binds'] if b != 'MAIN']
        d2s = f"{name}_depthToSpace"
        kernels.append(depth_to_space_kernel(d2s, residuals))
        tail = f'residuals: {swift_strings(residuals)}, depthToSpaceKernel: "{d2s}"'
    else:
        assert convs[-1]['save'] == 'MAIN' and 'MAIN' in convs[-1]['binds'], \
            f'{path}: a restore network ends in a pass that adds its input back'
        tail = 'residuals: [], depthToSpaceKernel: nil'
    relative = os.path.relpath(path, os.path.dirname(os.path.dirname(path)))
    license_text = "\n".join("/// " + l if l else "///" for l in header)
    metal = PRELUDE + "\n" + "\n".join(kernels)
    graph_text = ",\n            ".join(graph)
    swift = f"""// Generated by Scripts/generate-line-art-shader.py from Anime4K {REVISION}
// glsl/{relative}. Do not edit by hand.

/// Anime4K's {os.path.basename(path)[:-5]}, one compute kernel per mpv hook pass, weights unchanged.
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
    print('wrote', file_name, f'({len(convs)} passes, {macs} multiply-adds per pixel)')


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    for name, rel, kind in NETWORKS:
        generate(name, os.path.join(sys.argv[1], rel), kind)


if __name__ == '__main__':
    main()
