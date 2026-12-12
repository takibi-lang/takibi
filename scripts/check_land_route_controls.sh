#!/usr/bin/env bash
# GitHub issue #1687: land.sh's route decision on planted ranges. A lock-only
# range takes the lock route; one kernel or script file beside hardware.lock
# sends it through the full allcheck (scripts/land_route.sh --controls).
exec bash "$(dirname "${BASH_SOURCE[0]}")/land_route.sh" --controls
