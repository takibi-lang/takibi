#!/usr/bin/env python3
"""Controls for check_probe_visit_latch.py: the #853 and #860 shapes reject."""

import contextlib
import io

import check_probe_visit_latch as checker
from control_patch import replace_once
from pass_line import CaseCount, report_pass


def check(tree, status, diagnostic=None):
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        actual = checker.main(tree)
    assert actual == status, output.getvalue()
    if diagnostic:
        assert diagnostic in output.getvalue(), output.getvalue()


def check_windows(tree, diagnostic=None, covered=frozenset(), callers=frozenset()):
    errors, _ = checker.window_errors(tree, covered, callers)
    if diagnostic is None:
        assert not errors, errors
    else:
        assert any(diagnostic in error for error in errors), errors


def main():
    tree, cases = checker.sources(), CaseCount()
    check(tree, 0)
    cases.note()
    occupancy = 'kernel/kernel/occupancy_drain_evidence.tkb'
    # The #853 shape: armed for every peer alike.
    check({**tree, occupancy: replace_once(
        tree[occupancy],
        ' &&\n           peer_tally_count(&occupancy_probe_tally, cpu) == 0;',
        ';')}, 1, 'occupancy_drain_is_armed: armed for every peer alike')
    cases.note()
    asid = 'kernel/kernel/asid_contention_evidence.tkb'
    check({**tree, asid: replace_once(
        tree[asid],
        ' &&\n           peer_tally_count(&asid_probe_tally, cpu) < '
        'ASID_CONTENTION_ROUNDS;', ';')}, 1,
        'asid_contention_is_armed: armed for every peer alike')
    cases.note()
    # GitHub issue #1627: the fd refcount probe moved to the test root's
    # kernel_idle_test_probes with the rest.
    idle = checker.TEST_IDLE
    check({**tree, idle: replace_once(
        tree[idle], 'fd_refcount_contention_is_armed(core_id)',
        'fd_refcount_contention_is_armed(cpu_id())')}, 1, 'pass core_id')
    cases.note()
    test_idle = checker.TEST_IDLE
    check({**tree, test_idle: replace_once(
        tree[test_idle], 'occupancy_drain_is_armed(core_id)',
        'occupancy_drain_is_armed(cpu_id())')}, 1, 'pass core_id')
    cases.note()
    # A hold that the idle loop no longer asks is a stale entry.
    check({**tree, test_idle: replace_once(
        tree[test_idle],
        '        if (signal_contention_is_armed(core_id)) {\n'
        '            signal_contention_secondary_run(core_id);\n'
        '        }\n', '')}, 1, 'listed in HOLDS but not asked')
    cases.note()
    # The test root's entry is required, not optional.
    check({**tree, test_idle: replace_once(
        tree[test_idle], 'fn kernel_idle_test_probes(',
        'fn kernel_idle_test_probes_renamed(')}, 1,
        'cannot find kernel_idle_test_probes')
    cases.note()
    # The #756 / #860 aggregate shape: core 0 waits on every writer's count
    # with CPU 1's clock.
    storm = 'kernel/kernel/log_storm_evidence.tkb'
    check_windows({**tree, storm: replace_once(
        tree[storm],
        'let mut window = peer_tick_window_policy(cpu, PeerTickPolicy::Arrival);\n'
        '            while (peer_tick_window_open(window) &&\n'
        '                   atomic_word_load(cell) < value) { }',
        'let mut window = peer_tick_window_policy(\n'
        '                peer_tick_window_peer(), PeerTickPolicy::Arrival);\n'
        '            while (peer_tick_window_open(window) &&\n'
        '                   atomic_word_load(cell) < value) { }')},
        'log_storm_wait_peers: waits on peer_tick_window_peer()')
    cases.note()
    # The #854 shape: a peer's private patience while core 0 waits for others.
    console = 'kernel/kernel/console_contention_evidence.tkb'
    check_windows({**tree, console: replace_once(
        tree[console],
        '    if (peer_await_primary(&console_probe_go, 1, &console_probe_armed) == false) {',
        '    let mut window = peer_tick_window_policy(\n'
        '        peer_tick_window_peer(), PeerTickPolicy::Arrival);\n'
        '    while (peer_tick_window_open(window) &&\n'
        '           atomic_word_load(&console_probe_go) == 0) { }\n'
        '    peer_tick_window_end(window);\n'
        '    if (atomic_word_load(&console_probe_go) == 0) {')},
        'console_contention_secondary_run: waits on peer_tick_window_peer()')
    cases.note()
    ext2 = 'kernel/kernel/ext2_mutation_contention_evidence.tkb'
    check_windows({**tree, ext2: replace_once(
        tree[ext2],
        '        let mut hold = peer_tick_window_policy(\n'
        '            peer_tick_window_peer(), PeerTickPolicy::Arrival);',
        '        let mut hold = peer_tick_window_policy(\n'
        '            0, PeerTickPolicy::Arrival);')},
        'ext2_mutation_probe_mutator: listed in PAIR_WINDOW but no longer calls')
    cases.note()
    fresh = 'kernel/kernel/new_contention_evidence.tkb'
    check_windows({**tree, fresh: '// peer_tick_window_peer() in a comment\n'
           'fn harmless() { let text: *u8 = "peer_tick_window_peer()"; }\n'})
    cases.note()
    check_windows({**tree, fresh: 'fn fresh_wait() !{unsafe} {\n'
           '    let mut window = peer_tick_window_policy(\n'
           '        peer_tick_window_peer(), PeerTickPolicy::Arrival);\n'
           '    peer_tick_window_end(window);\n}\n'},
          'fresh_wait: waits on peer_tick_window_peer()')
    cases.note()
    # A resolved caller is authoritative for a covered definition. A new
    # source-only caller in the same file still goes through the fallback.
    line = tree[ext2][:tree[ext2].index('fn ext2_mutation_probe_mutator(')].count('\n') + 1
    covered = {(ext2, 'ext2_mutation_probe_mutator', line)}
    check_windows(tree, 'ext2_mutation_probe_mutator: listed in PAIR_WINDOW',
                  covered=covered)
    cases.note()
    check_windows(tree, covered=covered, callers={(ext2, 'ext2_mutation_probe_mutator')})
    cases.note()
    check_windows({**tree, ext2: tree[ext2] +
                   '\nfn source_only_wait() { peer_tick_window_peer(); }\n'},
                  'source_only_wait: waits on peer_tick_window_peer()',
                  covered=covered, callers={(ext2, 'ext2_mutation_probe_mutator')})
    cases.note()
    check_windows(tree, 'resolved_only_wait: waits on peer_tick_window_peer()',
                  callers={(ext2, 'resolved_only_wait')})
    cases.note()
    report_pass('probe-visit-latch controls',
                'an arming question without the visit latch, an idle-loop ask '
                'without core_id, stale entries and a new fixed-pair wait '
                'reject; comments and strings pass', cases=cases.ran)


if __name__ == '__main__':
    main()
