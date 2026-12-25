#!/usr/bin/env python3
"""Controls for retrying the RPi5 post-reset safety observation."""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESET = ROOT / "scripts" / "rpi5_jtag_reset.sh"
LOADER = ROOT / "scripts" / "rpi5_jtag_load.sh"


FAKE_OPENOCD = r'''#!/bin/sh
set -eu
count=0
if [ -f "$RPI5_FAKE_COUNT" ]; then read -r count < "$RPI5_FAKE_COUNT"; fi
count=$((count + 1))
printf '%s\n' "$count" > "$RPI5_FAKE_COUNT"
printf '%s\000' "$@" > "$RPI5_FAKE_ARGS.$count"
if [ "$count" -eq 1 ]; then
    printf '%s\n' 'bcm2712.cpu0 halted in AArch64 state, current mode: EL0T'
    printf '%s\n' 'pc (/64): 0x00000000400103c0'
    printf '%s\n' 'MMU: enabled'
    exit 0
fi
if [ "$count" -eq 2 ]; then
    printf '%s\n' 'bcm2712.cpu0 halted in AArch64 state, current mode: EL1H'
    printf '%s\n' 'pc (/64): 0x0000000000201000'
    printf '%s\n' 'MMU: enabled'
    exit 0
fi
if [ "$count" -eq 3 ]; then
    case "$RPI5_FAKE_CASE" in
        no_smc|peer_eligible|peer_unreadable)
            printf '%s\n' 'takibi-reset: primary scan failed before arm: no smc #0'
            exit 0 ;;
        missing_arm)
            printf '%s\n' 'takibi-reset: smc #0 at 0x295b44'
            exit 0 ;;
        timeout_before_arm)
            exit 124 ;;
        *)
            printf '%s\n' 'takibi-reset: smc #0 at 0x295b44' 'takibi-reset: armed' ;;
    esac
    if [ "$RPI5_FAKE_CASE" = timeout_after_arm ]; then exit 124; fi
    exit 0
fi
if [ "$count" -eq 4 ]; then
    case "$RPI5_FAKE_CASE" in
        peer_eligible)
            printf '%s\n' 'takibi-reset: CPU1 carries the exact linked Takibi reset code' 'takibi-reset: armed'
            exit 1 ;;
        peer_unreadable)
            exit 1 ;;
    esac
fi
case "$RPI5_FAKE_CASE" in
    transient_then_safe|timeout_after_arm|wrong_stub_signature|peer_eligible)
        if [ "$count" -ge 5 ]; then
            printf '%s\n' 'bcm2712.cpu0 halted in AArch64 state, current mode: EL2H'
            printf '%s\n' 'pc (/64): 0x00000000000800e4' 'MMU: disabled'
            if [ "$RPI5_FAKE_CASE" != wrong_stub_signature ]; then
                printf '%s\n' 'takibi-reset: installed SD stub signature'
            fi
            exit 0
        fi ;;
    never_safe)
        # One observation without a mode line is one more attempt, not an end.
        if [ "$count" -eq 4 ]; then
            printf '%s\n' 'pc (/64): 0x0000000000000200'
            exit 0
        fi ;;
    low_el1)
        printf '%s\n' 'bcm2712.cpu0 halted in AArch64 state, current mode: EL1H'
        printf '%s\n' 'pc (/64): 0x0000000000201000' 'MMU: enabled'
        exit 0 ;;
esac
printf '%s\n' 'bcm2712.cpu0 halted in AArch64 state, current mode: EL0T'
printf '%s\n' 'pc (/64): 0x0000000000000200' 'MMU: enabled'

'''


def openocd_commands(log: Path) -> list[str]:
    # Both scripts supply one value per option. Each value ends in NUL so
    # spaces and newlines inside paths and Tcl commands stay intact.
    argv = os.fsdecode(log.read_bytes()).split("\0")
    argv.pop()
    options = zip(argv[::2], argv[1::2], strict=True)
    return [value for flag, value in options if flag == "-c"]


def copy_into_checkout(source: Path, checkout: Path) -> Path:
    scripts = checkout / "scripts"
    scripts.mkdir(parents=True)
    script = scripts / source.name
    shutil.copyfile(source, script)
    return script


# The one case whose preflight finds cpu0 at EL0, and so takes one session more.
EL0_PREFLIGHT = "transient_then_safe"
# How many times a case looks for the stub after the reset. The bounded retry
# is never_safe's subject, and the default is enough for the others that
# succeed; each further attempt costs a dozen processes (#2559).
VERIFY_ATTEMPTS = {"low_el1": 1, "wrong_stub_signature": 2}


def run_case(case: str) -> tuple[subprocess.CompletedProcess[str], int, dict[int, list[str]]]:
    """The result, the number of the last OpenOCD session, and each session's
    commands by number. Sessions are numbered as in a case that starts at EL0:
    1 and 2 are the preflight, 3 arms the reset. Without EL0, 1 is left out."""
    with tempfile.TemporaryDirectory() as raw:
        temp = Path(raw)
        # The absolute -f path contains "resume" and must remain one argument.
        checkout = temp / "resume checkout"
        reset = copy_into_checkout(RESET, checkout)
        fake = temp / "openocd"
        fake.write_text(FAKE_OPENOCD, encoding="ascii")
        fake.chmod(0o755)
        fake_nm = temp / "llvm-nm-20"
        fake_nm.write_text(
            "#!/bin/sh\nprintf '%s\\n' '0000000000200800 T el1_vectors'"
            " '0000000000300000 T kernel_text_end'\n",
            encoding="ascii")
        fake_nm.chmod(0o755)
        if case in ("peer_eligible", "peer_unreadable"):
            fake_objdump = temp / "llvm-objdump-20"
            start = [f"{0x200000 + 4 * i:x}: d503201f nop" for i in range(7)]
            psci = [f"{0x201000 + 4 * i:x}: d503201f nop" for i in range(7)]
            output = ["0000000000200000 <_start>:", *start,
                      "0000000000201000 <rpi5_psci_cpu_on>:", *psci,
                      "20101c: d4000003 smc #0"]
            fake_objdump.write_text("#!/bin/sh\ncat <<'EOF'\n" + "\n".join(output) +
                                    "\nEOF\n", encoding="ascii")
            fake_objdump.chmod(0o755)
        count_file = temp / "count"
        first = 1
        if case != EL0_PREFLIGHT:
            first = 2
            count_file.write_text("1\n", encoding="ascii")
        env = os.environ.copy()
        env.update({
            "PATH": f"{temp}:{env['PATH']}",
            "LC_ALL": "C",
            "RPI5_FAKE_COUNT": str(count_file),
            "RPI5_FAKE_ARGS": str(temp / "args"),
            "RPI5_FAKE_CASE": case,
            "RPI5_RESET_MAX_ATTEMPTS": str(VERIFY_ATTEMPTS.get(case, 3)),
            "RPI5_RESET_PREFLIGHT_MAX_ATTEMPTS": "3",
            "RPI5_RESET_RETRY_SECONDS": "0",
            "RPI5_OPENOCD_TIMEOUT": "2",
        })
        result = subprocess.run(
            ["bash", str(reset), "--resident-image-unchanged"],
            cwd=checkout, env=env, text=True, capture_output=True, check=False)
        count = int(count_file.read_text(encoding="ascii"))
        commands = {
            index: openocd_commands(temp / f"args.{index}")
            for index in range(first, count + 1)
        }
        return result, count, commands


def verify() -> None:
    result, count, commands = run_case(EL0_PREFLIGHT)
    if result.returncode != 0:
        raise SystemExit("transient EL1 state was not retried:\n" + result.stderr)
    if count != 5:
        raise SystemExit("safe state was not accepted on the next observation")
    if ("resume" in commands[1]
            or "bp 0x200c80 4 hw" not in commands[2]
            or "wait_halt 30000" not in commands[2]):
        raise SystemExit("EL0 preflight was not caught at the next EL1 IRQ")
    if not any("takibi_arm_reset $takibi_smc 0x3c5" in command for command in commands[3]):
        raise SystemExit("EL1 preflight did not preserve its exception level")
    if "resume" not in commands[4]:
        raise SystemExit("transient observation left the CPU halted")
    # GitHub issue #1197: an EL1 kernel with WXN cannot fetch the trampoline
    # written to RESET_ADDR, so the reset must jump to an smc #0 in its text.
    if not any("read_memory" in command for command in commands[3]) or not any(
            "takibi_arm_reset $takibi_smc" in command for command in commands[3]):
        raise SystemExit("EL1 reset does not jump to the resident kernel's smc")

    result, count, _ = run_case("no_smc")
    if result.returncode == 0 or count != 3 or "smc #0" not in result.stderr:
        raise SystemExit("EL1 reset without an smc #0 was not refused")

    for case in ("missing_arm", "timeout_before_arm"):
        result, count, _ = run_case(case)
        if result.returncode == 0 or count != 3 or "was not armed" not in result.stderr:
            raise SystemExit(f"{case}: verification ran without an armed reset")

    result, count, _ = run_case("timeout_after_arm")
    if result.returncode != 0 or count != 5 or "installed Takibi SD stub" not in result.stdout:
        raise SystemExit("a verified stub did not override a reset-session timeout")

    for case in ("low_el1", "wrong_stub_signature"):
        result, count, _ = run_case(case)
        if result.returncode == 0 or count != 3 + VERIFY_ATTEMPTS[case] or "no verified MMU-off SD stub" not in result.stderr:
            raise SystemExit(f"{case}: wrong endpoint certified reset")

    if not all(any(f"[takibi_register {name}]" in command for command in commands[3])
               for name in ("pc", "cpsr", "x0")):
        raise SystemExit("arm does not require readback of PC, CPSR and x0")
    if any(command.startswith("mww ") for command in commands[3]):
        raise SystemExit("EL1 reset still depends on writing a scratch mapping")

    result, count, peer_calls = run_case("peer_eligible")
    if result.returncode != 0 or count != 5 or "CPU1 carries the exact linked" not in result.stdout:
        raise SystemExit("explicit pre-arm scan failure did not allow an identified peer")
    if not any("read_memory $address 32" in command and "($cpsr & 15) == 5" in command
               for command in peer_calls[4]):
        raise SystemExit("peer selection did not require EL1H and exact live image reads")

    result, count, _ = run_case("peer_unreadable")
    if result.returncode == 0 or count != 4 or "power-cycle the RPi5" not in result.stderr:
        raise SystemExit("unreadable peers did not stop with a physical recovery instruction")

    result, count, commands = run_case("never_safe")
    if result.returncode == 0:
        raise SystemExit("unsafe state was accepted")
    if count != 6:
        raise SystemExit("unsafe state did not consume the bounded retries")
    if not all("resume" in invocation for number, invocation in commands.items()
               if number > 3):
        raise SystemExit("an unsafe observation left the CPU halted")
    if "after 3 attempts" not in result.stderr:
        raise SystemExit("bounded failure omitted its attempt count")


def verify_loader_injection_context() -> None:
    source = LOADER.read_text(encoding="ascii")
    required = [
        "for core in 3 2 1; do",
        'INJECT_CORE="$core"',
        'if [ "$WARM_REPLAY" = true ]; then',
        'reg pc $warm_secondary_pc',
        'bp $secondary_boot_call_pc 4 hw',
        "-c \"targets bcm2712.cpu$INJECT_CORE\"",
        "-c \"load_image $ELF 0 elf\"",
        'cache_publish_done_pc=0x00180120',
    ]
    for fragment in required:
        position = source.find(fragment)
        if position < 0:
            raise SystemExit(f"loader omits dynamic injection step: {fragment}")
    if source.find('INJECT_CORE="$core"') > source.find('-c "load_image $ELF 0 elf"'):
        raise SystemExit("loader replaces RAM before selecting its injection core")
    if 'core_mode" = "EL0T"' in source:
        raise SystemExit("loader permits an EL0 memory-access context")
    load = source.find('-c "load_image $ELF 0 elf"')
    publish = source.find('-c "bp $cache_publish_done_pc 4 hw"')
    if not load < publish:
        raise SystemExit("loader does not publish the replaced image after loading")

    reset_source = RESET.read_text(encoding="ascii")
    required_reset = [
        "CACHE_PUBLISH_ADDR=0x00180100",
        '-c \'targets bcm2712.cpu0\'',
        '-c "mww $CACHE_PUBLISH_ADDR 0xd50b7e20"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 4)) 0x91010000"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 8)) 0xeb01001f"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 12)) 0x54ffffa3"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 16)) 0xd5033f9f"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 20)) 0xd508751f"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 24)) 0xd5033f9f"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 28)) 0xd5033fdf"',
        '-c "mww $((CACHE_PUBLISH_ADDR + 32)) 0x14000000"',
    ]
    for fragment in required_reset:
        if fragment not in reset_source:
            raise SystemExit(f"reset omits persistent cache helper step: {fragment}")


def verify_loader_refuses_high_pc() -> None:
    with tempfile.TemporaryDirectory() as raw:
        temp = Path(raw)
        # The path alone must not count as an image write.
        checkout = temp / "load_image checkout"
        loader = copy_into_checkout(LOADER, checkout)
        elf = temp / "kernel.elf"
        elf.write_bytes(b"ELF")
        executable = temp / "openocd"
        executable.write_text(
            "#!/bin/sh\n"
            "printf '%s\\000' \"$@\" >> \"$RPI5_FAKE_CALLS\"\n"
            "printf '%s\\n' "
            "'bcm2712.cpu0 halted in AArch64 state, current mode: EL2H'\n"
            "printf '%s\\n' 'pc (/64): 0xffffd06fcf296448'\n"
            "printf '%s\\n' 'MMU: enabled'\n"
            "printf '%s\\n' '0x00100000: edfe0dd0'\n",
            encoding="ascii")
        executable.chmod(0o755)
        readelf = temp / "llvm-readelf-20"
        readelf.write_text(
            "#!/bin/sh\nprintf '%s\\n' 'Entry point address: 0x200000'\n",
            encoding="ascii")
        readelf.chmod(0o755)
        nm = temp / "llvm-nm-20"
        nm.write_text(
            "#!/bin/sh\n"
            "printf '%s\\n' "
            "'0000000000200000 T kernel_warm_el1_entry' "
            "'0000000000200100 T kernel_secondary_warm_el1_entry' "
            "'0000000000300000 R kernel_file_end' "
            "'0000000000200200 T kernel_secondary_boot_cpu_on' "
            "'0000000000400000 B stack_top'\n",
            encoding="ascii")
        nm.chmod(0o755)
        calls = temp / "calls"
        environment = os.environ.copy()
        environment["PATH"] = f"{temp}:{environment['PATH']}"
        environment["RPI5_FAKE_CALLS"] = str(calls)
        result = subprocess.run(
            ["bash", str(loader), str(elf)], cwd=checkout, env=environment,
            text=True, capture_output=True, check=False)
        if result.returncode == 0 or "genuinely running Raspberry Pi OS" not in result.stderr:
            raise SystemExit("loader accepted or misdiagnosed a high-PC VHE kernel")
        if any(command.startswith("load_image ") for command in openocd_commands(calls)):
            raise SystemExit("loader wrote memory after observing a high-PC VHE kernel")


FAKE_LOADER_OPENOCD = r'''#!/bin/sh
set -eu
count=0
if [ -f "$RPI5_FAKE_COUNT" ]; then read -r count < "$RPI5_FAKE_COUNT"; fi
count=$((count + 1))
printf '%s\n' "$count" > "$RPI5_FAKE_COUNT"
printf '%s\000' "$@" > "$RPI5_FAKE_ARGS.$count"
printf '%s\n' "halted in AArch64 state, current mode: $RPI5_FAKE_MODE"
printf '%s\n' 'pc (/64): 0x0000000000201000' 'MMU: disabled'
printf '%s\n' '0x00100000: edfe0dd0'
'''


def core_state_problems(sessions: list[list[str]], checkpoint: str) -> list[str]:
    """Follow which cores the loader's OpenOCD sessions leave halted.

    A core stays halted between sessions. While cpu0 runs to the software-BRK
    checkpoint every other core must run, a byte may be written only through
    a halted core, and nothing may stay halted at the end (#2503).
    """
    problems = []
    halted: set[str] = set()
    for commands in sessions:
        target = "cpu0"
        breakpoint_at = ""
        for command in commands:
            words = command.split()
            if words[0] == "targets":
                target = words[1].partition(".")[2]
            elif words[0] == "bp":
                breakpoint_at = words[1]
            elif words[0] == "halt":
                halted.add(target)
            elif words[0] == "resume":
                halted.discard(target)
            elif words[0] == "wait_halt":
                if breakpoint_at == checkpoint and halted:
                    problems.append(f"{sorted(halted)} halted before the checkpoint")
                halted.add(target)
            elif words[0] == "mwb" and target not in halted:
                problems.append(f"a byte is written through the running {target}")
    if halted:
        problems.append(f"{sorted(halted)} left halted")
    return problems


def verify_loader_releases_every_core() -> None:
    checkpoint = 0x200300
    symbols = {
        "kernel_warm_el1_entry": 0x200000,
        "kernel_secondary_warm_el1_entry": 0x200100,
        "kernel_secondary_boot_cpu_on": 0x200200,
        "kernel_ddb_breakpoint_test_checkpoint": checkpoint,
        "kernel_boot_prologue": 0x200400,
        "kernel_file_end": 0x300000,
        "kernel_ddb_breakpoint_test_enabled": 0x300100,
        "kernel_ddb_console_test_enabled": 0x300200,
        "stack_top": 0x400000,
    }
    for mode in ("EL2H", "EL1H"):
        for arm in ("", "RPI5_ARM_KERNEL_DDB_BREAKPOINT", "RPI5_ARM_PEER_CONSOLE_DDB"):
            with tempfile.TemporaryDirectory() as raw:
                temp = Path(raw)
                loader = copy_into_checkout(LOADER, temp / "checkout")
                elf = temp / "kernel.elf"
                elf.touch()
                lines = " ".join(f"'{address:016x} T {name}'"
                                 for name, address in symbols.items())
                for name, text in (
                        ("openocd", FAKE_LOADER_OPENOCD),
                        ("llvm-readelf-20",
                         "#!/bin/sh\necho 'Entry point address: 0x200000'\n"),
                        ("llvm-nm-20", f"#!/bin/sh\nprintf '%s\\n' {lines}\n")):
                    (temp / name).write_text(text, encoding="ascii")
                    (temp / name).chmod(0o755)
                env = {key: value for key, value in os.environ.items()
                       if not key.startswith("RPI5_")}
                env.update({"PATH": f"{temp}:{env['PATH']}",
                            "LC_ALL": "C",
                            "RPI5_FAKE_COUNT": str(temp / "count"),
                            "RPI5_FAKE_ARGS": str(temp / "args"),
                            "RPI5_FAKE_MODE": mode})
                if arm:
                    env[arm] = "1"
                result = subprocess.run(
                    ["bash", str(loader), str(elf)], env=env, text=True,
                    capture_output=True, check=False)
                label = f"loader from {mode} {arm or 'unarmed'}"
                if result.returncode != 0:
                    raise SystemExit(f"{label} failed:\n{result.stderr}")
                count = int((temp / "count").read_text(encoding="ascii"))
                sessions = [openocd_commands(temp / f"args.{index}")
                            for index in range(1, count + 1)]
                writes = sum(command.startswith("mwb ")
                             for commands in sessions for command in commands)
                if writes != (1 if arm else 0):
                    raise SystemExit(f"{label} wrote {writes} test bytes")
                problems = core_state_problems(sessions, f"0x{checkpoint:016x}")
                if problems:
                    raise SystemExit(f"{label}: " + "; ".join(problems))


def main() -> int:
    verify()
    verify_loader_injection_context()
    verify_loader_refuses_high_pc()
    verify_loader_releases_every_core()
    print("RPi5 JTAG reset controls passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
