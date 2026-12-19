#!/usr/bin/env python3
"""Split the test suite into the gate tier and the integration tier.

The gate runs fully parallel and must not depend on time. The integration tier holds every test
that drives real time or real I/O: an AetherEngine, a player host, an AVPlayer, the HLS engine, or
a loopback origin or listener. On a parallel runner such a test can wait tens of seconds for its
turn, and any engine clock shorter than that decides the result (36 of 60 main CI runs red from
2026-12-14 to 12-19, nearly all of them this way). CI runs that tier with a narrow width instead.

A test file is integration when its code (comments and strings stripped) matches one of
INTEGRATION_PATTERNS. A type counts as integration when any integration file declares or extends
it, so a suite split over several files stays in one tier. Free `@Test` functions are classified
by their own file. Nothing is listed by hand: a new test lands in its tier by what it uses.

Usage:
  test-tiers.py list            counts and the integration names, for a reader
  test-tiers.py filter          one regex matching every integration test id (for --filter/--skip)
  test-tiers.py check           fails when the regex is empty or a name is ambiguous

Stdlib only, so it runs on the ubuntu docs job too.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "Tests" / "AetherEngineTests"
MODULE = "AetherEngineTests"

INTEGRATION_PATTERNS = [
    r"\bAetherEngine\s*\(",
    r"\bNativeAVPlayerHost\b",
    r"\bAVPlayer\s*\(",
    r"\bAVQueuePlayer\s*\(",
    r"\bSoftwarePlaybackHost\s*\(",
    r"\bHLSVideoEngine\s*\(",
    r"\bHLSLocalServer\b",
    r"\b(CannedHTTPOrigin|HeldHTTPOrigin|KeepAliveRangeOrigin|LoopbackListener|LoopbackSOCKS5Proxy"
    r"|ProbeHTTPTestOrigin|PythonOrigin|RangeFilesOrigin|TimelineOrigin\w*|GatedHLSOrigin)\b",
    r"\bNWListener\b",
    r"\bURLSession\b",
    # Components with clocks of their own: serve waits, cut watchdogs, still budgets, request admission.
    r"\b(VideoSegmentProvider|HLSSegmentProducer|FrameExtractor|OriginRequestBudget|LiveRecordingWriter)\s*\(",
]
INTEGRATION = re.compile("|".join(INTEGRATION_PATTERNS))

TYPE_DECL = re.compile(
    r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final|open)\s+)*"
    r"(?:class|struct|enum|actor)\s+([A-Za-z_]\w*)", re.M)
EXTENSION = re.compile(r"^(?:(?:public|internal|private|fileprivate)\s+)*extension\s+([A-Za-z_]\w*)", re.M)
FREE_TEST = re.compile(r"^@Test\b[^\n]*?\bfunc\s+([A-Za-z_]\w*)", re.M)


# One pass, so a string holding "/*" (a Content-Range "bytes 0-3/*") is not read as a comment start.
TOKEN = re.compile(r'"""(?:.|\n)*?"""|"(?:\\.|[^"\\\n])*"|/\*.*?\*/|//[^\n]*', re.S)


def strip_comments_and_strings(src: str) -> str:
    return TOKEN.sub(lambda m: '""' if m.group(0).startswith('"') else " ", src)


def classify(root: pathlib.Path):
    """Integration type names, free integration test functions, and all top-level names seen."""
    integration_types, gate_types = set(), set()
    integration_free, gate_free = set(), set()
    for path in sorted(root.glob("*.swift")):  # Support/ holds helpers, not tests
        code = strip_comments_and_strings(path.read_text())
        names = set(TYPE_DECL.findall(code)) | set(EXTENSION.findall(code))
        free = set(FREE_TEST.findall(code))
        if INTEGRATION.search(code):
            integration_types |= names
            integration_free |= free
        else:
            gate_types |= names
            gate_free |= free
    return integration_types, gate_types - integration_types, integration_free, gate_free


def regex(types, free) -> str:
    alternatives = sorted(types)
    parts = []
    if alternatives:
        parts.append(rf"{MODULE}\.({'|'.join(alternatives)})(/|\.|$)")
    if free:
        parts.append(rf"{MODULE}\.({'|'.join(sorted(free))})\(")
    return "|".join(parts)


def main(argv):
    mode = argv[1] if len(argv) > 1 else "list"
    integration_types, gate_types, integration_free, gate_free = classify(ROOT)
    if mode == "filter":
        print(regex(integration_types, integration_free))
        return 0
    if mode == "check":
        shared = integration_free & gate_free
        if not integration_types:
            print("test-tiers: no integration tests found, the patterns no longer match", file=sys.stderr)
            return 1
        if shared:
            print(f"test-tiers: free @Test names in both tiers: {sorted(shared)}", file=sys.stderr)
            return 1
        print(f"test-tiers: {len(integration_types)} integration types, {len(gate_types)} gate types")
        return 0
    print(f"integration types: {len(integration_types)}, free tests: {len(integration_free)}")
    print(f"gate types: {len(gate_types)}, free tests: {len(gate_free)}")
    for name in sorted(integration_types):
        print("  " + name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
