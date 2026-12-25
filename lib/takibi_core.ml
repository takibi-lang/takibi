(** Shared vocabulary for the long-term Takibi Core.

    Only [Delta.Legacy_flow] and [Delta.Region_taint] are wired into the
    surface checker today. The other types establish the boundary that later
    elaboration slices will target; they deliberately do not claim that the
    current surface AST has already been elaborated into Core. See
    TAKIBI_CORE.md. *)

module Multiplicity = struct
  type t = Unrestricted | Affine | Linear

  let allows_weakening = function
    | Unrestricted | Affine -> true
    | Linear -> false

  let allows_contraction = function
    | Unrestricted -> true
    | Affine | Linear -> false
end

module Gamma = struct
  (** A runtime place and its type. [ownership] records whether elaboration
      also creates an ownership permission in Delta. *)
  type ('place, 'ty) binding = {
    place : 'place;
    ty : 'ty;
    ownership : Multiplicity.t;
  }
end

module Delta = struct
  type multiplicity = Affine | Linear

  (** A permission binding in the future Core. Permission payloads may be
      abstract views, ownership of a Gamma place, or separation predicates. *)
  type ('place, 'permission) binding = {
    subject : 'place;
    permission : 'permission;
    multiplicity : multiplicity;
  }

  (** Authority-derived region taint for the surface checker (issues #106 and
      #128).

      Maps a local variable NAME to the owner or guard places its slice or
      pointer value was derived from (via a call whose return type carries a
      region annotation, or by alias/subslice propagation from such a value).
      It says where such a value may go (returned, stored, kept by a callee).
      When its authority ends is followed on the common IR (lib/ir_borrow.ml).
      Function-local by construction. *)
  module Region_taint (Places : Set.S) : sig
    type t

    val empty : t
    val get : string -> t -> Places.t
    val set : string -> Places.t -> t -> t
    val join_branches : t -> t -> t
    val equal : t -> t -> bool
  end = struct
    module M = Map.Make (String)

    type t = Places.t M.t

    let empty = M.empty
    let get name taints =
      Option.value (M.find_opt name taints) ~default:Places.empty
    let set name places taints =
      if Places.is_empty places then M.remove name taints
      else M.add name places taints
    let join_branches = M.union (fun _ a b -> Some (Places.union a b))
    let equal = M.equal Places.equal
  end
end

module Phi = struct
  type relation = Eq | Ne | Lt | Le | Gt | Ge

  (** Pure propositions are parameterized by the term and abstract-atom
      languages so the first indexed-resource slice need not commit the Core
      to the current Types.ty representation. *)
  type ('term, 'atom) proposition =
    | True
    | False
    | Atom of 'atom
    | Compare of relation * 'term * 'term
    | Not of ('term, 'atom) proposition
    | And of ('term, 'atom) proposition list
    | Or of ('term, 'atom) proposition list
end

module Epsilon = struct
  type builtin =
    | May_block
    | May_suspend
    | Interrupt_handler
    | Atomic_region
    | Mmio

  module Builtins = Set.Make (struct
    type t = builtin
    let compare = compare
  end)

  type 'custom t = {
    builtins : Builtins.t;
    custom : 'custom list;
  }

  let empty = { builtins = Builtins.empty; custom = [] }
end

type ('gamma, 'delta, 'phi) contexts = {
  gamma : 'gamma;
  delta : 'delta;
  phi : 'phi;
}

type ('contexts, 'effects) transition = {
  before : 'contexts;
  after : 'contexts;
  effects : 'effects;
}
