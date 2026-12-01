# Arm the UART DDB fixture while all QEMU CPUs are stopped by GDB.
python
import gdb
from gdb_progress import physical, physical_mode

saved_mode = physical_mode()
request = int(gdb.parse_and_eval("$takibi_hang_request"))
with physical():
    if not physical_mode():
        raise gdb.GdbError("QEMU did not enable physical memory mode")
    gdb.execute("set {unsigned long}&uart_irq_hang_request = $takibi_hang_request")
    if int(gdb.parse_and_eval("*(unsigned long *)&uart_irq_hang_request")) != request:
        raise gdb.GdbError("hung-core request readback mismatch")
if physical_mode() != saved_mode:
    raise gdb.GdbError("QEMU did not restore its physical memory mode")
end
detach
