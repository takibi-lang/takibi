#!/usr/bin/env bash
# GitHub issue #1687: land.sh's route decision on planted ranges. A lock-only
# range takes the lock route; one kernel or script file beside hardware.lock
# sends it through the full allcheck (scripts/land_route.sh --controls).
# It reads land.sh-adjacent machinery, so it clears the land variables (#1389).
unset TAKIBI_LAND_ALLCHECK TAKIBI_LANE_TIMING_DIR TAKIBI_AWAIT_TIMING_LANE TAKIBI_RESOURCE_LEASE_HELD
unset TAKIBI_LANE_CACHE_TESTED TAKIBI_LANE_CACHE_DIR TAKIBI_LAND_FULL
. "$(dirname "${BASH_SOURCE[0]}")/land_route.sh"
n=$(land_route_controls) || exit 1
echo "PASS land-route: $n planted ranges routed as expected, lock lanes listed"
