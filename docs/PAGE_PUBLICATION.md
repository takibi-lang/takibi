# User page publication

The QEMU and RPi5 kernels check full initialization at
`address_space_map_page`. New mappings, COW copies and zero replacements
pass their live `PageOwner` to this entry. The init clause names the
owner's full 4096-byte view. The compiler checks the accessor body and
uses that view as a specification term.

## User payload entry coverage

Both normal compiler call graphs agree on the two direct callers of
`address_space_map_page`.

| Caller | Fresh user payload paths |
| --- | --- |
| `address_space_map_page_ordinary` | Copying COW replacement, zero replacement, and six boot probe functions |
| `process_image_install_page` | Streamed ELF segments, initial heap and stack, and an image-pair probe. Its ordinary wrapper also admits lazy stack growth and mmap page-in |

The ordinary wrappers carry the same full-page precondition. Fork
sharing, in-place COW, shared-marking and reprotection keep a frame
already mapped. The boot COW probe also shares a retained frame. These
descriptor paths rely on the existing frame and its reference rather
than minting a fresh payload owner. L1/L2 root setup and the bootstrap
identity and device tables are separate table construction paths. The
lazily allocated user L3 table has its own initialization check below.

The [resolved-caller policy](../scripts/allowed_callers.tsv) confines
the private user leaf writer to the fresh and retained
publication entries. Permission changes use a separate updater.
The policy also covers the PTE updater, mapping-reference installation,
and lazy user L3 installation on both targets. It checks function-value
references and required edges at function granularity.

The normal QEMU and RPi5 builds also pass `--confine-raw-authority`,
using [the raw authority file list](../kernel/RAW_MINT_FILES). The
[raw dereference budget](../scripts/raw_deref_budget.tsv) separately
checks the exact per-file counts of plain and I/O dereference sites in
the compiler facts for each target. Caller checks constrain the reviewed
publication entries, raw authority confinement limits where the compiler
permits raw authority, and the budget flags changes in counted sites.
The physical use of that authority within an admitted body remains a
reviewed premise.

Each ordinary nonzero update through the bridge consumes an erased
affine permit. The fresh and retained entries mint it from the same
local root borrow, backing address and generation, virtual page and
descriptor they pass to the bridge. The bridge derives the L3 from the
borrowed root. The updater derives both the table entry index and VA
from the permit's virtual page argument. Compile controls accept matched
arguments and reject reusing a permit or substituting any of the five
identities. Refusal can drop the permit and still returns the original
owner or retained reference through its existing cleanup.

The view checks agreement of the indices across the typed edge. The
two mint callers supply the backing fields from the same immutable
root value, and the resolved caller policy confines the mint and
low-level updater to their reviewed callers. The view does not keep a
borrow alive after minting, prevent re-minting in its declaring file,
or prove that the resulting L3 and ASID physically belong to that
root. An extra mint or raw store inside a trusted body can leave the
caller set unchanged. The permit alone therefore does not check every
raw publication occurrence.

Single-leaf and bulk teardown use the zero-only `mmu_pte_clear` entry.
The caller policy admits only the private publication bridge to
`mmu_pte_update`. Teardown passes the table, index, ASID and virtual
address without a replacement descriptor. All three physical leaf
entries share the existing replacement helper, including its barrier
ordering for an assigned ASID and the unassigned ASID-zero case.

A fresh variant payload starts without initialization knowledge.
Direct moves carry the allocation's knowledge to the destination
binding. Consumption ends that record. A later allocation has to
establish its own coverage. Calls can establish the requirement from
body-checked output facts, including the success outcomes from the
COW copy, ELF load and exec stack builders. Opaque writes through
a tracked owner or its view discard prior coverage. A direct
forwarding wrapper inherits the requirement at its callers.

The map entry consumes the fresh owner in every outcome. It returns
the owner to the allocator when the descriptor write reports
`Invalid` or `OutOfMemory`. On `Written`, this sole admitted caller
passes the same owner to `page_mapping_install`. With the allocator
metadata and extent storage present,
the install sets the initial mapping reference count to one under the
allocator guard, then transfers the page. The checked initialization
and owner consumption govern the map interface. Metadata availability
and the correspondence between the owner and the installed frame
remain allocator premises.

In compile-only controls based on the QEMU replacement paths, omitting
the COW copy or leaving the final byte of a zero replacement unwritten
fails at the common map call. In the zero replacement on both targets,
clearing and releasing a second allocation leaves the publication
argument uninitialized. Clearing the actual publication argument as
well allows the same code to compile. Clearing the intended page,
releasing it, and acquiring another page also fails at the map call
on both targets. Clearing the reacquired owner in its allocation
branch makes the otherwise identical control compile. Shortening the
managed COW copy to 4095 bytes also fails at the map call on both
targets. The unchanged full-page copy compiles. The maintained
[owner-publication compiler controls](../test/test_takibi.ml) cover
same-owner full and partial copies, distinct owners, release and
reacquisition, and invalidation after opaque writes.

The [exec image builders](../kernel/mm/process_image.tkb) borrow the
fresh owner before publication. `process_image_load_page` forwards
the streamed ext2 loader's `Loaded` result directly with the same
owner. The caller installs that owner in the `Loaded` arm. The
static and dynamic stack builders each clear their borrowed page
and return `Ready` directly to a caller that installs the same owner.
The compiler controls exercise the shared inference on a synthetic
owner: a full fill remains known through a directly forwarded success,
a short fill fails the producer's checked postcondition, and the
forwarded skipped arm cannot publish the page.

At `dd3464bc2`, the normal QEMU and RPi5 runs passed the
[`distro_image`](../kernel/tests/common/views/distro_image.expected)
resolution check for the static BusyBox ELF and the
[`httpd_loader`](../kernel/tests/common/views/httpd_loader.expected)
mapping checks for the streamed BusyBox and musl images. The HTTPd
fixture also checks the `AT_RANDOM` tag, address and both payload
words from each stack builder on one owned scratch page. These
selected ABI values are checked separately from the compiler's
full-page initialization requirement at mapping.

Fork and in-place COW retain existing page contents. Fork acquires
a separate physical mapping reference before sharing the page. A
successful retain returns an erased linear view indexed by that
physical address. The retained publication entry requires the same
address. The compiler checks consumption of the view. The confined
adapter consumes it on successful installation or drops its reference
on failure, before the caller rolls back any child leaves already
installed. Source and linked review establish that ordering inside
the adapter.

The permission entry reads the existing leaf and derives its frame
from that descriptor. An absent leaf returns invalid without
allocating a table. The fresh, retained and permission entries all
exclude physical-address bits from their caller-supplied flags.
The supported attribute encoding and live backing remain reviewed
caller obligations. Single-reference COW uses the permission entry to keep the same
mapping. When COW must copy, the current root's old PTE keeps its
mapping reference. The copy initializes a new owner, and successful
publication of the replacement PTE precedes dropping the old
reference. Failure before publication leaves the old mapping in
place.

The copy relies on the current process's exclusive mutation of its
root. Fork creates a distinct child root, and teardown of another
process requires its matching Reapable generation. A sibling root may
drop its own reference while the copying root retains its reference.
The physical-page adapter `page_copy_cow_mapping` checks alignment and
allocator membership, then releases the allocator lock before the raw copy.
It and `memory_map_copy_managed_page` borrow the source `CowMappingLoan`,
and the descriptor's `usize @ pte` type ties it to that loan's entry.
The [resolved caller policy](../scripts/allowed_callers.tsv) admits only the
adapter to the raw copy leaf. Publication checks full initialization of
the destination `PageOwner`. The source side relies on the retained mapping
keeping the page live and on the descriptor's physical address naming that
readable page through the kernel identity mapping.

The compiler follows the storage selected by the owner accessor.
The allocator's unique frame authority, the correspondence between
the frame view and the owner's physical address, the caller's
permission bits, and the Arm descriptor write and TLB protocol are
trusted here. The [scoped contract](MEMORY_SAFETY_CONTRACT.md)
describes the retention and retirement of existing mappings.

For a lazy user L3 allocation, the map path obtains a sparse owner
record before any descriptor write. It clears the entire new table
through its `PageOwner`, then lends that same owner to
`mmu_user_leaf_install`. The helper requires full initialization and
publishes the L2 descriptor before returning through DSB ISHST.
The caller puts the owner in the guarded record. The root's list holds
one live record per populated branch, ordered by branch. The permanent
boot root keeps its mutable list head in a separate locked cell. This
cell is accessed outside the sparse pool guard. Updating an existing
L3 leaf uses the existing lookup and does not enter the owner pool.

The sparse record names the backing handle's address and generation,
or the permanent zero-pair boot backing, and the L2 branch. The bulk
L2 walk checks those keys and compares the physical frame carried by
the stored owner with the actual descriptor before clearing that
branch. It holds the detached record until the same root's batch
completes. The confined batch helper takes a read-only borrow, derives
the ASID from the batch root, and mints an address-indexed witness
after the existing ASID gate. The return call requires that witness
and the same batch storage. It consumes the original owner through
`page_free`. The compiled controls reject a write through that
shared borrow and a return through another batch address.

Exec holds empty sparse records before old-image teardown. Its
validated segment, heap and stack spans bound the required branch
count separately from the physical-page reservation. Initial admission
failure drains the held slots and leaves the old image intact. All
exec outcomes release unused records. Ordinary allocation may grow
the pool before publishing a new L3. Root mutation and storage
correspondence rely on the existing exclusive root window. The
physical correspondence of the owner and the visibility or completion
of descriptor operations on hardware remain trusted premises.

## Guarded process-stack L3 publication

On a cache miss that needs a fresh L3 table, the stack mapper clears
the full 4096-byte page through its `PageOwner`. The private publication
entry borrows that same owner and requires the initialized page before
it writes the seven backed alias entries and links the L3 from L2.
The low guard entry stays invalid. The mapper completes the broadcast
TLB invalidation before transferring the table owner and returning the
new mapping. The initialization check covers fresh-table admission.
Descriptor ordering and translation visibility rely on the Arm MMU
operations and the existing stack-cache protocol.

## Executable page cache synchronization

After a successful streamed ELF load, the executable segment path
borrows the live page in `user_code_sync_page` before installing its
user mapping. Its checked precondition and postcondition require and
preserve initialization of all 4096 bytes of that same owner. The page
remains owned by the loader until it is passed to the common map entry.

Both normal kernel builds allow only this adapter to call or take the
raw `user_code_sync` function as a value from Takibi. The adapter is inlined.
The linked loader passes the allocator page address and one page of
length directly to the assembly leaf. The allocator's kernel identity mapping makes that
physical address a valid cache-maintenance virtual address. The leaf
uses `dc cvau`, `dsb ish`, `ic ivau`, `dsb ish`, and `isb`.
The checked byte-initialization contract relies on the assembly leaf
preserving memory contents. The identity mapping and cache-maintenance
semantics remain architecture premises.

## Linked space

Comparison against `8f1dbc934` using `scripts/space_delta.py` and the
normal linked kernels.

| Metric | QEMU base | QEMU change | RPi5 base | RPi5 change |
| --- | ---: | ---: | ---: | ---: |
| Text bytes | 828148 | 829804 | 4221360 | 4223176 |
| Data bytes | 4608 | 4608 | 5584 | 5584 |
| BSS bytes | 1310720 | 1310720 | 1916928 | 1916928 |
| Usable RAM start | 0x40210000 | 0x40210000 | 0x7e0000 | 0x7e0000 |

The text costs 1656 bytes on QEMU and 1816 bytes on RPi5. Data and BSS
symbol sizes, the image reservation boundary and the checked allocator
capacities are unchanged. The two production replacement paths share
an inline entry to retain their existing direct stack depth to the
descriptor writer.

The existing boot fixtures now initialize their input pages before
mapping. For example, the address-space fixture writes 514 pages
(2105344 bytes) on its complete path and retains the same allocation
and release workload. This review measures linked space. It makes no
claim about the time cost of writing those fixtures on the board.

### LeafInstall build budgets

The clean builds at `5d913bbd8` and `c83878f73` recorded 966,206,045
and 966,486,714 compiler allocation words for the normal QEMU
`main.o` respectively, an increase of 280,669 words (about 0.029%).
Both were below the 1,208,000,000-word budget. The same publication
records give 1,068,363,431 and 1,068,646,201 words for the normal RPi5
`main.o`, an increase of 282,770 words (about 0.026%). These counts
measure cumulative compiler allocation. Elapsed compile time was
unmeasured.

At both revisions, the rounded cold Z3 initialization checks reported
4.00 s on QEMU and 4.60 s on RPi5 against the 5.0 s budget. The index
subsets reported 0.17 s and 0.40 s respectively. These are observations
for the existing checks over each build. A permit-specific timing
delta was unmeasured. [Linked space and frames](SPACE_REVIEW.md#ordinary-user-leaf-installation-permit)
are measured separately.
