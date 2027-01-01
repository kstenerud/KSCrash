---
applyTo: "Sources/**/*.c,Sources/**/*.cpp,Sources/**/*.h,Sources/**/*.m,Sources/**/*.mm,Sources/**/*.swift"
---

# dyld decisions

Settled decisions for how KSCrash learns about images and symbols. Do not flag
code that follows them, and do not propose what they reject. When a decision
changes or a new one is made, it is recorded here.

- **Never call a dyld function that takes dyld's locks.** That is `dladdr`,
  `dlopen`, `dlsym`, `dlclose`, `_dyld_get_image_header`, `_dyld_get_image_name`,
  `_dyld_get_image_vmaddr_slide`, and the `_dyld_register_func_for_*` family.
  Each can take the loaders lock, which a `dlopen` holds while it loads and links
  images. KSCrash suspends threads, in a crash handler, for a hang and on
  every profiler sample, and a suspended thread never releases a lock. Calling
  one of these then waits forever: the crash report is never written, or the app
  freezes for good. Our dyld notifier runs while dyld holds its locks, so the
  rule covers it too.
- **A fast path that skips the lock does not make a function safe.** `dladdr`
  answers without the lock for an address in the shared cache or in an image that
  never unloads, and takes it for anything else. Which one happens depends on the
  address, the OS and whether this is the simulator.
- **The rule holds outside crash handlers too.** The image and symbol lookups
  serve the handlers, the profiler and install alike, so a call that is safe where
  it is added is one caller away from a place where it is not.
- **What to use instead.** Images come from `dyld_all_image_infos`, whose address
  `task_info(TASK_DYLD_INFO)` gives, and from our notifier on that struct. Anything
  about one image comes from its mapped Mach-O header, and an image missing from
  the list is found with `vm_region_64`. `ksbic_*` and `ksdl_*` already do this, so
  use them (`ksdl_dladdr` for `dladdr`). `getsectiondata` takes no lock and is
  allowed.
- **The `dlsym` calls in the C++ exception monitor are the only exception.** They
  resolve C++ runtime functions that have no other source, at install and on a
  throwing app thread, before KSCrash has suspended anything. That is not a
  precedent for image or symbol lookups.
- **Tests may call these functions.** A test compares our answer with dyld's, on
  a thread that suspends nothing.
