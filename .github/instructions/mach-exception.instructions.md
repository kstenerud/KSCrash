---
applyTo: "Sources/KSCrashRecording/Monitors/KSCrashMonitor_MachException*,Tests/KSCrashRecordingTests/KSCrashMonitor_MachException_Tests.m"
---

# Mach exception monitor decisions

Settled decisions for the Mach exception monitor. Do not flag code that follows
them. When a decision changes or a new one is made, it is recorded here.

- **The handler registers with `EXCEPTION_IDENTITY_PROTECTED`, and falls back
  to `EXCEPTION_DEFAULT` only when the kernel refuses it.** A process under
  Enhanced Security's runtime platform restrictions is killed (`EXC_GUARD`,
  `SET_EXCEPTION_BEHAVIOR`) for setting a behavior that sends the receiver a
  task or thread port. Rosetta refuses the protected behavior with
  `KERN_INVALID_ARGUMENT` and does not enforce the restriction, so the fallback
  runs only there. `EXCEPTION_STATE_IDENTITY_PROTECTED` is not an option: iOS 15
  to 17 refuse it.
- **The classic message's task port is compared with `mach_task_self()` as it
  is.** With Developer Mode off, xnu puts read ports in the message, but when
  the message lands in the task the ports belong to, it swaps in the control
  ports (`ipc_kobject_label_substitute_task_read` and `_thread_read`, added in
  the same release that started sending read ports). Our own exception arrives
  as `mach_task_self()`, and a child's port is never swapped. xnu's own test,
  `tests/ipc/mach_exc_port_substitute.c`, asserts this with Developer Mode off.
  Comparing pids with `pid_for_task` gives the same answers.
- **An exception from another process is declined, and the handler keeps
  waiting.** A child process inherits the task's exception ports, so a helper
  the app spawned that faults sends its exception here. Handling it wrote a
  fatal report about the parent and turned the parent's Mach and signal
  monitors off.
- **A failed receive stops the handler without a report.** Nothing usable
  arrived, and the buffer may still hold the last request, possibly one
  already declined. The handler puts the original ports back and destroys its
  port, which fails any message still queued on it and sends that fault on to
  the signal handler. Returning without that would leave the task's ports
  naming a port no thread reads, and the next fault would wait on it forever.
  Once the other handler has taken the monitor down, the ports are left alone:
  they may belong to someone registered since. A body error is not one of
  these failures: its header arrived and a faulting thread waits on the reply,
  so it is declined like another process's exception.
- **Only messages from the kernel, or forwarded by a handler in this process,
  are read.** A child process inherits the task's exception ports and can
  send the handler anything. The receive asks for the audit trailer, and a
  message from any other sender is declined unread, like another process's
  exception, with its rights given up by `mach_msg_destroy`, which goes by
  what the kernel says the message carries. Reading one would let a child
  have its message reported as this process's crash, make the handler give
  up port names of its choosing, or get the process killed by naming one of
  its receive rights as the identity token. It is declined rather than
  dropped because under Rosetta a child sends its own exception, not the
  kernel, and waits on the reply: dropped, the child hangs.
- **A message's id and layout go unchecked, and an oversized message stops
  the handler.** Past the sender check, a message comes from the kernel, which
  sends only the format the port is registered for, or from this process,
  whose code could already do anything to it. A message too large for the
  buffer can only come from a hostile child process on macOS, and the worst it
  does is stop the Mach handler for the rest of the run, with the signal
  monitor still reporting crashes. Neither is worth the code.
- **The fault signals are unblocked before the handler replies.** `abort()`
  blocks every signal process-wide before raising `SIGABRT`, and a thread that
  faults meanwhile is handed a signal it cannot take once the exception is
  declined: it faults again and again and the process never exits.
- **`EXC_GUARD` is not in the mask.** Outside Developer Mode the kernel refuses
  to deliver a fatal guard exception to an exception port
  (`task_exception_notify`), so the handler would see only non-fatal ones, and
  it treats every exception it takes as a crash: it writes a fatal report and
  uninstalls itself.
- **A handler installed later that forwards with only the classic formats does
  not reach this one.** PLCrashReporter's Mach mode builds the forwarded message
  itself and knows no identity-protected format, so the signal monitor reports
  those crashes. Reaching it would mean registering a behavior the restrictions
  kill the process for.
- **Restoring an inherited classic port is left as it is.** An Enhanced Security
  process that inherited a port registered with a classic behavior is killed
  when the handler restores it: after the report is written, or, after a
  failed receive, with no report at all. Nothing cheap at crash time says
  whether the process is under the restrictions.
