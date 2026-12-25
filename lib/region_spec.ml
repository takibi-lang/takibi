(* GitHub issue #2133: what each public operation of the built-in regions and
   pools (Region_builtin) does to storage and to authorities, in the terms of
   docs/MEMORY_MODEL.md. One row for each operation; a test compares the rows
   with the functions Region_builtin writes, so a new one needs a row.

   The bodies are in Region_builtin. The table says only what a caller may
   not learn from the signature. *)

type permission =
  | Exclusive
  | Shared       (* the element is live; others may hold it too *)
  | Read_only

type action =
  (* Memory *)
  | Claim          (* a declared array's memory, once; checked at run time *)
  | Assume         (* memory from an address; the caller must own it *)
  | Reshape        (* consumes authorities over memory and makes others over
                      the same memory; a new element type starts uninitialized *)
  | Give_up        (* the authority ends and nobody receives the memory *)
  | Attach         (* the memory is a device's registers from here on *)
  | Element of permission   (* a borrow of an element, derived from argument 0 *)
  | Take_place     (* an element's authority out of an array of places *)
  | Put_place      (* and back into it *)
  | Zero           (* every byte of a slot becomes zero, so initialized *)
  (* Pools and tables *)
  | Lock           (* waits; the result is the guard *)
  | Unlock
  | Grow           (* the pool takes the memory of a region *)
  | Shrink         (* a chunk with no used slot leaves the pool *)
  | Allocate       (* a free slot, uninitialized, to its new owner *)
  | Store          (* the owner gives the slot to the pool; it stays live and is
                      named by the handle or reference in the result *)
  | Take_out       (* the pool gives a stored slot to an owner, if its
                      generation is the one named *)
  | Adopt          (* an owned slot whose pool is checked at run time *)
  | Share of permission     (* keeps a stored slot live without owning it *)
  | Drop_share     (* ends a share; the last one may receive the slot *)
  | Retire         (* a share ends and no new one can start *)
  | Free           (* the slot ends; every name of it is stale *)
  (* Neither *)
  | Query          (* gives numbers or names only, and no access *)

type t = {
  name : string;
  action : action;
  per_type : bool;    (* the name ends in `__` and a type or an array *)
  unproven : bool;    (* the caller must show what the compiler cannot *)
  while_locked : bool;  (* the result is a fact of the acquisition whose guard
                           is argument 0, and ends with it (F3, #2140) *)
}

(* The smallest chunk region_pool_grow takes for a record of this size and
   alignment (GitHub issue #2540): one record and its state word, the chunk's
   own words, and what the first record's alignment may skip. The body in
   Region_builtin computes the same. Each side has a test at its boundary: the
   compiler tests for this one, linux_user/region_proto for the built-in. *)
let pool_chunk_least ~size ~align = 32 + max align 16 + 16 + size + 8

let row action name = { name; action; per_type = false; unproven = false;
  while_locked = false }
let per_type row = { row with per_type = true }
let unproven row = { row with unproven = true }
let while_locked row = { row with while_locked = true }

let all =
  [ per_type (row Claim "__region_claim");
    per_type (unproven (row Claim "__region_claim_unlocked"));
    per_type (row Claim "__region_table_claim");
    unproven (row Assume "region_bytes_assume");
    row Attach "io_handle_attach";
    row Zero "region_slot_zero";
    row Grow "region_pool_grow";
    row Shrink "region_pool_shrink";
    row Allocate "region_alloc";
    row Retire "region_retire";
    row Free "region_free";
    per_type (row Lock "__region_table_lock");
    per_type (row Reshape "region_bytes_typed");
    per_type (row Reshape "slots_from_bytes");
    per_type (unproven (row (Share Read_only) "region_pool_inspect_unproven"));
    per_type (unproven (row Query "region_pool_generation_unproven"));
    unproven (row Query "region_pool_first_unproven");
    unproven (row Query "region_pool_next_unproven");
    per_type (row Query "region_held_none");
    while_locked (row (Share Shared) "region_probe_held") ]
  @ List.concat_map (fun (action, names) -> List.map (row action) names)
    [ Reshape, [ "region_split"; "region_split_static"; "region_merge";
                 "region_into_bytes"; "places_from"; "places_from_bytes" ];
      Give_up, [ "region_release"; "region_table_keep"; "places_keep";
                 "region_slot_abandon" ];
      Element Exclusive, [ "region_at"; "region_slot_at"; "region_slot_record" ];
      Element Shared, [ "region_pin_at"; "region_pin_record";
                        "region_held_record" ];
      Element Read_only, [ "region_inspection_at"; "region_inspection_record" ];
      Take_place, [ "__places_take"; "places_take_run" ];
      Put_place, [ "__places_put"; "__places_restore"; "places_put_back" ];
      Lock, [ "region_pool_lock"; "region_pool_lock_saving" ];
      Unlock, [ "region_pool_unlock"; "region_pool_unlock_saved";
                "region_table_unlock" ];
      Store, [ "region_give"; "region_hold" ];
      Take_out, [ "region_take"; "region_take_held" ];
      Adopt, [ "region_slot_adopt" ];
      Share Shared, [ "region_pin" ];
      Drop_share, [ "region_unpin"; "region_held_view_drop";
                    "region_inspection_drop" ];
      Query, [ "region_count"; "region_bytes_address"; "places_count";
               "places_holds"; "places_full"; "region_slot_address";
               "region_handle_from"; "region_handle_current";
               "region_handle_address"; "region_handle_generation";
               "region_pin_address"; "region_pin_generation";
               "region_held_view_ref"; "region_held_address";
               "region_held_generation"; "region_held_equal"; "region_held_at";
               "region_pool_next"; "region_pool_holds";
               "region_pool_holds_slot"; "region_pool_held_count";
               "region_pool_live_count"; "region_pool_empty_chunks";
               "region_pool_space_stats"; "region_pool_lock_is_held";
               "region_pool_lock_contended_hint" ] ]

(* [name] as a program or Region_builtin writes it, without the suffix of an
   overload. *)
let find name =
  List.find_opt (fun row ->
    if row.per_type then String.starts_with ~prefix:(row.name ^ "__") name
    else row.name = name) all

let permission_text = function
  | Exclusive -> "exclusive" | Shared -> "shared" | Read_only -> "read-only"

let action_text = function
  | Claim -> "claim" | Assume -> "assume" | Reshape -> "reshape"
  | Give_up -> "give_up" | Attach -> "attach"
  | Element p -> "element " ^ permission_text p
  | Take_place -> "take_place" | Put_place -> "put_place" | Zero -> "zero"
  | Lock -> "lock" | Unlock -> "unlock" | Grow -> "grow" | Shrink -> "shrink"
  | Allocate -> "allocate" | Store -> "store" | Take_out -> "take_out"
  | Adopt -> "adopt" | Share p -> "share " ^ permission_text p
  | Drop_share -> "drop_share" | Retire -> "retire" | Free -> "free"
  | Query -> "query"
