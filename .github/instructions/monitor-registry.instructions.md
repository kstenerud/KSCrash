---
applyTo: "Sources/KSCrashRecordingCore/KSCrashMonitorRegistry.c,Sources/KSCrashRecordingCore/include/KSCrashMonitorRegistry.h,Sources/KSCrashRecordingCore/KSCrashMonitor.c,Sources/KSCrashRecordingCore/include/KSCrashMonitor.h,Sources/KSCrashRecordingCore/include/KSCrashMonitorAPI.h,Sources/KSCrashMonitorPlugins/**,Sources/KSCrashRecording/KSCrashReportStoreC.m,Tests/KSCrashRecordingCoreTests/KSCrashMonitorRegistry_Tests.m,Tests/KSCrashMonitorPluginsTests/**"
---

# Monitor registry decisions

Settled decisions for how the system registers monitors, what it knows about
them, and what it may call inside a crash handler. Do not flag code that follows
them. When a decision changes or a new one is made, it is recorded here.

- **No plugin code runs inside a crash handler, except its event hook.** A crash
  handler cannot touch the Swift runtime ("this can be within a signal call and
  we can't touch swift during that time"), and a plugin may be Swift. So inside a
  crash handler the system never asks a plugin anything: not whether it is
  enabled, not its flags, not its id. The one plugin callback that runs there is
  `addContextualInfoToEvent`, which must be async-signal-safe C, and which may be
  NULL. `kscmr_disableAsyncSafeMonitors` only ever considers built-ins.
- **A Swift monitor's crash-time code is `unsafeCallbacks`.** `CrashMonitor`
  exposes `var unsafeCallbacks: UnsafeMonitorCallbacks`, read once when the
  monitor is created, holding C function pointers in the mould of the install's
  `UnsafeCrashTimeCallbacks`. Its one slot is `willHandleEvent`. The names were
  chosen over "crash time" and over `willReportEvent` (an event can still be
  dropped after the hook runs) and `willWriteReport` (already a different hook
  on `UnsafeCrashTimeCallbacks`). A monitor that sets none has no hook.
- **A monitor's kind comes from how it was registered.** `kscm_addBuiltInMonitor`
  registers a built-in, and only the built-in table (`setMonitors` in
  `KSCrashC.c`) calls it. Everything else, `kscm_addPluginMonitor`, is a plugin.
  A monitor cannot opt in or out by declaring flags. `KSCrashMonitorKind` is an
  enum so more kinds can follow.
- **Built in and async-safe are different things.** `KSCrashMonitorFlagAsyncSafe`
  still means only that a monitor's `setEnabled` is safe in a crash handler, which
  is what picks the monitors disabled on a fatal event. Being built in is what
  lets a monitor's callbacks run on the crash path at all. Limiting the crash path
  to async-safe monitors would stop Lifecycle recording `cleanExit` for a crash.
- **The system asks a monitor about itself once, when it is added.** Each entry
  holds its own copy of the monitor's table, its id (a fixed char array) and its
  flags, plus its kind and, for a plugin, its enabled state. Nothing calls
  `monitorId` or `monitorFlags` on a registered monitor again: lookups, the enable
  pass, the crash path and the store's stitch walk (`KSCrashStitchableMonitor`)
  all read the copy. The places that still call a table directly only ever reach
  a built-in's static C table (install's reserved-id check,
  `isCrashOfMonitorType`), or are the monitor describing its own event
  (`kscm_fillMonitorContext`).
- **Entries live by value in static memory, with no lock and no heap.** An entry
  is claimed with a CAS on its `state`, filled in, and only then marked live; a
  reader trusts only a live entry. Nothing in an entry points into the monitor's
  memory except the table's own `context`. Rejected on the way: a kind marker per
  slot of the old pointer array (slots are reused without a lock, so a plugin
  could land under a stale "built in" marker), a separate list of built-in table
  pointers, a writer spinlock with per-slot generation counters (too much
  machinery), and heap entries that are never freed.
- **Identity is the monitor, not the caller's pointer.** The registry does not
  hold the table a caller passed in, so two tables are the same monitor when they
  share a `context` and a `monitorId` function. Adding the same monitor again is
  skipped quietly; a different monitor claiming a taken id still asserts in debug.
  `kscm_getMonitor` returns the registry's copy.
- **Removal is a test seam.** The install fixes the monitors for the whole run
  (#1042), so an entry is written once and never changes in an app. An entry that
  `kscm_removeMonitor` frees can be reused while a reader is looking at it, which
  only tests can do.
- **The system owns a plugin's enabled state.** The system decides whether a
  monitor runs, so it holds that state: the enable pass and
  `kscm_setMonitorEnabled` set it, and a plugin's `setEnabled` is only a
  notification, sent when the state actually changes. The bridge keeps no flag of
  its own; `host.isEnabled` asks the system by id
  (`kscm_isMonitorEnabledById`), because install registers a copy of each
  plugin's table, never the table itself.
- **Built-ins keep their own `isEnabled` for now.** Signal, MachException,
  CPPException and NSException report enabled only when their handler actually
  installed, so for them enabled is not just what the system asked for. Moving
  them over needs `setEnabled` to return whether it worked, which belongs to the
  monitor-base refactor.
- **"Plugins do not count toward a working install" stays on the flag.** The
  enable pass still leaves out monitors declaring `KSCrashMonitorFlagPlugin`,
  read from the stored flags, so that behaviour did not change with the kind.
- **The profiler's self-registration is a workaround.** `ProfileMonitor.shared`
  adds and enables itself only because that is its one way into report writing.
  If report writing opens up some other way, the self-registration goes.

## Decided for later

- **DiskMonitor and BootMonitor move onto the monitor layer** ([#1048](https://github.com/kstenerud/KSCrash/issues/1048)),
  keeping `DiskMonitor.plugin()` and `BootMonitor.plugin()` and their ids.
  DiskMonitor's free-storage refresh at event time stays its own C function
  (`kscm_system_refreshFreeStorageAtEvent`), handed over as
  `unsafeCallbacks.willHandleEvent`. BootMonitor records the boot time in
  `monitorsDidEnable`.
- **The monitors are fixed at install** ([#1042](https://github.com/kstenerud/KSCrash/issues/1042)):
  adding, removing, enabling and disabling a monitor after install become test
  seams, and the profiler registers at install like every other monitor.
- **Built-ins move to system-owned enabled state with the monitor-base
  refactor,** after the hang PRs ([#1045](https://github.com/kstenerud/KSCrash/pull/1045),
  [#1018](https://github.com/kstenerud/KSCrash/pull/1018)) land, since it
  touches every monitor. `setEnabled` then reports whether the monitor actually
  turned on, and `isEnabled` leaves the table.
