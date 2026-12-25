# GitHub issue #2567: in a -g build, locals of disjoint blocks share stack
# slots, and each block with locals is a scope of its own for the debugger.
# Read the locals of debug_abi_scopes by name at each call of a stop function:
# a name of the block has its value there, also one that another block uses
# too, and a name of another block is not found. Then two arms must have
# shared a slot, or this lane would prove nothing about sharing.
set confirm off
set pagination off
break debug_abi_stop_first
break debug_abi_stop_second
break debug_abi_stop_turn
python
import gdb


def local(name):
    try:
        return int(gdb.parse_and_eval(name))
    except gdb.error:
        return None


def expect(**values):
    gdb.execute("continue")
    gdb.execute("up", to_string=True)
    found = {name: local(name.replace("__", ".")) for name in values}
    if found != values:
        raise gdb.GdbError(f"debug-locals-gdb: read {found}, expected {values}")
    return {int(gdb.parse_and_eval("&" + name)) for name, value in values.items()
            if value is not None and "__" not in name}


first = expect(fd=100, count=101, path=None, twice=None)
second = expect(fd=103, path=102, count=None, twice=None)
for turn in (0, 1, 3):
    expect(twice=2 * turn, words__w0=2 * turn, words__w2=2 * turn + 2, fd=None)
if not first & second:
    raise gdb.GdbError("debug-locals-gdb: the two arms share no slot")
gdb.write("debug-locals-gdb: five stops read\n")
end
delete
