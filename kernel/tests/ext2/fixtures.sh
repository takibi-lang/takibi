#!/bin/sh
# GitHub issue #1801: the EL0 fixture runner. Both kernels run it: the test
# kernel from /etc/init.sh (the fixtures view), the production image from the
# fixture disk's sysinit inside kernelcheck-dma-qemu. Every fixture
# prints one result line, and the last line names how many passed. The host
# (scripts/production_fixtures_verdict.py) fails the lane on any FAILED line,
# a missing end line, or a count that disagrees with the fixtures it saw.
PATH=/bin:/usr/bin
passed=0
failed=0

report() {
    if [ "$2" -eq 0 ]; then
        echo "fixture $1: ok"
        passed=$((passed + 1))
    else
        echo "fixture $1: FAILED"
        failed=$((failed + 1))
    fi
}

# ext2 create, write, read back and unlink through ordinary EL0 system calls.
fixture_ext2_roundtrip() {
    path=/fixture-roundtrip.txt
    echo "takibi fixture" > "$path" || return 1
    [ "$(cat "$path")" = "takibi fixture" ] || return 1
    rm "$path" || return 1
    [ ! -e "$path" ]
}
fixture_ext2_roundtrip
report ext2-roundtrip $?

# A planted failure for the lane's own control (never set on a land).
if [ -e /etc/fixture-fail ]; then
    false
    report planted-failure $?
fi

if [ "$failed" -eq 0 ]; then
    echo "fixtures: end $passed ok"
else
    echo "fixtures: end $passed ok $failed failed"
    exit 1
fi
