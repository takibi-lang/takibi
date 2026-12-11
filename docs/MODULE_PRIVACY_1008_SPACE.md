# Space review: privacy modules (#1008, #1649)

These figures come from `python3 scripts/space_delta.py` (base origin/main
`c30d0788d`), run against the standard linked production kernels on
2026-12-11.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 930684 | 930684 | 4325960 | 4325960 |
| data | 4728 | 4728 | 5704 | 5704 |
| bss | 1376256 | 1376256 | 1875968 | 1875968 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

No data, BSS or read-only symbol changed size. The change adds a
type-checking rule: `private` across a module, `private const`, and
grants. It also adds a module root that contains no code. Privacy is
erased before codegen, so no code or data changes.

## Slice s2 (cpu_authority_mints retirement)

`scripts/space_delta.py 5aba8bfd6`: QEMU text 930684 -> 930684, RPi5 text
4325960 -> 4325960, data, BSS and usable_ram_start unchanged, no symbol
changed size. The slice makes three inline mints private and adds a
module root without code.

## Slice s3 (dma_mint_files retirement)

`scripts/space_delta.py 9ed01531f`: QEMU text 930684 -> 930684, RPi5 text
4325960 -> 4325960, data, BSS and usable_ram_start unchanged, no symbol
changed size. The slice adds a policy flag and a module root without code.

## D56 (three targets made private)

`scripts/space_delta.py` against 56d89aa08: QEMU text 931356 -> 931356,
RPi5 text 4326608 -> 4326608, data, BSS and usable_ram_start unchanged, no
symbol changed size.
