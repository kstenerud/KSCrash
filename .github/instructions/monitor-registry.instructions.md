---
applyTo: "Sources/KSCrashRecording/KSCrashC.c,Sources/KSCrashRecordingCore/KSCrashMonitorRegistry.c,Sources/KSCrashRecordingCore/include/KSCrashMonitorRegistry.h,Sources/KSCrashRecordingCore/KSCrashMonitor.c,Sources/KSCrashRecordingCore/include/KSCrashMonitor.h,Sources/KSCrashRecordingCore/include/KSCrashMonitorAPI.h,Sources/KSCrashMonitorPlugins/**,Sources/KSCrashRecording/KSCrashReportStoreC.m,Tests/KSCrashRecordingCoreTests/KSCrashMonitorRegistry_Tests.m,Tests/KSCrashMonitorPluginsTests/**"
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
- **No plugin Swift runs while this process's threads are suspended.** That is
  the same hazard as a crash handler: a suspended thread can hold a lock the
  Swift code needs. `MonitorHost.handle` refuses an event that would record
  every thread of this process (`.suspendsThisProcess`) before it reaches
  `notify`, since the monitor's own Swift runs while the report is written.
  Keeping the suspended interval in C instead was rejected: a Swift monitor's
  report section cannot be written without running Swift.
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
- **The id is the monitor.** The id already routes report sections, sidecar
  directories and stitching, and entries hold everything else by value, so after
  the add every call names a monitor by its id: `kscm_setMonitorEnabled`,
  `kscm_isMonitorEnabled`, `kscm_removeMonitor` and `kscm_getMonitor`. Only the
  adds take a table, because the table is what gets copied in. A monitor without
  a real id (NULL, empty, or the unset placeholder) cannot be added, and any add
  under an id already registered is refused and asserts in debug, including the
  same monitor added twice. Rejected: matching tables by `context` plus
  `monitorId` function, which stood in for the pointer equality the registry
  had while it held pointers, and kept a "same monitor again" case that a fixed
  set of monitors has no use for. A bridge that was never registered answers for
  whichever monitor holds its id; with the id as the identity that is the right
  answer, and nothing outside the system can ask.
- **Monitors are changed one at a time, and an overlapping change is refused.**
  An add or a removal swaps a per-list `isChanging` flag at its start; one that
  finds it already set (a second thread, or a monitor's own callback during a
  removal) logs, asserts in debug, and does nothing. That makes the add's "is the
  id there, then claim an entry" safe as two steps without anything waiting on
  another thread, and the crash path, which only reads, never looks at the flag.
  The monitors are fixed at install
  ([#1042](https://github.com/kstenerud/KSCrash/issues/1042)), so real code never
  trips it. Rejected: a lock (the registry sits on the crash path, and nothing
  there may lock), and settling a same-id race after the fact by scanning, waiting
  for entries still being filled in and backing the loser out (backing out
  disabled the monitor the winner shared, and the wait deadlocked an add made from
  a disable callback).
- **A plugin's teardown overlapping a hook in flight, and a queued UI enable
  landing after a disable, are left to #1042.** Both need a monitor enabled or
  disabled after install, which
  [#1042](https://github.com/kstenerud/KSCrash/issues/1042) makes test-only.
- **A failed install is final, and uninstalls what it registered.** What fails
  an install is the configuration or the device (a path too long, a directory
  that cannot be created, a store that will not start, a refused plugin), and
  none of that changes by asking again, so the C install keeps the failure and
  answers every later call, of either install kind, with it, instead of
  spending the app's launch time failing again. Validation in Swift refuses a
  configuration before anything is touched and is not an install, so it stays
  repeatable. The cleanup is an uninstall (`uninstallMonitors`): every built-in
  and plugin the attempt registered is disabled and removed, so nothing keeps
  running and no entry points at a plugin object its caller releases. Rejected:
  a retry path, which needed the previous attempt's strings freed and built-ins
  re-added without tripping the duplicate-id refusal, and which nothing used.
- **Removal is a test seam.** The install fixes the monitors for the whole run
  (#1042), so an entry is written once and never changes in an app. An entry that
  `kscm_removeMonitor` frees can be reused while a reader is looking at it, which
  only tests can do.
- **The system owns a plugin's enabled state.** The system decides whether a
  monitor runs, so it holds that state: the enable pass and
  `kscm_setMonitorEnabled` set it, and a plugin's `setEnabled` is only a
  notification, sent when the state actually changes.
- **A running monitor is an enabled monitor.** A monitor starts its work when
  told it is enabled and stops it when told it is disabled, so it never asks.
  `MonitorHost` has no `isEnabled`: anything a monitor can read, it can read from
  inside its own enable callback, and the order below needs that read to be
  impossible. A monitor whose events come from outside its control (an API the
  app calls) keeps its own flag if it needs one; that is the cost, against an API
  inviting every monitor to depend on the state at the wrong moment.
- **A plugin counts as enabled only once its enable callback returns, and stops
  counting before its disable callback runs.** The crash path runs a plugin's
  event hook only while it counts as enabled, so the hook never runs against a
  half-started or half-stopped plugin. This holds for every enable, whenever it
  happens, without a second flag per entry or a global "startup is done" flag.
  Rejected: a hook flag separate from the enabled state (needed only while the
  state is readable during the callback), and a global flag opened after the
  enable pass (covers only enables at install, and leans on #1042 holding).
  The check and the change are two steps, so two enables racing could both
  notify; enabling happens once, from one thread ([#1042](https://github.com/kstenerud/KSCrash/issues/1042)),
  so that race is not guarded against.
- **Events from a disabled monitor are not gated.** A monitor raises events only
  from work it started when enabled, so neither `MonitorHost.handle` nor `notify`
  checks the state. A disabled monitor raising an event is a monitor that did not
  stop its own work.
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
- **Enabling reports whether the monitor started, for plugins and built-ins
  alike, with the monitor-base refactor,** since the table's `setEnabled` is
  implemented by every monitor. A monitor that failed
  to start stays disabled, so "running means enabled" holds when a start fails
  too: otherwise the crash path would run its hook with nothing set up, and its
  reports would read as if it had been watching. The system then counts a
  plugin enabled once its enable callback returns success, the Swift
  `enabledDidChange` returns that result, built-ins move to system-owned enabled
  state, and `isEnabled` leaves the table. Only enabling returns a value: a
  monitor is off once disabled, whatever its teardown did.
- **The default table goes, with the monitor-base refactor.** `kscma_initAPI`
  fills every slot a monitor left NULL with a no-op, and its id callback answers
  the "unset" placeholder. Without it, every monitor fills in its own table, so a
  slot it forgot is a NULL the add refuses rather than a no-op that hides the
  mistake. It changes every built-in and C plugin table, the same tables the
  refactor reshapes.
