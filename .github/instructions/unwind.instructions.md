---
applyTo: "Sources/KSCrashRecordingCore/Unwind/*,Sources/KSCrashRecordingCore/include/Unwind/*,Tests/KSCrashRecordingCoreTests/KSUnwind*"
---

# Unwinder decisions

Settled decisions for the unwind cursor and the compact unwind decoders. Do not
flag code that follows them. When a decision changes or a new one is made, it is
recorded here.

- **On arm, the top of a stack is reported as the PC, then LR, then the return
  address the top frame itself unwinds to, unless that is the address LR gave.**
  The registers do not say whether the top function has saved its return
  address. A function that has set up its frame keeps it in its frame record,
  while a leaf, a function in its prologue or at its ret, and a call through a
  bad pointer have it only in LR. Unwind info gives a function one shape,
  prologue and epilogue included, so it cannot tell these apart either.
  Reporting both never loses the caller.
- **A stale LR frame is accepted.** A frame-based function that has made a call
  shows its own last return address as frame 1. Dropping that frame takes
  knowing whether the frame record is in place, which means reading the
  instructions around the PC, a heuristic on the crash path that was considered
  and not built. If it is ever built, `brk` has to end straight-line code: a
  Swift function ends in a trap and the next function's prologue follows it.
- **An LR equal to the PC is reported like any other.** It is the stale LR frame
  at the same address (the thread stopped on the instruction after a call that
  returned), and it is what puts `_assertionFailure` twice at the top of a
  `fatalError` stack. Skipping it would treat one register two ways, and it
  loses a real caller when a function sits directly after a caller that ends in
  a noreturn call to it. Whoever reads a report can collapse two identical
  frames, and nobody can put back a missing one.
- **Unwind entries are not function boundaries.** The linker merges
  neighbouring functions with the same encoding into one entry, so an entry's
  start says nothing about where a function starts. A rule such as "LR points
  into the top function" or "the PC is a function's first instruction" cannot be
  built on them.
- **A compact encoding of zero is a function with no unwind info, not a leaf.**
  The decoder fails and the next method gets the frame, which in practice is the
  frame-record walk. Such a function can keep a frame record and make calls, and
  every syscall stub has this encoding. Known gap: one that has pushed nothing,
  called from a function that keeps no frame record, loses the frame after its
  caller.
- **A frameless arm64 function returns through LR, whatever its stack size.** LR
  is only known for the top frame. For any other frame the cursor passes zero
  and the decoder fails, so the next method gets the frame.
- **The PC is reported whatever it is.** A call through a null or dangling
  function pointer leaves it at zero or outside every image, and the callers are
  still there to walk. A context whose PC, LR and FP are all zero was never
  filled in and has no frames.
- **A PC in the NULL page has no frame to unwind.** No code ran there, so the
  walk carries on from LR with SP and FP untouched, and the caller is unwound
  with its own unwind info. Following the frame record in FP instead skips a
  caller that keeps no record, and drops a caller whose return address equals
  LR. A PC outside every image but not in the NULL page still gets the
  frame-record walk, because code may have run there and pushed a record.
- **The first frame-record step is not held to the SP the thread stopped with.**
  The frame-record walk stops when SP fails to move up between steps. A
  trampoline that has switched stacks has SP on one stack and its frame records
  on another, so that first comparison says nothing. The check on the frame
  pointer itself (each record sits above the last) still applies from the first
  step.
- **An address is judged as it is reported, with its upper bits stripped.** The
  NULL page check normalises first, so a scratch value in LR such as
  `0x8000000000000010` is not reported as `0x10`.
- **x86 is separate.** It has no LR, and what it gets wrong at the top of a
  stack is [#1072](https://github.com/kstenerud/KSCrash/issues/1072).
- **The cursor never walks from registers on watchOS.** Thread state cannot be
  read there and the Mach and signal monitors are compiled out, so a watch
  backtrace comes from `backtrace()` or the NSException. The frame-record walk
  reads pointer-sized slots, which is wrong for arm64_32 where a record is two
  8-byte slots, and it is unreachable for that reason. It is not a finding.
