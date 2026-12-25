# The call-graph table

`takibi ... --facts DIR` writes the program's resolved call graph to
`DIR/callgraph.tsv` as a tab-separated table, after type checking. It exists so a build check
that asks "which function calls which" reads the compiler's own answer
instead of re-deriving it from `.tkb` text with regular expressions. A
regex over source stops matching without failing; this table cannot drift
from what the compiler resolved, because it is that resolution.

The kernel recipes in the root `Makefile` (the QEMU and RPi5 `main.o`) and
the EL0 payload macro `KERNEL_EL0_COMPILE` write it beside the object as
`<object>.facts/callgraph.tsv`, and the checks that need it run from the same
recipe on that file. `scripts/call_graph_table.py` is the Python reader; it
refuses another format version, a changed column set and an empty table.

Without the flag the compiler does no work for it: the parser records
definition ends only while the flag is set.

## Format, version 3

The first line is

    # takibi call graph, format 3; see docs/CALL_GRAPH.md

and the second names the columns. Each later line is one function
definition. A cell that holds a list separates its items with `,`; an
empty cell or empty list is `-`.

| column | content |
| --- | --- |
| `file` | the definition's source file, relative to the compiler's working directory when it is under it; `<builtin region>` and `<protocol NAME>` for definitions the compiler generates |
| `line` | the line of the definition's first token (`private`, `inline`, `noinline` or `fn`) |
| `end_line` | the line of its closing brace; `-` for a generated definition |
| `name` | the source name; a generic function's instances are one row under the template's name |
| `qualifiers` | the subset of `private`, `inline`, `noinline` |
| `declared` | the declared effect contract: `-` when there is none, `{}` for an explicit empty one, else its effects as written |
| `effects` | the effects the checker inferred, with declared roles, sorted (the effect names of `EFFECTS.md`); the union over a generic function's instances |
| `params` | `name: type` per parameter, separated by `, `. The type is spelled from the compiler's tokens with a blank only between two word-like tokens (`borrow Ext2MutationGuard[&ext2_mutation_lock]`, `&mut T`, `[u8;4]`), so `, ` never occurs inside one |
| `returns` | the declared return type, spelled as `params` spells a type (`usize`, `{0..<4 as usize}`, `BlockSlot[0]`), or `-` when the function declares none; the effects after it are not part of it (#567) |
| `callees` | the resolved direct callees, deduplicated and sorted, each `name@file:line` naming the callee's own row, or `name@-` for a callee with no definition here (an `extern`, or a compiler builtin such as `dma_finish_owned_rx`, which the checker types from its name); `*` when the function also calls through a function value, whose target is not known |
| `callers` | the rows whose `callees` name this one, spelled the same way |
| `values` | the functions this one names as a value (passes, stores or returns a function pointer to), spelled the same way |
| `body_hash` | the MD5 digest, in hex, of the definition's tokens from the compiler's own lexer, joined by blanks: comments and layout do not move it, any token change does, including one inside a string literal or the signature; `-` for a generated definition |

Rows come in the order the definitions reach the type checker. Calls in a
global or constant initializer belong to no row.
The normal kernel builds pass `--kernel-allowed-callers` to enforce the
reviewed caller rules before object emission. The policy and TSV writer
share one collection of compiled function rows. The policy uses the same
repository-relative `file:function` identity and target names as the table.
Run it from the repository root. Global initializer references and
uninstantiated definitions remain outside this policy.
The same normal builds use `--check-ext2-release-log` to check the ext2
undo-log rules against the in-memory rows before object emission. The
ordinary and debug facts still carry the same call graph columns.

What the table does not say: the targets of an indirect call (the effect
contracts in `effect_rules.ml` constrain those), anything about `extern`
declarations or compiler builtins beyond their name, and a generic function that is never
instantiated (it has no compiled body and no row).

## Source signatures

`--facts` also writes `source-signatures.tsv`. Its columns are `file`,
`line`, `name`, `private` and `returns`. The inventory comes from the
parsed source before generic instantiation, including templates with no
compiled instance. Return spellings use the same compiler-token logic as
the graph. The frame API ratchet uses both kernels' inventories: the
resolved graph omits uninstantiated functions and cannot enforce a rule
over their source declarations.

## Symbols

`symbols.tsv` has one line for each compiled definition, so one for each
instance of a generic function, which are one row in `callgraph.tsv`. The
columns are `symbol`, the name that the definition has in the object;
`definition`, its row in `callgraph.tsv` as `name@file:line`; and `callees`,
the symbols that it calls directly, separated by `,`, or `-`. A callee
without a line is an `extern` function. A call of a builtin or through a
function value is not listed. A check that compares the program with the ELF
object uses this file: `scripts/buildcheck_stack_depth.py` reads it through
`call_graph_table.read_symbols`.

## Generated stack handoff edges

`generated-switches.tsv` records each parsed `exception_entry` or
`exception_restore` with an `after_switch` target. Columns are `kind`,
`file`, `line`, `column`, `entry`, and `hook`. The location identifies
the generated declaration. The hook is the unique target already checked
by the compiler's exception signature rules. It is a direct assembly call
emitted after stack selection, so it has no expression edge in
`callgraph.tsv`. The generated fact and the linked hook instructions are
separate checks.

## Changing the format

A column is added when a consumer needs it, and the version goes up with
any change a reader could misread -- a new, removed or reordered column, or
a cell's spelling. `scripts/call_graph_table.py` and every check that reads
the table change in the same commit.

## Readers

- `scripts/buildcheck_ext2_mutation_guard.py`: `callees` and `params`.
- `scripts/buildcheck_ext2_reader_self_wait.py`: `name`, `file`, `line`,
  `callees` and `callers`.
- `scripts/kernel_caller_facts.py`: `name`, `file`, `callees` and
  `values`.
- `scripts/buildcheck_world_stop_rank.py`: `name`, `file`, `line`,
  `declared` (the `acquires_lock_<rank>_<class>` ranks) and `callers`.
- `scripts/buildcheck_nmi_entry.py`: `name`, `file`, `line`, `declared`
  (whether it says `nmi`), `effects`, `callees` and `values`.
- `scripts/buildcheck_model_function_map.py`: `name`, `body_hash` (the
  review stamps), `callees`, and `file`/`line`/`end_line` to read one
  guard function's own lines for its `KernelActivity` argument. It reads
  the QEMU and the RPi5 table together.
