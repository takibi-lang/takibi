(* GitHub issue #1008, maintainer decisions D49/D52 (2026-12-11): a
   provisional privacy module spanning several files, kept small until the
   M2 syntax edition (#1006/#1009) settles its spelling.

   - A module ROOT file lists its members, paths relative to the root:
       module arch { "mm/mmu.tkb", "mm/user_pte.tkb" }
     The root file belongs to the module itself.
   - Each member file declares `module arch;` before its first item.
   - `private` in a member is visible to every file of the module; a file
     in no module keeps file privacy.
   - `private(M, ...)` on a fn, let or const also opens it to the named
     modules; it is allowed in a file with no module. A named module with
     no root in the compile set opens nothing there.
   - `private const` hides a compile-time constant the same way.

   Membership is checked in both directions once the whole program is
   parsed ([check]): a member not listed by its module's root, a listed
   file in the compile set that does not declare the module, a file listed
   by two roots, a listed file that does not exist, a member whose root is
   not in the compile set, and two roots for one module are refused.
   Names stay flat; nothing here changes name resolution. *)

type root = { r_file : string; r_members : string list; r_loc : Lexing.position }

let roots : (string, root) Hashtbl.t = Hashtbl.create 4
let decls : (string, string * Lexing.position) Hashtbl.t = Hashtbl.create 8
let files_with_items : (string, Lexing.position) Hashtbl.t = Hashtbl.create 64
let file_module : (string, string) Hashtbl.t = Hashtbl.create 64
(* One entry for each declaration: a function's name can have several, and a
   grant opens the one that it is written on (GitHub issue #2162). *)
let grants : (string, Lexing.position * string list * Lexing.position) Hashtbl.t =
  Hashtbl.create 8
let private_consts : (string, string) Hashtbl.t = Hashtbl.create 8
let const_refs : (string * Lexing.position) list ref = ref []
let pending_grant : (string list * Lexing.position) option ref = ref None

(* The answers of [canonical], for one compilation: visibility asks for two
   per use of a name, and computing one allocates a list and a string in
   proportion to the length of the working directory's path (#923). A process
   that changes its working directory resets the compilation first. *)
let canonical_paths : (string, string) Hashtbl.t = Hashtbl.create 64

let reset () =
  Hashtbl.reset canonical_paths;
  Hashtbl.reset roots; Hashtbl.reset decls; Hashtbl.reset files_with_items;
  Hashtbl.reset file_module; Hashtbl.reset grants;
  Hashtbl.reset private_consts; const_refs := []; pending_grant := None

let file_of (pos : Lexing.position) = Ast.source_file_of_loc pos

let fail pos msg = raise (Types.TypeError (pos, msg))

(* An absolute path with "." and ".." segments removed, so a root's
   relative member list and the compile set's spellings compare. *)
let compute_canonical path =
  let abs = if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path else path in
  let parts = String.split_on_char '/' abs in
  let stack = List.fold_left (fun acc seg -> match seg with
    | "" | "." -> acc
    | ".." -> (match acc with _ :: rest -> rest | [] -> [])
    | s -> s :: acc) [] parts in
  "/" ^ String.concat "/" (List.rev stack)

let canonical path =
  match Hashtbl.find_opt canonical_paths path with
  | Some known -> known
  | None ->
      let known = compute_canonical path in
      Hashtbl.replace canonical_paths path known;
      known

let note_item (pos : Lexing.position) =
  if not (Hashtbl.mem files_with_items (file_of pos)) then
    Hashtbl.replace files_with_items (file_of pos) pos

let declare name (pos : Lexing.position) =
  let file = file_of pos in
  if Hashtbl.mem decls file then
    fail pos (Printf.sprintf "'%s' declares a module twice; a file belongs to at most one module" file);
  if Hashtbl.mem files_with_items file then
    fail pos (Printf.sprintf "`module %s;` must come before every other item of '%s'" name file);
  Hashtbl.replace decls file (name, pos)

let define_root name members (pos : Lexing.position) =
  (match Hashtbl.find_opt roots name with
   | Some r -> fail pos (Printf.sprintf "module '%s' already has a root, '%s'" name r.r_file)
   | None -> ());
  let file = file_of pos in
  let dir = Filename.dirname file in
  let members = List.map (fun m -> canonical (Filename.concat dir m)) members in
  Hashtbl.replace roots name { r_file = file; r_members = members; r_loc = pos }

let set_pending_grant mods pos =
  let rec dup = function
    | [] -> () | m :: rest ->
        if List.mem m rest then fail pos (Printf.sprintf "module '%s' is granted twice" m);
        dup rest in
  dup mods;
  pending_grant := Some (mods, pos)

(* The item just parsed carries the pending grant, if any. *)
let attach_grant (declared : (string * Lexing.position) option) =
  match !pending_grant with
  | None -> ()
  | Some (mods, pos) ->
      pending_grant := None;
      (match declared with
       | Some (n, at) -> Hashtbl.add grants n (at, mods, pos)
       | None -> fail pos "a module grant `private(M)` applies only to a fn, let or const")

let note_private_const name (pos : Lexing.position) =
  Hashtbl.replace private_consts name (file_of pos)

let note_const_ref name pos = const_refs := (name, pos) :: !const_refs

let module_of file = Hashtbl.find_opt file_module (canonical file)

(* [name] says which grants may open the declaration, and [at], for a
   function, which of the declarations of that name it is. *)
let visible ?name ?at ~decl_file (use_loc : Lexing.position) =
  let use_file = file_of use_loc in
  decl_file = use_file
  || (match module_of decl_file, module_of use_file with
      | Some a, Some b -> a = b | _ -> false)
  || (match name, module_of use_file with
      | Some n, Some m ->
          List.exists (fun (granted, ms, _) ->
            List.mem m ms && (match at with
              | None -> true
              | Some (at : Lexing.position) ->
                  file_of at = file_of granted && at.pos_cnum = granted.Lexing.pos_cnum))
            (Hashtbl.find_all grants n)
      | _ -> false)

(* How a refusal names the declaration's scope. *)
let scope_text decl_file =
  match module_of decl_file with
  | Some m -> Printf.sprintf "module '%s' (declared in '%s')" m decl_file
  | None -> Printf.sprintf "'%s'" decl_file

(* GitHub issue #1008 s3: `--dma-fixed-module NAME`. Every `struct
   dma_fixed` record is declared in a member of module NAME (its root is
   the reviewed list of trusted DMA claim files), and every member in the
   compile set other than the root declares one, so the list cannot go
   stale. [record_files] maps each record to its declaring file. This
   replaced scripts/buildcheck_dma_mint_files.py. *)
let check_record_module ~name ~(record_files : (string * string) list) =
  (* A file's first item locates a refusal about the whole file. *)
  let at f =
    Hashtbl.fold (fun file pos acc ->
      if acc = None && canonical file = canonical f then Some pos else acc)
      files_with_items None
    |> Option.value ~default:Lexing.dummy_pos in
  List.iter (fun (record, file) ->
    if module_of file <> Some name then
      fail (at file) (Printf.sprintf
        "fixed DMA record '%s' is declared in '%s', which is not a member of \
         module '%s': the whole file would become trusted to return device \
         ownership (add it to the module's root only after review)"
        record file name)) record_files;
  let declaring = List.map (fun (_, f) -> canonical f) record_files in
  Hashtbl.iter (fun file m ->
    if m = name then
      match Hashtbl.find_opt roots name with
      | Some r when canonical r.r_file = file -> ()
      | _ ->
          if not (List.mem file declaring) then
            fail (at file) (Printf.sprintf
              "'%s' is a member of module '%s' but declares no fixed DMA \
               record; remove it from the module" file name)) file_module

(* GitHub issue #1660: a policy file list (--raw-mint-file,
   --device-semantics-file; kernel/RAW_MINT_FILES, DEVICE_SEMANTICS_FILES)
   may name a module instead of a file, granting its root and every member
   the root lists. Joining the module through its root is then the one
   reviewed change, and a member cannot drift out of the list. An entry is
   a module name when it has no '/' and no ".tkb" suffix. *)
exception Policy_entry of string

let is_module_entry entry =
  not (String.contains entry '/') && not (Filename.check_suffix entry ".tkb")

(* The files a list entry grants, spelled as in [compiled_files] where the
   compile set reads them (so later path comparisons agree), canonical
   otherwise. A module with no root in this compile set is an error: the
   entry would grant nothing and could not be checked for staleness. *)
let expand_policy_entries ~list_name ~compiled_files entries =
  let spelled = Hashtbl.create 64 in
  List.iter (fun f -> Hashtbl.replace spelled (canonical f) f) compiled_files;
  List.concat_map (fun entry ->
    if not (is_module_entry entry) then [ entry ]
    else match Hashtbl.find_opt roots entry with
      | None -> raise (Policy_entry (Printf.sprintf
          "%s entry '%s' names no module whose root is in this compile set"
          list_name entry))
      | Some r ->
          List.map (fun f -> Option.value (Hashtbl.find_opt spelled f) ~default:f)
            (canonical r.r_file :: r.r_members)) entries

(* A module entry is stale when none of its files is granted anything. *)
let stale_module_entries ~list_name ~no_grant ~granted_files entries =
  let granted = List.map canonical granted_files in
  List.sort_uniq compare (List.filter is_module_entry entries)
  |> List.filter_map (fun name ->
    match Hashtbl.find_opt roots name with
    | None -> None
    | Some r ->
        if List.exists (fun f -> List.mem f granted) (canonical r.r_file :: r.r_members)
        then None
        else Some (Printf.sprintf "%s entry module '%s': no member %s; remove it \
                                    from the %s" list_name name no_grant list_name))

(* After parsing: check membership both ways, fill [file_module], check
   grants and the constant references the parser resolved. [files] are
   the source files of the compile set. *)
let check ~(files : string list) =
  Hashtbl.reset file_module;
  let in_set = Hashtbl.create 64 in
  List.iter (fun f -> Hashtbl.replace in_set (canonical f) f) files;
  Hashtbl.iter (fun f _ -> Hashtbl.replace in_set (canonical f) f) decls;
  let listed = Hashtbl.create 16 in
  Hashtbl.iter (fun name r ->
    Hashtbl.replace file_module (canonical r.r_file) name;
    if Hashtbl.mem decls r.r_file then
      fail r.r_loc (Printf.sprintf
        "module root '%s' must not also declare `module ...;`" r.r_file);
    List.iter (fun m ->
      (match Hashtbl.find_opt listed m with
       | Some other -> fail r.r_loc (Printf.sprintf
           "'%s' is listed by two module roots, '%s' and '%s'" m other name)
       | None -> Hashtbl.replace listed m name);
      match Hashtbl.find_opt in_set m with
      | None ->
          if not (Sys.file_exists m) then
            fail r.r_loc (Printf.sprintf "module '%s' lists '%s', which does not exist" name m)
      | Some f ->
          (match Hashtbl.find_opt decls f with
           | Some (n, _) when n = name -> ()
           | Some (n, pos) -> fail pos (Printf.sprintf
               "'%s' declares module '%s' but is listed by module '%s''s root" f n name)
           | None -> fail r.r_loc (Printf.sprintf
               "module '%s' lists '%s', which does not declare `module %s;`" name f name))
    ) r.r_members) roots;
  Hashtbl.iter (fun file (name, pos) ->
    match Hashtbl.find_opt roots name with
    | None -> fail pos (Printf.sprintf
        "module '%s' has no root in this compile set; `use` the file that lists its members" name)
    | Some r ->
        if not (List.mem (canonical file) r.r_members) then
          fail pos (Printf.sprintf
            "'%s' declares module '%s' but its root '%s' does not list it" file name r.r_file);
        Hashtbl.replace file_module (canonical file) name) decls;
  Hashtbl.iter (fun n (at, mods, pos) ->
    let own = module_of (file_of at) in
    List.iter (fun m ->
      (* A module whose root is not in this compile set has no members
         here, so the grant opens nothing: it fails safe, and a partial
         compile set (a host test of one file) needs no root (#1008 s2). *)
      if own = Some m then
        fail pos (Printf.sprintf "'%s' is granted to its own module '%s'" n m)) mods) grants;
  List.iter (fun (n, pos) ->
    match Hashtbl.find_opt private_consts n with
    | Some decl_file when not (visible ~name:n ~decl_file pos) ->
        fail pos (Printf.sprintf
          "'%s' is a private constant of %s; it may not be named here" n (scope_text decl_file))
    | _ -> ()) !const_refs
