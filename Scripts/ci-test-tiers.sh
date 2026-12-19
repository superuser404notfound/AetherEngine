#!/usr/bin/env bash
# Runs the already built suite in its two tiers (Scripts/test-tiers.py) and exits non-zero if either
# had a red test. Both tiers always run, so one red gate test does not hide the integration result.
#
#   Scripts/ci-test-tiers.sh [extra swift test args, e.g. --enable-all-traits]
#
# The gate runs at the default width. The integration tier runs AE_INTEGRATION_WIDTH tests at once
# (default 4): a test there drives an engine, a player or a loopback origin on the wall clock, and on a
# fully parallel runner its task could wait tens of seconds for its turn while an engine clock ran out.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
width=${AE_INTEGRATION_WIDTH:-4}
python3 "$here/test-tiers.py" check || exit 1
filter=$(python3 "$here/test-tiers.py" filter)

echo "::group::gate tier (full width)"
swift test --skip-build --skip "$filter" "$@"
gate=$?
echo "::endgroup::"

echo "::group::integration tier (width $width)"
swift test --skip-build --filter "$filter" --experimental-maximum-parallelization-width "$width" "$@"
integration=$?
echo "::endgroup::"

echo "gate exit $gate, integration exit $integration"
[ "$gate" -eq 0 ] && [ "$integration" -eq 0 ]
