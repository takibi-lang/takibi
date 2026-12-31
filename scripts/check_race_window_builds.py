#!/usr/bin/env python3
"""Every race-window kernel a lane boots is one kernelbuild-check builds (#839).

scripts/build_qemu_race_window.py names the windows. The Makefile builds an
armed and a reverted kernel for each name in KERNEL_QEMU_RACE_WINDOWS, and a
reverted kernel only for each name in KERNEL_QEMU_RACE_CONTROLS.
KERNEL_QEMU_RACE_ARMED_ONLY builds fixtures that retain the checked policy.
A lane names
its window with KERNEL_QEMU_RACE_WINDOW=<name> (and skips the armed boot with
KERNEL_QEMU_RACE_WINDOW_ARMED=skip, or the reverted one with
KERNEL_QEMU_RACE_WINDOW_REVERTED=skip), and a script can name a kernel file
directly (kernel-race-<name>-<variant>.elf). A name missing from those lists
used to surface only when its lane ran, as a missing ELF (#830's first
negative-control run). This refuses it before any kernel is compiled.

GitHub issue #2868: the reverted kernels of KERNEL_QEMU_RACE_WEEKLY are built
and booted by one weekly lane of `make fullcheck`, not by a land. A weekly
lane can rot unseen, so its wiring is judged here on every land: only its
recipe boots them, it boots every one and the NetRx control, its public
target builds those kernels, and FULLCHECK_LANES names it. Whether their
overlays still compile and their boots still fail is seen only weekly; the
overlay anchors are checked on every land (check_race_window_anchors.py).

GitHub issue #1802 (slice 6): it is also a ratchet on how many race-window
images a land builds. RACE_IMAGES records the overlay objects compiled and the
kernels linked (KERNEL_QEMU_RACE_OBJECTS and KERNEL_QEMU_RACE_WINDOW_ELFS, as
make expands them). A rise fails: prefer a run-time selection in an image that
already exists (the shared armed word, or test_reverted_control), and raise
the record only with a stated reason in the same commit. A fall fails too
until the record is lowered, so a saving is kept.
"""

from pathlib import Path
import re
import subprocess
import sys

from build_qemu_race_window import WINDOWS
from pass_line import report_pass
from patch_reverted_control import CONTROLS as SELECTED_CONTROLS


CONTROLS_LINE = re.compile(r"^KERNEL_QEMU_RACE_CONTROLS\s*:=.*$", re.MULTILINE)


# objects compiled, kernels linked; lower these when the count falls.
RACE_IMAGES = {"objects": 29, "kernels": 17}


def image_counts(extra_kernel=""):
    """The race images make would build; EXTRA_KERNEL plants one more."""
    count = ("race-image-count: ; @echo $(words $(KERNEL_QEMU_RACE_OBJECTS)) "
             f"$(words $(KERNEL_QEMU_RACE_WINDOW_ELFS) {extra_kernel})")
    run = subprocess.run(
        ["make", "-s", "--no-print-directory", "-f", "Makefile",
         "--eval", count, "race-image-count"],
        capture_output=True, text=True, timeout=10)
    if run.returncode != 0:
        raise SystemExit("FAIL race-window-builds: make could not count the "
                         "race images: " + run.stderr.strip())
    out = run.stdout.split()
    return {"objects": int(out[0]), "kernels": int(out[1])}


def image_count_errors(counts, recorded=RACE_IMAGES):
    errors = []
    for kind, count in counts.items():
        if count > recorded[kind]:
            errors.append(f"{count} race-window {kind} built, over the recorded "
                          f"{recorded[kind]} (RACE_IMAGES): select at run time in an "
                          "existing image, or raise the record with a reason (#1802)")
        elif count < recorded[kind]:
            errors.append(f"{count} race-window {kind} built, under the recorded "
                          f"{recorded[kind]}: lower RACE_IMAGES to keep the saving (#1802)")
    return errors


def make_list(makefile, variable):
    match = re.search(rf"^{variable}[ \t]*:=[ \t]*(.*)$", makefile, re.MULTILINE)
    return match.group(1).split() if match else None


WEEKLY_LANE = "kernelcheck-reverted-boots-qemu"
NETRX_CONTROL = ("KERNEL_QEMU_UART_WAKE_MODE=peer-net-control "
                 'KERNEL_QEMU_UART_WAKE_ELF="$(KERNEL_QEMU_NET_WAKE_CONTROL_ELF)"')


def recipe(makefile, target):
    """(header line, recipe lines) of TARGET's rule, or ("", "")."""
    match = re.search(rf"^{re.escape(target)}:(?!=)[^\n]*\n((?:\t[^\n]*\n)*)",
                      makefile, re.MULTILINE)
    if not match:
        return "", ""
    return match.group(0).split("\n")[0], match.group(1)


def weekly_errors(makefile, weekly):
    """The weekly lane's wiring, and the Makefile without its boot lines."""
    _, boots = recipe(makefile, "_" + WEEKLY_LANE)
    _, public = recipe(makefile, WEEKLY_LANE)
    errors = []
    if not boots or not public:
        return [f"Makefile: {WEEKLY_LANE} or its recipe is missing"], makefile
    for name in weekly:
        if not any(line.split().count(f"KERNEL_QEMU_RACE_WINDOW={name}") == 1
                   and "KERNEL_QEMU_RACE_WINDOW_REVERTED=skip" not in line
                   for line in boots.splitlines()):
            errors.append(f"Makefile: {WEEKLY_LANE} never boots the reverted "
                          f"kernel of the weekly window {name}")
    for _, name, variant in uses({"weekly": boots}):
        if variant != "reverted" or name not in weekly:
            errors.append(f"Makefile: {WEEKLY_LANE} boots {name} {variant}, "
                          "which it does not build; it boots the reverted "
                          "kernels of KERNEL_QEMU_RACE_WEEKLY only")
    if NETRX_CONTROL not in boots:
        errors.append(f"Makefile: {WEEKLY_LANE} does not boot the NetRx control")
    for built in ("$(KERNEL_QEMU_RACE_WEEKLY_ELFS)",
                  "$(KERNEL_QEMU_NET_WAKE_CONTROL_ELF)"):
        if built not in public:
            errors.append(f"Makefile: {WEEKLY_LANE} does not build {built}")
    if WEEKLY_LANE not in (make_list(makefile, "FULLCHECK_LANES") or []):
        errors.append(f"Makefile: FULLCHECK_LANES does not run {WEEKLY_LANE}, "
                      "so nothing boots the weekly kernels")
    return errors, makefile.replace(boots, "")


def uses(texts):
    """(source, window, variant) for every kernel a lane or script boots."""
    found = []
    for source, text in texts.items():
        for line in text.splitlines():
            for name in re.findall(r"KERNEL_QEMU_RACE_WINDOW=([A-Za-z0-9-]+)", line):
                if "KERNEL_QEMU_RACE_WINDOW_REVERTED=skip" not in line:
                    found.append((source, name, "reverted"))
                if "KERNEL_QEMU_RACE_WINDOW_ARMED=skip" not in line:
                    found.append((source, name, "armed"))
            for name, variant in re.findall(
                    r"kernel-race-([A-Za-z0-9]+(?:-[a-z0-9]+)*?)-(armed|reverted)\.elf", line):
                found.append((source, name, variant))
    return found


def validate(makefile, scripts, windows):
    errors = []
    armed_built = make_list(makefile, "KERNEL_QEMU_RACE_WINDOWS")
    controls = make_list(makefile, "KERNEL_QEMU_RACE_CONTROLS")
    armed_only = make_list(makefile, "KERNEL_QEMU_RACE_ARMED_ONLY")
    compile_only = make_list(makefile, "KERNEL_QEMU_RACE_COMPILE_ONLY")
    shared = make_list(makefile, "KERNEL_QEMU_RACE_SHARED_ARMED")
    weekly = make_list(makefile, "KERNEL_QEMU_RACE_WEEKLY")
    if any(group is None for group in (armed_built, controls, armed_only,
                                       compile_only, shared, weekly)):
        return ["Makefile: a kernel race-window build list is missing"], 0
    for name in sorted(set(weekly) & (set(controls) | set(armed_built))):
        errors.append(f"Makefile: {name} is weekly and also built by a land")
    wiring, land_makefile = weekly_errors(makefile, weekly)
    errors += wiring
    # GitHub issue #1685: race-window-objects compiles every window, so each
    # one the builder defines is in some list.
    listed = (set(armed_built) | set(controls) | set(armed_only) | set(compile_only)
              | set(shared) | set(weekly))
    for name in sorted(set(windows) - listed):
        errors.append(f"Makefile: window {name} is in no race-window list, so "
                      "race-window-objects never compiles it; add it to "
                      "KERNEL_QEMU_RACE_COMPILE_ONLY if no lane boots it")
    # GitHub issue #1802 (slice 4): a shared armed window boots
    # kernel-race-shared-armed.elf with its word selected.
    built = {"armed": set(armed_built) | set(armed_only) | set(shared),
             "reverted": set(armed_built) | set(controls)}
    for name in armed_built + controls + armed_only + compile_only + shared + weekly:
        if name not in windows:
            errors.append(f"Makefile builds window {name}, which "
                          "scripts/build_qemu_race_window.py does not define")
    # The weekly recipe's boots were judged above; every other boot is one a
    # land runs.
    texts = {"Makefile": land_makefile, **scripts}
    used = uses(texts)
    for source, name, variant in used:
        # GitHub issue #1802: a selected control boots kernel.elf with one
        # data word patched (scripts/patch_reverted_control.py); it has no
        # overlay and no armed kernel.
        if name == "shared" and variant == "armed":
            continue  # kernel-race-shared-armed.elf, built from SHARED_ARMED
        if name in SELECTED_CONTROLS and name not in windows:
            if variant == "armed":
                errors.append(f"{source}: boots {name} armed, but a selected "
                              "control has no armed kernel; pass "
                              "KERNEL_QEMU_RACE_WINDOW_ARMED=skip")
            continue
        if name not in windows:
            errors.append(f"{source}: boots window {name}, which "
                          "scripts/build_qemu_race_window.py does not define")
        elif name not in built[variant]:
            where = ("KERNEL_QEMU_RACE_WINDOWS or KERNEL_QEMU_RACE_ARMED_ONLY" if variant == "armed"
                     else "KERNEL_QEMU_RACE_CONTROLS (or KERNEL_QEMU_RACE_WINDOWS)")
            errors.append(f"{source}: boots kernel-race-{name}-{variant}.elf, "
                          f"which kernelbuild-check never builds; add {name} to {where}"
                          + (" or pass KERNEL_QEMU_RACE_WINDOW_ARMED=skip"
                             if variant == "armed" else ""))
    return errors, len(used)


def skipped_armed(window):
    return f"KERNEL_QEMU_RACE_WINDOW={window} KERNEL_QEMU_RACE_WINDOW_ARMED=skip"


def control_errors(makefile, scripts, windows):
    """The #830 omission and an armed boot of a reverted-only control must fail.

    The subject is any reverted-only control a lane boots with the armed boot
    skipped, wherever it sits in the list: a control appended without such a
    lane shows neither failure, and neither does one also built armed (#1344).
    """
    controls = make_list(makefile, "KERNEL_QEMU_RACE_CONTROLS")
    if not controls:
        return []
    armed_built = make_list(makefile, "KERNEL_QEMU_RACE_WINDOWS") or []
    subject = next((name for name in controls
                    if name not in armed_built and skipped_armed(name) in makefile), None)
    if subject is None:
        return ["control: no skipped-armed lane names a KERNEL_QEMU_RACE_CONTROLS "
                "entry, so nothing shows an omission or an armed boot being refused"]
    errors = []
    kept = " ".join(name for name in controls if name != subject)
    omitted = CONTROLS_LINE.sub(f"KERNEL_QEMU_RACE_CONTROLS := {kept}", makefile)
    if not validate(omitted, scripts, windows)[0]:
        errors.append(f"control: dropping {subject} from "
                      "KERNEL_QEMU_RACE_CONTROLS was accepted")
    armed = makefile.replace(skipped_armed(subject), f"KERNEL_QEMU_RACE_WINDOW={subject}")
    if not validate(armed, scripts, windows)[0]:
        errors.append(f"control: an armed boot of {subject} was accepted")
    rebooted = makefile.replace(" KERNEL_QEMU_RACE_WINDOW_REVERTED=skip", "")
    if rebooted != makefile and not validate(rebooted, scripts, windows)[0]:
        errors.append("control: a land lane booting a weekly reverted kernel "
                      "was accepted")
    return errors


def weekly_control_errors(makefile, scripts, windows):
    """Each way the weekly lane can stop doing its work must be refused."""
    weekly = make_list(makefile, "KERNEL_QEMU_RACE_WEEKLY") or []
    _, boots = recipe(makefile, "_" + WEEKLY_LANE)
    if not weekly or not boots:
        return ["control: no weekly window or weekly recipe to break"]
    first = next((line for line in boots.splitlines()
                  if f"KERNEL_QEMU_RACE_WINDOW={weekly[0]} " in line), "")
    netrx = next((line for line in boots.splitlines() if NETRX_CONTROL in line), "")
    broken = {
        "dropping a weekly boot": makefile.replace(first + "\n", ""),
        "dropping the NetRx control boot": makefile.replace(netrx + "\n", ""),
        "not building the weekly kernels": makefile.replace(
            " $(KERNEL_QEMU_RACE_WEEKLY_ELFS) $(KERNEL_QEMU_NET_WAKE_CONTROL_ELF)", ""),
        "leaving the lane out of FULLCHECK_LANES": re.sub(
            rf"^(FULLCHECK_LANES :=.*) {WEEKLY_LANE}", r"\1", makefile,
            flags=re.MULTILINE),
        "a weekly lane boot of an unbuilt kernel": makefile.replace(
            first, first.replace("KERNEL_QEMU_RACE_WINDOW_ARMED=skip ", "")),
    }
    return [f"control: {what} was accepted" for what, text in broken.items()
            if text == makefile or not validate(text, scripts, windows)[0]]


def main():
    makefile = Path("Makefile").read_text(encoding="utf-8")
    scripts = {str(path): path.read_text(encoding="utf-8")
               for path in sorted(Path("scripts").glob("*.sh"))
               if "kernel-race-" in path.read_text(encoding="utf-8")
               or "KERNEL_QEMU_RACE_WINDOW=" in path.read_text(encoding="utf-8")}
    errors, count = validate(makefile, scripts, WINDOWS)
    # Faithful controls: the #830 omission, an armed boot of a reverted-only
    # control, and a window the overlay builder does not know must each fail.
    # Their subject must not depend on the list: a new entry leaves them
    # passing, and a list no lane boots leaves them with no subject (#1344).
    errors += control_errors(makefile, scripts, WINDOWS)
    errors += weekly_control_errors(makefile, scripts, WINDOWS)
    appended = CONTROLS_LINE.sub(lambda line: line.group(0) + " 999-appended", makefile)
    for error in control_errors(appended, scripts, WINDOWS):
        errors.append(f"control: appending a control with no lane failed: {error}")
    unbooted = CONTROLS_LINE.sub("KERNEL_QEMU_RACE_CONTROLS := 999-appended", makefile)
    if not control_errors(unbooted, scripts, WINDOWS):
        errors.append("control: a list no skipped-armed lane boots was accepted")
    unknown = makefile + "\n\tenv KERNEL_QEMU_RACE_WINDOW=999-unknown KERNEL_QEMU_RACE_WINDOW_ARMED=skip true\n"
    if not validate(unknown, scripts, WINDOWS)[0]:
        errors.append("control: a window the overlay builder lacks was accepted")
    armed_fixture = "1517-admitted-drain"
    # GitHub issue #1802 (slice 4): the fixture is armed in the shared kernel.
    missing_armed = re.sub(r"^(KERNEL_QEMU_RACE_SHARED_ARMED[ \t]*:=.*?) ?"
                           + re.escape(armed_fixture) + r"(.*)$", r"\1\2",
                           makefile, flags=re.MULTILINE)
    if missing_armed == makefile or not validate(missing_armed, scripts, WINDOWS)[0]:
        errors.append("control: omitting an armed-only fixture was accepted")
    unlisted = re.sub(r"^KERNEL_QEMU_RACE_COMPILE_ONLY[ \t]*:=.*$",
                      "KERNEL_QEMU_RACE_COMPILE_ONLY :=", makefile, flags=re.MULTILINE)
    if unlisted == makefile or not validate(unlisted, scripts, WINDOWS)[0]:
        errors.append("control: a window in no race-window list was accepted (#1685)")
    reverted_use = {"control": f"kernel-race-{armed_fixture}-reverted.elf"}
    if not validate(makefile, reverted_use, WINDOWS)[0]:
        errors.append("control: a reverted boot of an armed-only fixture was accepted")
    counts = image_counts()
    errors += image_count_errors(counts)
    grown = image_counts("kernel-race-999-planted.elf")
    if not image_count_errors(grown):
        errors.append("control: one more race-window kernel was accepted")
    if not image_count_errors({k: v - 1 for k, v in RACE_IMAGES.items()}):
        errors.append("control: a fall left unrecorded was accepted")
    if errors:
        for error in errors:
            print(f"ERROR race-window-builds: {error}")
        print("FAIL race-window-builds: a lane boots a race-window kernel "
              "that kernelbuild-check does not build")
        return 1
    report_pass("race-window-builds",
                "every race-window kernel a lane or script boots is built by "
                "kernelbuild-check; an omitted control, an armed boot of a "
                "reverted-only control, a reverted boot of an armed-only fixture"
                ", an unknown window and one in no list (#1685) are refused; "
                "the race images built equal the recorded ratchet, and one more "
                "or an unrecorded fall is refused (#1802); the weekly lane "
                "boots every weekly reverted kernel and the NetRx control, "
                "builds them and is in FULLCHECK_LANES (#2868)",
                kernels=count, objects_built=counts["objects"],
                kernels_built=counts["kernels"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
