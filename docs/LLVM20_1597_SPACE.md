# LLVM 20 toolchain move: space review (#1597, #1596)

Measured 2026-12-10 on branch issue-1596 with `make kernelbuild`
(ld.lld-20 20.1.2, opam llvm.20-static, stub headers /usr/lib/llvm-20).

`scripts/space_delta.py origin/main` cannot build its base: origin/main
compiles its stub against LLVM 19 headers while the installed bindings link
LLVM 20, so every kernel object lacks `.stack_sizes` and the frame check
refuses the base build (the #1596 defect). The base column below is
therefore the LLVM 19 measurement recorded in
[STACK_DEPTH_1571_SPACE.md](STACK_DEPTH_1571_SPACE.md) for the same kernel
sources (origin/main has no kernel source change since that measurement).

## Linked image

| | qemu LLVM 19 (#1571) | qemu LLVM 20 | rpi5 LLVM 19 (#1571) | rpi5 LLVM 20 |
|---|---|---|---|---|
| text | 920084 | 919516 | 4315212 | 4314356 |
| data | 4696 | 4696 | 5672 | 5672 |
| bss | 1355776 | 1355776 | 1867776 | 1871872 |
| usable_ram_start | 0x40230000 | 0x40230000 | 0x7e8000 | 0x7e8000 |

Text shrinks 568 B (QEMU) and 856 B (RPi5). RPi5 BSS grows 4096 B; its
cause (section alignment or a symbol) was not isolated because no same-tree
LLVM 19 build is possible here. usable_ram_start does not move.

## Deepest static call path (buildcheck_stack_depth.py)

| image | LLVM 19 (#1571) | LLVM 20 |
|---|---|---|
| QEMU release | 9728 | 9712 |
| RPi5 release | 9696 | 9680 |
| RPi5 debug | 14336 | 14336 |

The largest frame stays ext2_update_regular_file: 2400 B release,
2512 B RPi5 debug, as before. No budget changed.
