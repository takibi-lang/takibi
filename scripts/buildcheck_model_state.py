#!/usr/bin/env python3
"""A TLA+ model's writers and atomic steps agree with the compiled kernel.

Usage: buildcheck_model_state.py <qemu main.o>.facts/skeleton.tsv
                                 <rpi5 main.o>.facts/skeleton.tsv

GitHub issue #2141. docs/MODEL_STATE_CHECK.md has the rules and their limits.
kernel/models/README.md maps each variable of a model to the kernel state that
holds it and says how one step of the model may change that state. From the
compiler's skeleton of each function this check refuses:

- a function that writes mapped state and is neither in a row of the model's
  action table, nor in its "no action" table, nor one of its accessors, whose
  callers are then the writers;
- a function in an action's row that writes a variable which none of its
  actions changes;
- a step that needs a lock hold and writes the state outside one, or writes,
  gives the hold up, and writes again;
- a step that needs one atomic operation and uses a plain or second one.

Exit code only (0 = pass, 1 = fail, 2 = usage).
"""

import collections
import pathlib
import re
import sys

from buildcheck_model_function_map import (
    ACTION_RE, MODELS, NAME_RE, README, defined_names, dropped_errors,
    model_tables, stamped_names)
from pass_line import report_pass

# Removing one of these models' state tables must not pass.
REQUIRED = ("LogRing", "ParentLink", "StackOwnership", "ThreadGroupExit",
            "TickWake", "Wait4Block")

FORMAT = "# takibi skeleton, format 1; see docs/MODEL_STATE_CHECK.md"
STATE_HEADER = "Variable"
ACCESSOR_HEADER = "Accessor"
NO_ACTION_HEADER = "Writes with no action"
HOLD_RE = re.compile(r"^hold of `(\w+)`$")
RMW = "one atomic read-modify-write"
ATOMIC = "one atomic operation"
NONE_RE = re.compile(r"^none: \S.*$")
GLOBAL_RE = re.compile(r"^[a-z][a-z0-9_]*$")


class Function:
    def __init__(self, key, name, file, line):
        self.key, self.name, self.file, self.line = key, name, file, line
        self.params = []
        # label -> (successors, events); the first block is the entry.
        self.blocks = {}
        self.entry = None


class Skeleton:
    def __init__(self):
        self.functions = {}
        self.members = collections.defaultdict(set)  # type -> types it holds
        self.fields = set()                          # "Struct.field"
        self.globals = {}                            # name -> types
        self._contains = {}
        self.callers = None

    def holds(self, outer: str, inner: str) -> bool:
        """A value of type `outer` holds one of type `inner`."""
        found = self._contains.get((outer, inner))
        if found is None:
            seen, todo = {outer}, [outer]
            while todo:
                for member in self.members.get(todo.pop(), ()):
                    if member not in seen:
                        seen.add(member)
                        todo.append(member)
            found = self._contains[(outer, inner)] = inner in seen
        return found

    def holds_any(self, types: str, inner: str) -> bool:
        return types != "-" and any(self.holds(t, inner)
                                    for t in types.split(","))


def read_skeleton(path: str) -> Skeleton:
    out = Skeleton()
    function = None
    events = None
    with open(path, encoding="utf-8") as handle:
        first = handle.readline().rstrip("\n")
        if first != FORMAT:
            raise SystemExit(f"FAIL model-state: {path} is not '{FORMAT}'")
        for line in handle:
            row = line.rstrip("\n").split("\t")
            kind = row[0]
            if kind == "F":
                function = Function(row[1], row[2], row[3], int(row[4]))
                out.functions[function.key] = function
            elif kind == "S":
                out.fields.add(f"{row[1]}.{row[2]}")
                if row[3] != "-":
                    out.members[row[1]].update(row[3].split(","))
            elif kind == "D":
                out.globals[row[1]] = row[2]
            elif kind == "P":
                function.params.append(row[2])
            elif kind == "B":
                events = []
                successors = [int(s) for s in row[2].split(",") if s]
                function.blocks[int(row[1])] = (successors, events)
                if function.entry is None:
                    function.entry = int(row[1])
            else:
                events.append(tuple(row))
    if not out.functions:
        raise SystemExit(f"FAIL model-state: {path} has no function")
    return out


class Model:
    def __init__(self, name):
        self.name = name
        self.variables = []       # (variable, [location], rule)
        self.accessors = []       # (function name, why)
        self.no_action = []       # (function name, variables, why)
        self.rows = []            # (action names, function names)
        self.tla = ""

    def actions_of(self):
        out = collections.defaultdict(set)
        for actions, names in self.rows:
            for name in names:
                out[name].update(actions)
        return out


def read_models(readme: str, tla_of) -> dict:
    models = {}
    for model, header, cells, _ in model_tables(readme):
        entry = models.setdefault(model, Model(model))
        if header == "Action" and len(cells) == 5:
            entry.rows.append((ACTION_RE.findall(cells[0]),
                               NAME_RE.findall(cells[1])))
        elif header == STATE_HEADER:
            entry.variables.append(tuple(cells))
        elif header == ACCESSOR_HEADER:
            entry.accessors.append(tuple(cells))
        elif header == NO_ACTION_HEADER:
            entry.no_action.append(tuple(cells))
    for name, model in models.items():
        model.tla = tla_of(name)
    return {name: model for name, model in models.items() if model.variables}


def code_of(tla: str) -> str:
    """The model without its comments."""
    tla = re.sub(r"\(\*.*?\*\)", "", tla, flags=re.S)
    return re.sub(r"\\\*[^\n]*", "", tla)


def tla_variables(tla: str) -> list[str]:
    block = re.search(r"^VARIABLES?\b(.*?)^\s*\w+\s*==", code_of(tla),
                      re.M | re.S)
    return re.findall(r"\w+", block.group(1)) if block else []


def tla_definitions(tla: str) -> dict[str, str]:
    out = {}
    parts = re.split(r"^(\w+)(?:\([^)]*\))?\s*==", code_of(tla), flags=re.M)
    for name, body in zip(parts[1::2], parts[2::2]):
        out[name] = re.split(r"^(?:----|====)", body, flags=re.M)[0]
    return out


def changed_variables(definitions: dict, action: str, seen=None) -> set[str]:
    """The variables that `action`, or an operator it names, gives a new
    value."""
    seen = set() if seen is None else seen
    if action in seen or action not in definitions:
        return set()
    seen.add(action)
    body = re.sub(r"UNCHANGED\s*(<<.*?>>|\w+)", "", definitions[action],
                  flags=re.S)
    out = set(re.findall(r"\b(\w+)'", body))
    for name in set(re.findall(r"\b(\w+)\b", body)):
        out |= changed_variables(definitions, name, seen)
    return out


def table_errors(model: Model) -> list[str]:
    errors = []
    where = f"kernel/models/README.md, {model.name}.tla"
    declared = [variable.strip("`") for variable, _, _ in
                (row for row in model.variables if len(row) == 3)]
    in_tla = tla_variables(model.tla)
    for variable in in_tla:
        if variable not in declared:
            errors.append(f"{where}: variable {variable} has no row in the "
                          "state table; map it to the kernel state that holds "
                          "it, or say 'none: <why>'")
    for variable in declared:
        if variable not in in_tla:
            errors.append(f"{where}: the state table names {variable}, which "
                          "the model does not declare")
    return errors


def parse_variables(model: Model, skeletons: list) -> tuple[list, list[str]]:
    """[(variable, locations, rule)] with locations resolved, and errors."""
    out, errors = [], []
    where = f"kernel/models/README.md, {model.name}.tla"
    for row in model.variables:
        if len(row) != 3:
            errors.append(f"{where}: a state row has {len(row)} cells, not 3")
            continue
        variable = row[0].strip("`")
        if row[1].startswith("none"):
            if not NONE_RE.match(row[1]) or row[2] != "-":
                errors.append(f"{where}: {variable} must say 'none: <why>' "
                              "and '-'")
            continue
        locations = re.findall(r"`([\w.]+)`", row[1])
        hold = HOLD_RE.match(row[2])
        rule = (("hold", hold.group(1)) if hold else
                ("rmw",) if row[2] == RMW else
                ("atomic",) if row[2] == ATOMIC else None)
        if not locations or rule is None:
            errors.append(f"{where}: {variable} needs kernel state in "
                          "backquotes and 'hold of `Type`', "
                          f"'{RMW}' or '{ATOMIC}'")
            continue
        for location in locations:
            if GLOBAL_RE.match(location):
                found = any(location in s.globals for s in skeletons)
            else:
                found = any(location in s.fields for s in skeletons)
            if not found:
                errors.append(f"{where}: {variable} is mapped to {location}, "
                              "which neither compiled kernel declares")
        out.append((variable, locations, rule))
    return out, errors


def matches(skeleton: Skeleton, location: str, place: str, types: str) -> bool:
    """The write of `place` changes `location`."""
    root, *fields = place.split("/")
    if GLOBAL_RE.match(location):
        return root == f"g:{location}"
    if location in fields:
        return True
    owner = location.split(".")[0]
    return skeleton.holds_any(types, owner)


def substituted(place: str, arguments: tuple) -> list[str]:
    """A place that starts at parameter i, at a call with these arguments."""
    root, *fields = place.split("/")
    index = int(root[2:])
    given = arguments[index] if index < len(arguments) else "-"
    roots = ["?"] if given == "-" else given.split("|")
    return ["/".join([r] + fields) for r in roots]


class Writes:
    """Each function's writes, with those of the calls that pass them up: a
    write that starts at a parameter, and every write of an accessor."""

    def __init__(self, skeleton: Skeleton, accessors: set, locations: list):
        self.skeleton, self.accessors, self.locations = (skeleton, accessors,
                                                         locations)
        functions = skeleton.functions
        # key -> site -> set of (location, how, place, types)
        self.at = collections.defaultdict(lambda: collections.defaultdict(set))
        calls = collections.defaultdict(list)
        self.callers = collections.defaultdict(set)
        self.as_value = set()
        upward = collections.defaultdict(set)
        todo = []
        matched = {}

        def add(key, site, place, how, types):
            # Few places, written at many sites.
            found = matched.get((place, types))
            if found is None:
                found = matched[place, types] = tuple(
                    loc for loc in locations
                    if matches(skeleton, loc, place, types))
            if not (found or place.startswith("p:")):
                return
            entry = (found, how, place, types)
            if entry in self.at[key][site]:
                return
            self.at[key][site].add(entry)
            if (place.startswith("p:")
                    or functions[key].name in accessors):
                item = (how, place, types)
                if item not in upward[key]:
                    upward[key].add(item)
                    todo.append((key, item))

        for key, function in functions.items():
            for label, (_, events) in function.blocks.items():
                for index, event in enumerate(events):
                    site = (label, index)
                    if event[0] == "C" and event[1] in functions:
                        calls[event[1]].append((key, site, event[2:]))
                        self.callers[event[1]].add(key)
                    elif event[0] == "V":
                        self.as_value.add(event[1])
        for key, function in functions.items():
            for label, (_, events) in function.blocks.items():
                for index, event in enumerate(events):
                    site = (label, index)
                    if event[0] == "W":
                        add(key, site, event[2], event[1], event[3])
                    elif event[0] == "E":
                        # A reference to the state itself that leaves the
                        # function: whoever gets it may write.
                        root, *fields = event[1].split("/")
                        for location in locations:
                            exact = (fields[-1:] == [location]
                                     if "." in location else
                                     root == f"g:{location}" and not fields)
                            if exact:
                                add(key, site, event[1], "escape", "-")
                    elif (event[0] == "C" and event[1].startswith("extern:")):
                        for argument in event[2:]:
                            for place in argument.split("|"):
                                root, *fields = place.split("/")
                                if (fields[-1:] and fields[-1] in locations) or (
                                        root[2:] in locations and not fields):
                                    add(key, site, place, "escape", "-")
        while todo:
            callee, (how, place, types) = todo.pop()
            for caller, site, arguments in calls[callee]:
                places = (substituted(place, arguments)
                          if place.startswith("p:") else [place])
                for new in places:
                    add(caller, site, new, how, types)
        self.upward = upward

    def own(self, key):
        """(site, locations, how) of the writes that are this function's."""
        for site, entries in self.at.get(key, {}).items():
            for found, how, place, _ in entries:
                if found and not place.startswith("p:"):
                    yield site, found, how


def writer_errors(model: Model, variables: list, skeleton: Skeleton,
                  writes: Writes, seen_writers: dict,
                  checked: set | None = None) -> list[str]:
    """`checked`, when given, names the only functions to judge."""
    errors = []
    # One location may hold two variables: a state and its payload.
    holders = collections.defaultdict(set)
    for variable, locs, _ in variables:
        for location in locs:
            holders[location].add(variable)
    actions_of = model.actions_of()
    accessors = {name.strip("`") for name, _ in model.accessors}
    no_action = {row[0].strip("`"): row for row in model.no_action
                 if len(row) == 4}
    definitions = tla_definitions(model.tla)
    for key, function in sorted(
            (key, function) for key, function in skeleton.functions.items()
            if checked is None or function.name in checked):
        written = {loc for _, found, _ in writes.own(key) for loc in found}
        name = function.name
        # An accessor's writes are its callers'.
        if name in accessors:
            if any(found for entries in writes.at.get(key, {}).values()
                   for found, *_ in entries):
                seen_writers[model.name].add(name)
                if not writes.callers.get(key) or key in writes.as_value:
                    errors.append(f"{model.name}: the accessor {name} has no "
                                  "caller this check can see, or is used as a "
                                  "value")
            continue
        unattributed = [
            (place, found) for entries in writes.at.get(key, {}).values()
            for found, _, place, _ in entries
            if found and place.startswith("p:")]
        if unattributed and (not writes.callers.get(key)
                             or key in writes.as_value):
            place, found = unattributed[0]
            errors.append(f"{model.name}: {name} ({function.file}) writes "
                          f"{found[0]} through a parameter and has no caller "
                          "this check can see; map it or give it a caller")
        if not written:
            continue
        seen_writers[model.name].add(name)
        listed = sorted(written)
        chain = ", ".join(f"{loc} ({'/'.join(sorted(holders[loc]))})"
                          for loc in listed)
        declared = (set(ACTION_RE.findall(no_action[name][1]))
                    if name in no_action else set())
        if name in actions_of:
            changes = set()
            for action in actions_of[name]:
                changes |= changed_variables(definitions, action)
            for location in listed:
                if not holders[location] & (changes | declared):
                    errors.append(
                        f"{model.name}: {name} ({function.file}) writes "
                        f"{location}, but no action of its rows "
                        f"({', '.join(sorted(actions_of[name]))}) changes "
                        f"{' or '.join(sorted(holders[location]))}; map it to "
                        "one that does, or say why that write needs none")
        elif name in no_action:
            if not all(holders[loc] & declared for loc in listed):
                errors.append(
                    f"{model.name}: {name} ({function.file}) writes {chain}, "
                    "and its 'no action' row names only "
                    f"{', '.join(sorted(declared))}")
        else:
            errors.append(
                f"{model.name}: {name} ({function.file}:{function.line}) "
                f"writes {chain} and no row of kernel/models/README.md has "
                "it; map it to the action it performs, or say why it needs "
                "none")
    return errors


def holds_type(skeleton, types: str, guard: str) -> bool:
    return types != "-" and any(t == guard or skeleton.holds(t, guard)
                                for t in types.split(","))


class Atomicity:
    """One step's writes fit in one lock hold or one atomic operation.

    A hold is given up when a value of the guard's type is consumed. After a
    hold that wrote is given up, no write may follow -- unless it is the same
    instruction again, which is a loop's next turn: another step."""

    def __init__(self, model, variables, skeleton, writes):
        self.model, self.skeleton, self.writes = model, skeleton, writes
        self.rules = {loc: rule for _, locs, rule in variables for loc in locs}
        self.actions_of = model.actions_of()
        self.memo = {}

    def summary(self, key, stack=()):
        """(does it write under its caller's hold, does it make a whole step
        of its own, errors) for the holds of each guard."""
        if key in self.memo:
            return self.memo[key]
        if key in stack:
            return {}, []
        function = self.skeleton.functions[key]
        guards = sorted({rule[1] for rule in self.rules.values()
                         if rule[0] == "hold"})
        result, errors = {}, []
        for guard in guards:
            summary, found = self.hold(key, function, guard, stack)
            result[guard] = summary
            errors += found
        errors += self.atomic(key, function)
        self.memo[key] = (result, errors)
        return result, errors

    def events(self, key, function, guard, stack):
        """label -> [(kind, site, detail)] for one guard."""
        mine = self.actions_of.get(function.name, set())
        own = collections.defaultdict(set)
        for site, found, _ in self.writes.own(key):
            for location in found:
                if self.rules[location] == ("hold", guard):
                    own[site].add(location)
        out = {}
        for label, (_, events) in function.blocks.items():
            steps = []
            for index, event in enumerate(events):
                site = (label, index)
                if site in own:
                    steps.append(("write", site, sorted(own[site])[0]))
                if event[0] == "X" and holds_type(self.skeleton, event[1], guard):
                    steps.append(("release", site, None))
                elif event[0] == "R" and holds_type(self.skeleton, event[1],
                                                    guard):
                    steps.append(("acquire", site, None))
                elif event[0] == "C" and event[1] in self.skeleton.functions:
                    callee = self.skeleton.functions[event[1]]
                    # A callee that performs a step of the caller's own
                    # action is part of it; any other is a step of its own.
                    if (callee.name == function.name
                            or not mine & self.actions_of.get(callee.name,
                                                              set())):
                        continue
                    result, _ = self.summary(event[1], stack + (key,))
                    under_caller, whole = result.get(guard, (False, False))
                    if under_caller:
                        steps.append(("write", site, callee.name))
                    if whole:
                        steps.append(("whole", site, callee.name))
            out[label] = steps
        return out

    def hold(self, key, function, guard, stack):
        events = self.events(key, function, guard, stack)
        if not any(kind in ("write", "whole")
                   for steps in events.values() for kind, _, _ in steps):
            return (False, False), []
        entry_held = any(holds_type(self.skeleton, t, guard)
                         for t in function.params)
        errors = {}
        # (held, sites written in this hold, sites of closed holds)
        start = (entry_held, frozenset(), frozenset())
        seen = {function.entry: {start}}
        todo = [(function.entry, start)]
        under_caller = whole = False
        while todo:
            label, (held, now, closed) = todo.pop()
            for kind, site, detail in events.get(label, []):
                if kind == "release":
                    if now:
                        closed, now = closed | now, frozenset()
                    held = False
                elif kind == "acquire":
                    held = True
                else:
                    if site in closed:
                        closed = frozenset()
                    elif closed:
                        errors[site] = (
                            f"{self.model.name}: {function.name} "
                            f"({function.file}) writes {detail}, gives up "
                            f"its {guard} hold, and writes again: one step "
                            "of the model is two holds here")
                    if kind == "whole":
                        closed = closed | {site}
                    else:
                        if not held:
                            errors[site] = (
                                f"{self.model.name}: {function.name} "
                                f"({function.file}) writes {detail} while it "
                                f"does not hold {guard}")
                        now = now | {site}
                        if entry_held:
                            under_caller = True
                        else:
                            whole = True
            for successor in function.blocks[label][0]:
                state = (held, now, closed)
                if state not in seen.setdefault(successor, set()):
                    seen[successor].add(state)
                    todo.append((successor, state))
        return (under_caller, whole), list(errors.values())

    def atomic(self, key, function):
        """Each location that one atomic operation changes is written by one,
        once in a step."""
        sites = collections.defaultdict(set)
        errors = {}
        for site, found, how in self.writes.own(key):
            for location in found:
                rule = self.rules[location][0]
                if rule == "hold":
                    continue
                allowed = ("rmw",) if rule == "rmw" else ("rmw", "astore")
                if how not in allowed:
                    errors[site, "how"] = (
                        f"{self.model.name}: {function.name} "
                        f"({function.file}) writes {location} with "
                        f"{'a plain store' if how == 'store' else how}, but "
                        "the model changes it in "
                        f"{RMW if rule == 'rmw' else ATOMIC}")
                sites[location].add(site)
        for location, found in sites.items():
            if len(found) < 2:
                continue
            for first in found:
                second = self.reached(function, first, found - {first})
                if second is not None:
                    errors[second, "twice"] = (
                        f"{self.model.name}: {function.name} "
                        f"({function.file}) changes {location} by two "
                        "operations in one step")
        return list(errors.values())

    @staticmethod
    def reached(function, first, others):
        """One of `others` that runs after `first` on some path."""
        label, index = first
        for other in others:
            if other[0] == label and other[1] > index:
                return other
        todo, seen = list(function.blocks[label][0]), set()
        while todo:
            block = todo.pop()
            if block in seen:
                continue
            seen.add(block)
            for other in others:
                if other[0] == block:
                    return other
            todo += function.blocks[block][0]
        return None


def step_errors(model, variables, skeleton, writes) -> list[str]:
    atomicity = Atomicity(model, variables, skeleton, writes)
    names = set(model.actions_of())
    errors = []
    for key, function in sorted(skeleton.functions.items()):
        if function.name in names:
            errors += atomicity.summary(key)[1]
    return errors


def declared_errors(model: Model, seen: set, definitions_tla: dict,
                    program_names: set) -> list[str]:
    """The accessor and 'no action' rows are needed and give a reason."""
    errors = []
    in_rows = set(model.actions_of())
    for row in model.accessors:
        name = row[0].strip("`")
        if len(row) != 2 or not row[1]:
            errors.append(f"{model.name}: accessor {name} gives no reason")
        elif name not in seen:
            errors.append(f"{model.name}: {name} is listed as an accessor and "
                          "writes no mapped state")
    for row in model.no_action:
        name = row[0].strip("`")
        if len(row) != 4:
            errors.append(f"{model.name}: the 'no action' row of {name} has "
                          f"{len(row)} cells, not 4")
            continue
        if name in in_rows:
            changes = set()
            for action in model.actions_of()[name]:
                changes |= changed_variables(
                    tla_definitions(model.tla), action)
            extra = set(ACTION_RE.findall(row[1])) & changes
            if extra:
                errors.append(f"{model.name}: the 'no action' row of {name} "
                              f"names {', '.join(sorted(extra))}, which an "
                              "action of its rows changes")
        if name not in seen:
            errors.append(f"{model.name}: {name} has a 'no action' row and "
                          "writes no mapped state")
        errors += [f"{model.name}: {name}: {message}" for message in
                   dropped_errors(model.name, f"writes -- {row[2]}",
                                  definitions_tla, program_names)]
    return errors


class Names:
    """What dropped_errors asks of a program: the guard form is not used."""

    def __init__(self, skeletons):
        self.names = {f.name for s in skeletons for f in s.functions.values()}

    def defined(self, name):
        return name in self.names


def check(models: dict, skeletons: list, tla_defs: dict,
          only=None) -> list[str]:
    errors = []
    seen = collections.defaultdict(set)
    for name in REQUIRED:
        if name not in models:
            errors.append(f"{name}.tla has no state table in "
                          "kernel/models/README.md")
    for name, model in sorted(models.items()):
        errors += table_errors(model)
        variables, found = parse_variables(model, skeletons)
        errors += found
        accessors = {row[0].strip("`") for row in model.accessors}
        locations = [loc for _, locs, _ in variables for loc in locs]
        for skeleton in skeletons:
            writes = Writes(skeleton, accessors, locations)
            errors += writer_errors(model, variables, skeleton, writes, seen)
            errors += step_errors(model, variables, skeleton, writes)
        errors += declared_errors(model, seen[name], tla_defs, Names(skeletons))
    return list(dict.fromkeys(errors))


# ---- Negative controls -------------------------------------------------------

def copied(skeleton: Skeleton, key: str) -> tuple[Skeleton, Function]:
    """A copy whose function `key` may be changed."""
    out = Skeleton()
    out.__dict__.update(skeleton.__dict__)
    out.functions = dict(skeleton.functions)
    old = skeleton.functions[key]
    new = Function(old.key, old.name, old.file, old.line)
    new.params, new.entry = old.params, old.entry
    new.blocks = {label: (successors, list(events))
                  for label, (successors, events) in old.blocks.items()}
    out.functions[key] = new
    return out, new


def only(models: dict, name: str, **changes) -> dict:
    old = models[name]
    new = Model(name)
    new.__dict__.update(old.__dict__)
    new.__dict__.update(changes)
    return {name: new}


def step_control(model, skeletons, plant) -> bool:
    """`plant(function, label, index, event)` changes one write of a step so
    that it is no longer one; some mapped function must take it."""
    variables, _ = parse_variables(model, skeletons)
    accessors = {row[0].strip("`") for row in model.accessors}
    locations = [loc for _, locs, _ in variables for loc in locs]
    skeleton = skeletons[0]
    writes = Writes(skeleton, accessors, locations)
    for key, function in sorted(skeleton.functions.items()):
        if function.name not in model.actions_of():
            continue
        for site, found, how in sorted(writes.own(key)):
            changed, copy = copied(skeleton, key)
            if not plant(copy, site, found, variables):
                continue
            after = Writes(changed, accessors, locations)
            if step_errors(model, variables, changed, after):
                return True
    return False


def split_hold(guard):
    """The hold is given up and taken again between two writes."""
    def plant(function, site, found, variables):
        rules = {loc: rule for _, locs, rule in variables for loc in locs}
        if rules[found[0]] != ("hold", guard):
            return False
        label, index = site
        events = function.blocks[label][1]
        second = events[index]
        events[index + 1:index + 1] = [("X", guard), ("R", guard), second]
        return True
    return plant


def plain_store(function, site, found, variables):
    """The read-modify-write becomes a plain store."""
    rules = {loc: rule for _, locs, rule in variables for loc in locs}
    if rules[found[0]] != ("rmw",):
        return False
    label, index = site
    function.blocks[label][1][index] = ("W", "store", f"g:{found[0]}", "-")
    return True


def second_operation(function, site, found, variables):
    """The step gets a second atomic operation on the same word."""
    rules = {loc: rule for _, locs, rule in variables for loc in locs}
    if rules[found[0]] != ("rmw",):
        return False
    label, index = site
    events = function.blocks[label][1]
    events.insert(index + 1, events[index])
    return True


def controls(models: dict, skeletons: list, tla_defs: dict) -> list[str]:
    """Each planted divergence that the check did not refuse."""
    missed = []

    def refused(changed_models, changed_skeletons, what, checked=None):
        if not check_model(changed_models, changed_skeletons, checked):
            missed.append(what)

    def check_model(chosen, programs, checked):
        errors = []
        for model in chosen.values():
            errors += table_errors(model)
            variables, found = parse_variables(model, programs)
            accessors = {row[0].strip("`") for row in model.accessors}
            locations = [loc for _, locs, _ in variables for loc in locs]
            for skeleton in programs:
                writes = cache.get((model.name, id(skeleton)))
                if writes is None:
                    writes = Writes(skeleton, accessors, locations)
                errors += writer_errors(model, variables, skeleton, writes,
                                        collections.defaultdict(set), checked)
            errors += found
        return errors

    cache = {}
    for name, model in sorted(models.items()):
        variables, _ = parse_variables(model, skeletons)
        accessors = {row[0].strip("`") for row in model.accessors}
        locations = [loc for _, locs, _ in variables for loc in locs]
        seen = collections.defaultdict(set)
        for skeleton in skeletons:
            writes = cache[(name, id(skeleton))] = Writes(skeleton, accessors,
                                                          locations)
            writer_errors(model, variables, skeleton, writes, seen)
        writers = seen[name] - accessors
        if not writers:
            missed.append(f"{name}: no writer was found at all")
        # Removing any one writer from the tables. The check above passed, and
        # a removal changes the verdict on that function only, so only it is
        # judged again.
        for writer in sorted(writers):
            rows = [(actions, [n for n in names if n != writer])
                    for actions, names in model.rows]
            others = [row for row in model.no_action
                      if row[0].strip("`") != writer]
            refused(only(models, name, rows=rows, no_action=others), skeletons,
                    f"{name}: {writer} removed from the tables was accepted",
                    {writer})
        # Removing the mapping of a variable.
        refused(only(models, name, variables=model.variables[1:]), skeletons,
                f"{name}: a variable with no state row was accepted")
        guards = sorted({rule[1] for _, _, rule in variables
                         if rule[0] == "hold"})
        for guard in guards:
            if not step_control(model, skeletons, split_hold(guard)):
                missed.append(f"{name}: a step split into two {guard} holds "
                              "was accepted")
        if any(rule[0] == "rmw" for _, _, rule in variables):
            if not step_control(model, skeletons, plain_store):
                missed.append(f"{name}: a plain store in place of a "
                              "read-modify-write was accepted")
            if not step_control(model, skeletons, second_operation):
                missed.append(f"{name}: a step of two read-modify-writes was "
                              "accepted")
    return missed


def tla_of(model: str) -> str:
    return (MODELS / f"{model}.tla").read_text(encoding="utf-8")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.stderr.write(__doc__.split("\n\n")[1] + "\n")
        return 2
    skeletons = [read_skeleton(path) for path in argv[1:]]
    models = read_models(README.read_text(encoding="utf-8"), tla_of)
    tla_defs = {path.stem: defined_names(path.read_text(encoding="utf-8"))
                for path in MODELS.glob("*.tla")}
    errors = check(models, skeletons, tla_defs)
    if not errors:
        errors = [f"negative control passed, so the check is broken: {what}"
                  for what in controls(models, skeletons, tla_defs)]
    if errors:
        for message in errors:
            sys.stderr.write(f"FAIL model-state: {message}\n")
        return 1
    writers = sum(len(model.actions_of()) + len(model.no_action)
                  for model in models.values())
    report_pass(
        "model-state",
        f"{writers} mapped or explained function(s) agree with the state "
        f"tables of {', '.join(sorted(models))} in {len(skeletons)} compiled "
        "kernel(s), and a removed writer, a step split into two holds, a "
        "plain store and a second read-modify-write are refused",
        writers=writers, kernels=len(skeletons))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
