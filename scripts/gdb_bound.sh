#!/usr/bin/env bash
# Name an expired gdb time bound as what it is (GitHub issue #1832).
#
# `timeout` ends a gdb that is waiting in `continue` with SIGTERM, and gdb's
# last words are then "Cannot execute this command while the target is
# running." That is gdb failing to clean up on its way out. It reads like a
# debugger that attached to a guest already running, and #1832 was pursued as
# that. Only the exit status tells the two apart, so a runner keeps it and
# asks here before it reports what gdb did not do.
#
# gdb_bound_expired LABEL STATUS BOUND GDB_LOG UART_LOG
#   returns 1 when STATUS is not `timeout`'s; otherwise reports and returns 0.
gdb_bound_expired() {
    local label="$1" status="$2" bound="$3" gdb_log="$4" uart_log="$5"
    # 124: ended by SIGTERM. 137: needed SIGKILL (timeout -k).
    [ "$status" -eq 124 ] || [ "$status" -eq 137 ] || return 1
    echo "FAIL $label: gdb's host-time bound of ${bound}s expired while it waited for the guest to reach a breakpoint" >&2
    echo "  gdb had attached to a halted guest if its log shows a stop address; its final \"target is running\" is only its exit under SIGTERM" >&2
    echo "  gdb's last breakpoint: $(grep -E '^Breakpoint [0-9]+ at|hit Breakpoint' "$gdb_log" 2>/dev/null | tail -n 1)" >&2
    echo "  the guest's last UART line: $(tail -n 1 "$uart_log" 2>/dev/null | tr -d '\r')" >&2
}
