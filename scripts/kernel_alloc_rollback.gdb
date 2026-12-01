# GitHub issue #414: fail exactly one acquisition inside
# scheduled_process_alloc's chain, from the debugger side, and let the
# kernel's own rollback run.
#
# GitHub issue #425 made the compiler's AArch64 variant-return convention
# available to GDB. Each injection below returns a payload-free OutOfMemory
# case directly, so the lane never edits allocator state.
#
# $alloc_rollback_point is selected by the runner:
#   1 process record, 2 kernel stack run, 3 address-space root,
#   4 image record, 5 fd context, 6 address-space backing record,
#   7 the copy-on-write copy behind a read(2) store.
#
# Every point arms after the process-pool baseline and inside the first
# process-table probe. That probe reports a failed allocation and continues,
# leaving the boot alive to produce the end-of-run accounting. Each breakpoint
# is removed after one hit so only one acquisition fails.
set confirm off
set pagination off
# Armed at the table probe itself, not at the probes' start, so a probe that
# allocates a process earlier cannot absorb the refusal (#1312).
break scheduled_process_table_probe
continue
delete
printf "alloc-rollback: armed after the pooled-record baseline\n"

if $alloc_rollback_point == 1
  break scheduled_process_alloc_pending
  continue
  delete
  # GitHub issue #745: the record pool is a RegionPool; its Held
  # allocation answers ProcessPoolAlloc.
  break process_pool_alloc_held
  continue
  delete
  takibi-force-variant-return ProcessPoolAlloc OutOfMemory
  printf "alloc-rollback: forced point=process-record\n"
else
  if $alloc_rollback_point == 2
    break scheduled_process_alloc_finish
    continue
    delete
    # Catch the miss before asking for any of its backing pages.
    set $alloc_thread = $_thread
    break page_stack_backing_alloc thread $alloc_thread
    continue
    delete
    python
# The first allocation is in the entry. The last of the tail's six linked
# calls is the seventh overall. Arm on its return PC, independent of stops
# at the same callee from other call sites.
thread = gdb.selected_thread().global_num
tail_entry = int(gdb.parse_and_eval("&page_stack_backing_alloc_tail"))
tail_block = gdb.block_for_pc(tail_entry)
instructions = gdb.selected_frame().architecture().disassemble(tail_block.start, tail_block.end - 1)
calls = [insn for insn in instructions
         if insn["asm"].split()[0] == "bl" and insn["asm"].endswith("<page_alloc>")]
if len(calls) != 6 or any(insn["length"] != 4 for insn in calls):
    raise gdb.GdbError("stack rollback: expected six direct page allocations in the backing allocator tail")
return_pc = calls[-1]["addr"] + calls[-1]["length"]
request = gdb.Breakpoint("page_alloc", internal=True)
request.thread = thread
request.condition = "$x30 == %#x" % return_pc
try:
    gdb.execute("continue", to_string=True)
    callee = gdb.selected_frame()
    caller = callee.older()
    if (gdb.selected_thread().global_num != thread or callee.name() != "page_alloc"
            or caller.name() != "page_stack_backing_alloc_tail" or caller.pc() != return_pc):
        raise gdb.GdbError("stack rollback: did not reach the seventh request from the backing allocator tail")
finally:
    request.delete()
gdb.write("alloc-rollback: seventh stack request at %#x\n" % calls[-1]["addr"])
gdb.execute("takibi-force-variant-return PageAllocResult OutOfMemory")
tail = gdb.selected_frame()
if tail.name() != "page_stack_backing_alloc_tail":
    raise gdb.GdbError("stack rollback: refusal did not return to the backing allocator tail")
tail_return = gdb.Breakpoint("*%#x" % tail.older().pc(), internal=True)
free = gdb.Breakpoint("page_free", internal=True)
tail_return.thread = thread
free.thread = thread
try:
    for _ in range(6):
        gdb.execute("continue", to_string=True)
        frame = gdb.selected_frame()
        if (frame.name() != "page_free"
                or frame.older().name() != "page_stack_backing_alloc_tail"):
            raise gdb.GdbError("stack rollback: expected a page free from the backing allocator tail")
    gdb.execute("continue", to_string=True)
    if gdb.selected_frame().name() != "page_stack_backing_alloc":
        raise gdb.GdbError("stack rollback: expected the tail to return after six page frees")
finally:
    free.delete()
    tail_return.delete()
gdb.execute("finish", to_string=True)
if gdb.selected_frame().name() != "scheduled_process_alloc_finish":
    raise gdb.GdbError("stack rollback: backing allocator did not return to admission")
gdb.write("alloc-rollback: stack prefix freed=6\n")
end
    printf "alloc-rollback: forced point=stack-run\n"
  else
    if $alloc_rollback_point == 3
      break scheduled_process_alloc_finish
      continue
      delete
      break address_space_allocate_root
      continue
      delete
      set $alloc_thread = $_thread
      break page_alloc thread $alloc_thread
      ignore $bpnum 1
      continue
      delete
      takibi-force-variant-return PageAllocResult OutOfMemory
      printf "alloc-rollback: forced point=address-space-root\n"
    else
      if $alloc_rollback_point == 4
        break scheduled_process_alloc_finish
        continue
        delete
        # #672: the record's pool is a built-in region_pool; its ensure
        # answers a bool, forced false on this core's first call.
        set $alloc_thread = $_thread
        break process_image_record_ensure thread $alloc_thread
        continue
        delete
        return (unsigned char)0
        printf "takibi-force-variant-return: bool false via registers\n"
        printf "alloc-rollback: forced point=image-record\n"
      else
        if $alloc_rollback_point == 5
          break scheduled_process_alloc_finish
          continue
          delete
          # #672: the context pool is a built-in region_pool; its ensure
          # answers a bool, forced false on this core's first call.
          set $alloc_thread = $_thread
          break unified_fd_context_ensure thread $alloc_thread
          continue
          delete
          return (unsigned char)0
          printf "takibi-force-variant-return: bool false via registers\n"
          printf "alloc-rollback: forced point=fd-context\n"
        else
          if $alloc_rollback_point == 6
            # #672: the backing record's pool grows through the page
            # allocator, and a refused backing used to be built into as if
            # it existed. Fail the record itself: since #693 step 5,
            # address_space_ensure_root allocates it before allocate_root,
            # and the answer is a variant whose Missing has no payload.
            break scheduled_process_alloc_finish
            continue
            delete
            set $alloc_thread = $_thread
            break address_space_ensure_root thread $alloc_thread
            continue
            delete
            # Stop before the prologue can reuse the incoming x8 result buffer.
            eval "break *%p thread %d", &address_space_backing_ensure, $alloc_thread
            continue
            delete
            takibi-force-variant-return AddressSpaceBackingReady Missing
            printf "alloc-rollback: forced point=address-space-backing\n"
          else
            if $alloc_rollback_point == 7
              # #725: the private copy of a shared copy-on-write page that
              # read(2) is about to store into. The probe shares the page
              # with a sibling address space, so the resolve takes its
              # allocating path; fail that allocation once.
              break kernel_syscall_cow_read_probe
              continue
              delete
              set $alloc_thread = $_thread
              break address_space_resolve_cow thread $alloc_thread
              continue
              delete
              break page_alloc thread $alloc_thread
              continue
              delete
              takibi-force-variant-return PageAllocResult OutOfMemory
              printf "alloc-rollback: forced point=cow-read\n"
            else
              error "unknown alloc-rollback point; expected 1 through 7"
            end
          end
        end
      end
    end
  end
end

# gdb-multiarch's batch mode detaches when the command list ends, and an
# automatic detach resumes a target stopped at the breakpoint. There is
# deliberately no trailing continue.
