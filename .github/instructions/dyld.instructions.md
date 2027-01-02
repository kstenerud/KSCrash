---
applyTo: "Sources/**/*.c,Sources/**/*.cpp,Sources/**/*.h,Sources/**/*.m,Sources/**/*.mm,Sources/**/*.swift"
---

# dyld decisions

Settled decisions for how KSCrash learns about images and symbols. Do not flag
code that follows them, and do not propose what they reject. When a decision
changes or a new one is made, it is recorded here.

- **Never call a dyld function that takes dyld's locks.** Among them are `dladdr`,
  `dlopen`, `dlsym`, `dlclose`, `_dyld_get_image_header`, `_dyld_get_image_name`,
  `_dyld_get_image_vmaddr_slide`, `_dyld_find_unwind_sections`, the
  `_dyld_register_func_for_*` functions and the `dyld_image_*_containing_address`
  functions. Assume any other one does until dyld's source says otherwise. Each
  can take the loaders lock, which a `dlopen` holds while it loads and links
  images. KSCrash suspends threads, in a crash handler, for a hang and on every
  profiler sample, and a suspended thread never releases a lock. Calling one of
  these then waits forever: the crash report is never written, or the app freezes
  for good. Our dyld notifier runs while dyld holds its locks, so the rule covers
  it too.
- **A fast path that skips the lock does not make a function safe.** `dladdr` can
  answer without the lock for code in the shared cache and for an image that never
  unloads, and takes it for anything else. Which one happens depends on the
  address, the OS and whether this is the simulator, which has no shared cache
  shortcut.
- **The rule holds outside crash handlers too.** The image and symbol lookups
  serve the handlers, the profiler and install alike, so a call that is safe where
  it is added is one caller away from a place where it is not.
- **What to use instead.** Images come from `dyld_all_image_infos`, whose address
  `task_info(TASK_DYLD_INFO)` gives, and from our notifier on that struct. Anything
  about one image comes from its mapped Mach-O header, and an image missing from
  the list is found with `vm_region_64`. `ksbic_*` and `ksdl_*` already do this, so
  use them (`ksdl_dladdr` for `dladdr`). `getsectiondata` takes no lock and is
  allowed.
- **Some calls reach these locks without naming a dyld function.** A throw or
  rethrow unwinds through `_dyld_find_unwind_sections`. The first touch of a
  `thread_local` on a thread has dyld allocate its storage with `malloc`, and takes
  a dyld lock on older systems. Foundation calls dyld too, `[NSBundle mainBundle]`
  for one. All of it has to happen before we suspend threads, or not at all. The
  C++ terminate handler breaks this for its stack cursors when there is no active
  exception ([#1135](https://github.com/kstenerud/KSCrash/issues/1135)).
- **These uses of ours stay, and none is a precedent for looking up images or
  symbols.** Each is safe because the thread that makes the call is not one that has
  to resume the lock's holder: if it waits, whoever suspended the holder resumes it.
  - The C++ exception monitor's `dlsym` calls, at install and on the first throw
    that reaches its `__cxa_throw`. They resolve C++ runtime functions that have
    no other source.
  - The rethrow in its terminate handler, which reads the exception's description
    before the handler suspends the other threads.
  - `atexit` in the watchdog monitor, which calls `dladdr` inside libc on macOS. It
    runs at install.
- **Tests may call these functions.** A test compares our answer with dyld's, on
  a thread that suspends nothing.
