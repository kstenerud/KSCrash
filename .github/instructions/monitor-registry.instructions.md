---
applyTo: "Sources/KSCrashRecording/KSCrashC.c,Sources/KSCrashRecordingCore/KSCrashMonitorRegistry.c,Sources/KSCrashRecordingCore/include/KSCrashMonitorRegistry.h,Sources/KSCrashRecordingCore/KSCrashMonitor.c,Sources/KSCrashRecordingCore/include/KSCrashMonitor.h,Sources/KSCrashRecordingCore/include/KSCrashMonitorAPI.h,Sources/KSCrashMonitorPlugins/**,Sources/KSCrashRecording/KSCrashReportStoreC.m,Sources/KSCrashProfiler/**,Tests/KSCrashRecordingCoreTests/KSCrashMonitorRegistry_Tests.m,Tests/KSCrashMonitorPluginsTests/**"
---

# Monitor registry decisions

Settled decisions for how the system registers monitors, what it knows about
them, and what it may call inside a crash handler. Do not flag code that follows
them. When a decision changes or a new one is made, it is recorded here.

- **No plugin code runs inside a crash handler, except its event hook.** A crash
  handler cannot touch the Swift runtime ("this can be within a signal call and
  we can't touch swift during that time"), and a plugin may be Swift. So inside a
  crash handler the system never asks a plugin anything: not its flags, not its
  id. The one plugin callback that runs there is
  `willHandleEvent`, which must be async-signal-safe C, and which may be
  NULL. `kscmr_uninstallAsyncSafeMonitors` only ever considers built-ins.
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
  on `UnsafeCrashTimeCallbacks`). A monitor that sets none has no hook. The C
  table's slot has the same name, `willHandleEvent` (it was
  `addContextualInfoToEvent`): one hook, one name, and the name says when it
  runs, where the old one said one of the things a monitor might do in it.
- **A monitor's kind comes from how it was registered.** `kscm_addBuiltInMonitor`
  registers a built-in, and only the built-in table (`setMonitors` in
  `KSCrashC.c`) calls it. Everything else, `kscm_addPluginMonitor`, is a plugin.
  A monitor cannot opt in or out by declaring flags. `KSCrashMonitorKind` is an
  enum so more kinds can follow.
- **Built in and async-safe are different things.** `KSCrashMonitorFlagAsyncSafe`
  means only that a monitor's `onUninstall` is safe in a crash handler, which
  is what picks the monitors uninstalled on a fatal event. Being built in is
  what lets a monitor's callbacks run on the crash path at all. Limiting the
  crash path to async-safe monitors would stop Lifecycle recording `cleanExit`
  for a crash.
- **A monitor describes itself with data, and the system copies it once, when
  the monitor is added.** The table's `monitorId` and `flags` are fields, not
  callbacks, so learning who a monitor is runs none of its code. Each entry
  holds its own copy of the table, with the id copied into the entry's own
  array and the copy's `monitorId` pointed at that array, plus its kind and
  whether it is running. So nothing a monitor does to its table after the add
  has any effect, and the id's string need not outlive the add. Lookups, the
  install pass, the crash path and the store's stitch walk
  (`KSCrashStitchableMonitor`, whose table copy carries no id pointer, since
  the walk sorts and copies those and the id is the array beside it) all read
  the copy. Rejected: id and flags as callbacks the registry calls once, which
  is what this replaces: "asked once" was a rule each caller had to keep, where
  a field leaves nothing to ask.
- **Only the id is required, and there is no default table.** A table used to
  start as a copy of a default one whose every slot was a no-op and whose id
  was the placeholder "unset" (`kscma_initAPI`), so a slot a monitor forgot was
  a no-op that hid the mistake, and the system could not tell a monitor with no
  event hook from one that had left it out. Now a monitor writes its own table,
  a constant one for every built-in, and a slot it leaves NULL is a callback it
  does not have: the system checks before each call. A table without an id, or
  with one too long to hold whole, is refused at the add (`kscma_hasUsableId`),
  and Swift validation refuses it before that. "unset" is no longer special.
  Rejected: requiring `init` and the install hook, which four built-ins and
  most test monitors have no use for.
- **A monitor that cannot exist on a platform is not compiled there.** Signal
  and MachException sit wholly inside `KSCRASH_HAS_SIGNAL` and
  `KSCRASH_HAS_MACH`, getter and header declaration included, and the built-in
  table lists them under the same conditions. Before, each returned an empty
  table there.
- **Code that asks which monitor an event came from compares ids.** The report
  writer matches the event's id against each built-in's id constant
  (`KSCrashMonitorID_*`, declared in the monitor's header, outside any platform
  condition), and reaches for no monitor's table: a report can come from a
  monitor this platform or this install does not have. The install's
  reserved-id check reads the `monitorId` field of the built-in tables.
- **An event is stamped from the system's copy of its monitor.** A monitor
  raising an event names itself by id (`kscm_fillMonitorContext(ctx, id)`),
  and the id and flags written to the event are the ones the registry holds
  for that id, so a table changed after the add cannot change what its events
  say. The lookup takes no lock and runs no monitor code, so it is safe in a
  crash handler. An id the registry does not hold is written as given, with no
  flags; with the pipeline's real callbacks that cannot happen, since a monitor
  only gets them by being added. Rejected: reading the monitor's own table, as
  before, which was the last place the system took a monitor's word about
  itself after the add.
- **The callbacks are complete before any monitor is added**
  ([#1036](https://github.com/kstenerud/KSCrash/issues/1036)). A monitor is
  handed the pipeline's callbacks once, in `init`, when it is added, and it
  may keep a copy: the built-ins and the Swift bridge all do. So the install
  sets the sidecar path functions before it adds the built-ins and the
  plugins, and nothing is set on the callbacks after that. A monitor can only
  be added by the install, so no copy is made earlier. Rejected: handing out a
  pointer in place of a copy, or the system keeping the callbacks and the
  table losing `init`. Both guard against an add before install, which cannot
  happen, and the test tools use `init` to hand one monitor stub path
  functions of its own. The corpse-reporting install sets none of the path
  functions, on purpose: it has no sidecars.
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
  the add every call names a monitor by its id: `kscm_isMonitorRunning`,
  `kscm_getMonitor`, and the test seams that remove, install or uninstall one. Only the
  adds take a table, because the table is what gets copied in. A monitor without
  an id (NULL or empty) cannot be added, and any add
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
  stopped the monitor the winner shared, and the wait deadlocked an add made
  from a monitor's stop callback).
- **A plugin's teardown overlapping a hook in flight, and a queued UI install
  landing after an uninstall, cannot happen in an app.** Both need a monitor
  installed or uninstalled after the install, and the monitors are fixed once
  installed (see "The monitors are fixed for the run once they are installed").
  A failed install's cleanup is not a way in either: no install step can fail
  once the monitors are running, and cleanup and installing run on the
  installing thread, in order.
- **A failed install is final, and uninstalls what it registered.** What fails
  an install is the configuration or the device (a path too long, a directory
  that cannot be created, a store that will not start, a refused plugin), and
  none of that changes by asking again, so the C install keeps the failure and
  answers every later call, of either install kind, with it, instead of
  spending the app's launch time failing again. Validation in Swift refuses a
  configuration before anything is touched and is not an install, so it stays
  repeatable. The cleanup is one call, `kscm_removeAllMonitors`: every built-in
  and plugin the attempt registered is removed, so no entry points at a plugin
  object its caller releases. Rejected:
  a retry path, which needed the previous attempt's strings freed and built-ins
  re-added without tripping the duplicate-id refusal, and which nothing used.
- **The install's error carries what the failing step knew.** A step that fails
  knows more than its code: the path, the errno, the plugin's id. It used to
  log that and return the code alone. The failure the C install already keeps
  as final is now a record (`KSCrashInstallFailure`: code, path, errno, monitor
  id), filled in by the failing step and read with `kscrash_getInstallFailure`.
  The install calls still return the code. The record also counts the install
  calls that have got it (`callCount`), so a caller can tell a call that failed
  from a call that was answered with the earlier failure and did not run: the
  first is 1, and Swift throws anything later as
  `InstallError.failedEarlier(first, call:)`. The count is the one part that
  changes, so it is an atomic of its own and the getter copies the record out,
  where a pointer to the record would let a reader race a later install call.
  Swift's `InstallError` is built from the record: its cases carry those values
  and it describes itself in one sentence, so logging the error is enough. A path that is too long is kept whole, built on the heap, since the
  buffer it did not fit cannot hold it. `ksfu_makePath` and `kscrs_initialize`
  leave errno as the failing call's, so the step reads it. A path case that
  arrives without its path becomes `.unknown` with the raw code, never an empty
  string. The two codes no install returned (`CouldNotInitializeMemory`,
  `CouldNotSetLogFilename`) are gone. Rejected: an out-parameter on the install
  calls, whose strings the caller would have to own, when the failure already
  lives for the process. Which monitor did not start is not part of this error:
  a monitor that fails to start stays off and the install goes on.
- **The monitors are fixed for the run once they are installed**
  ([#1042](https://github.com/kstenerud/KSCrash/issues/1042)). The install adds
  its monitors and installs them, once (`kscm_installMonitors`). The list
  carries an `isFixed` flag, set when that pass starts, before the first
  monitor is told, so an add made from a monitor's own `onInstall` cannot land
  in an entry the pass has already gone by. From then on an add is refused and
  a second pass is refused, each logged and asserted in debug, as an
  overlapping change is. So in an app an entry is written once and never
  changes. The adds stay in the header, because the install is in another
  module; that is why the rule is checked at run time and not only by what the
  header offers.
- **Removing one monitor, installing or uninstalling one, and uninstalling all
  are test seams.** Nothing in the library does any of them after install. They
  are `kscm_testcode_removeMonitor`, `kscm_testcode_installMonitor`,
  `kscm_testcode_uninstallMonitor` and `kscm_testcode_uninstallAllMonitors`, in
  no header, with `kscm_testcode_addPluginMonitor` beside them for a suite that
  adds its monitor to a process another suite installed. Tests reach them
  through `MonitorTestControl.h` in `KSCrashTestTools` (`monitortest_*`), a
  test-only target: Swift tests cannot declare a C function themselves, and one
  wrapper keeps the declarations in one place. An entry a removal frees can be
  reused while a reader is looking at it, which only a test can cause.
- **A failed install takes its monitors back with one call, which is refused
  while any monitor is running.** `kscm_removeAllMonitors` is the only removal
  the library makes. An install fails before its monitors are installed (a refused
  plugin, a path), so nothing is running then. The one failure after it is the pass
  itself starting no monitor that counts, and that pass uninstalls whatever it
  did start (the plugins), so it too leaves nothing running. Monitors that are
  running stay for the run, so the call cannot be used to take a working
  install apart. With it the install keeps no list of its own plugins
  (`g_plugins` is gone): the registry holds a copy of each table. Rejected: a
  cleanup call that works at any time and reopens the set, which would have put
  a stronger call in the header than the three it replaced.
- **A monitor that fails to start does not fail the install.** It stays off and
  the install goes on, as a debugger-unsafe monitor does under a debugger. Only
  a pass that starts none of the monitors that count fails it.
- **Two paths still stop monitors mid-run, both inside a handler.** A fatal
  event, and the bail-out when more threads crash at once than there are
  handler slots, each uninstall the async-safe built-ins (Signal,
  MachException) through `kscmr_uninstallAsyncSafeMonitors`, so that a handler
  of ours that is still in place passes the crash on and does not report it a
  second time. After the bail-out the process may keep running without them.
  That call tells each of them whatever state it is in, running or not: a
  crash on another thread can land while one is part way through its
  `onInstall`, with its handler already in place and the system not yet
  counting it. So an async-safe monitor's `onUninstall` has to be safe to call
  at any moment, which is what the flag promises.
- **A monitor's table is not a way to control it.** A plugin's table is public
  (`MonitorPlugin.api`), so code can call its `onUninstall` slot directly. That
  stops the monitor's work while the system still counts it running. The fixed
  set does not cover it and does not try to.
- **The system holds whether a monitor is running, for every monitor.** The
  system decides whether a monitor runs, so it holds that: one flag in the
  monitor's registry entry, the same for a built-in and a plugin, set by the
  install pass and by nothing a monitor does. No monitor is asked, so the table
  has no slot for the question. Rejected: holding the four-value handler state
  (never set, set, restored, failed) in the registry, as the first design for
  this had it, since nothing in the system reads the difference between a
  monitor that never started, one that failed and one that was stopped.
- **A monitor has no enabled state.** "Enabled" was a switch, and since the
  monitors are fixed at install nothing flips one. The system installs a
  monitor and later uninstalls it, and in between the monitor is running: it
  starts its work in `onInstall` and stops it in `onUninstall`, so it never
  needs to ask, and nothing lets it. `MonitorHost` has no way to read the
  state: anything a monitor can read, it can read from inside its own
  `onInstall`, and the order below needs that read to be impossible. The word
  is gone from the monitor API: the table's hooks are `onInstall` and
  `onUninstall`, the calls are `kscm_installMonitors` and
  `kscm_isMonitorRunning`, the notifications are `notifyAllMonitorsInstalled`
  and `notifyRunContextReady`, and a Swift monitor implements `install()`,
  `uninstall()`, `allMonitorsDidInstall()` and `runContextDidBecomeReady()`.
  Rejected: keeping the word because it was used everywhere, which is what
  this change exists to undo. Four monitors had needed a second variable beside
  it to say what was true (`isEnabled && installedState == KSCM_Installed`).
- **"Installed" on a bridge would have meant two things, so the bridge says
  "registered".** `Monitor.isRegistered` and `MonitorHost.EventError
  .notRegistered` say the bridge has been added to the pipeline, which is true
  before its monitor's `install()` runs and after one that returned false.
  `kscrash_isInstalled` and `KSCrash.installedPlugin(_:)` are about KSCrash's
  own install and keep the word.
- **A monitor counts as running only once its `onInstall` has returned true,
  and stops counting before its `onUninstall` runs.** The crash path runs a
  monitor's event hook, and the notifications reach it, only while it counts as
  running, so neither ever runs against a half-started or half-stopped monitor,
  or against one that could not start. This holds for every install, whenever
  it happens, without a second flag per entry or a global "startup is done"
  flag. Rejected: a hook flag separate from the running state, and a global
  flag opened after the install pass (covers only that pass, and leans on #1042
  holding). The check and the change are two steps, so two installs racing
  could both call `onInstall`; installing happens once, from one thread
  ([#1042](https://github.com/kstenerud/KSCrash/issues/1042)), so that race is
  not guarded against. For a built-in this moved the moment its event hook
  starts running to the end of its `onInstall`, where its own flag used to open
  at the start: a crash on another thread while Lifecycle is part way through
  starting gets its report without Lifecycle's part.
- **`onInstall` says whether the monitor started, and a monitor that did not
  start is not running.** It returns true when the monitor is running. False
  means it could not start and has left itself stopped, and no `onUninstall`
  follows. Without that the system would count it running, run its hook in a
  crash handler with nothing set up, and write reports that read as if it had
  been watching. A missing `onInstall` means there is nothing to start, and the
  monitor counts as running. `onUninstall` returns nothing: a monitor is
  stopped once told, whatever its teardown did. The Swift `install()` returns
  the same result and defaults to true. Rejected, after being designed once:
  one `setEnabled(bool)` returning a result, whose result means nothing for a
  stop and whose two halves already had different contracts (only the stop is
  what `KSCrashMonitorFlagAsyncSafe` promises is safe in a handler).
- **Events from a monitor that is not running are not gated.** A monitor raises
  events only from work it started in `onInstall`, so neither
  `MonitorHost.handle` nor `notify` checks the state. A monitor that is not
  running and raises an event is a monitor that did not stop its own work.
- **Six monitors keep a variable of their own, because their own code reads
  it.** A monitor does not read the system's state (see "A monitor has no
  enabled state"), so one whose work can be reached from outside the two hooks
  holds its own gate, set in `onInstall` and cleared in `onUninstall`: Signal,
  MachException, CPPException and NSException, whose handler stays in place
  after an uninstall and has to pass on what reaches it; User, whose report
  functions the app calls whenever it likes; and Lifecycle, whose heartbeat
  timer can fire once more after it is cancelled. The Watchdog keeps its own
  logic for finishing a hang (see the watchdog decisions). The rest hold
  nothing: their hooks are the only code that touched the old flag.
  DiskMonitor has a timer too and holds nothing: a fire that is already
  running when the timer is cancelled only records the disk sizes once more,
  which is safe at any time.
- **A crash monitor's handler is never taken out to stop the monitor**
  ([#698](https://github.com/kstenerud/KSCrash/pull/698): "Disabling a monitor
  NEVER uninstalls it. The handler remains, and no-ops when disabled."). Taking
  it out restores whatever handler was there before, which cuts off any other
  crash reporter chained after this one. So for Signal, MachException,
  CPPException and NSException, `onUninstall` leaves the OS handler in place
  and closes the monitor's own gate, and the handler passes on what reaches it.
  Signal and MachException do remove their own handler, themselves, from inside
  it, once they have dealt with an event: that is what hands the crash to the
  next handler in the chain. That OS-level state is `handlerState`
  (`KSCM_HandlerState`), named for the handler so that "install" means one
  thing in those files.
- **"Plugins do not count toward a working install" stays on the flag.** The
  install pass still leaves out monitors declaring `KSCrashMonitorFlagPlugin`,
  read from the stored flags, so that behaviour did not change with the kind.

- **DiskMonitor and BootMonitor are `CrashMonitor` types on the Swift monitor
  layer** ([#1048](https://github.com/kstenerud/KSCrash/issues/1048)), the
  same shape as `UIMonitor`: `DiskMonitor.plugin()` and `BootMonitor.plugin()`
  come from the protocol, and the ids are unchanged. DiskMonitor's
  free-storage refresh at event time stays its own C function
  (`kscm_system_refreshFreeStorageAtEvent`), handed over as
  `unsafeCallbacks.willHandleEvent`. BootMonitor records the boot time in
  `allMonitorsDidInstall`. No shipped monitor writes its own C table from
  Swift any more.
- **`SidecarMetadataMonitorPlugin` is gone.** It was the base DiskMonitor and
  BootMonitor were first built on (a key-value sidecar of their own, recorded
  on a timer and stitched into the report's `system` section), and both left
  it within days for the System sidecar. Nothing used it after that. It was a
  second way to write a Swift monitor, outside the monitor layer, and it could
  only write into `system`, which is KSCrash's own section. With it gone, the
  only Swift code that fills in a C monitor table is the layer's bridge.
- **A launch stitches with the monitors it has**
  ([#1041](https://github.com/kstenerud/KSCrash/issues/1041), closed without a
  change). The store finds a stitcher through the registry, so a monitor this
  launch leaves out does not stitch the reports it saved in earlier launches.
  Which monitors a launch has is the app's choice, and an app that changes
  them between launches has chosen this too. Among the built-ins it only
  reaches the Watchdog, the one stitching monitor that can be left out: for one
  launch after `.hangs` is turned off, the report of a run that ended during a
  hang goes out as written, a fatal SIGKILL with no hang section. A plugin
  dropped between launches leaves its saved reports unstitched in the same way,
  and nothing could change that, so built-ins and plugins follow one rule.
  Rejected: adding every built-in on every install and installing only the
  chosen ones, and a separate table of built-in stitchers. Each adds a second
  state or a second lookup for one launch per device. The caller is told on
  `InstallConfiguration.monitors`.
- **A callback's doc says why it is called, in what context, and what the
  monitor is expected to do there** ([#927](https://github.com/kstenerud/KSCrash/issues/927)),
  for the C table and the Swift protocol alike. It does not say how the system
  gets there or list who calls it today: a doc that promises the mechanism is a
  promise the next change has to keep. Each one says whether the call can come
  from inside a crash handler. `willHandleEvent` says to prefer a sidecar and
  to use the hook only for a value that has to be read at the moment of the
  event.
- **`onUninstall` takes no "inside a crash handler" parameter.** Only Signal
  and MachException are ever called there, and their teardown is the same one
  line in both cases. A bool would not replace `KSCrashMonitorFlagAsyncSafe`,
  since the system has to know whom it may call before it calls, and it would
  put two contracts behind one callback, which is why `setEnabled(bool)` was
  rejected. An event context cannot be passed either: the bail-out path has
  none. If a monitor ever needs a different teardown inside a handler, the
  crash-time call gets its own callback.
- **The report section's key is not on the monitor table**
  ([#927](https://github.com/kstenerud/KSCrash/issues/927)). A monitor's
  section goes under `crash.error.monitor_data.<id>`. The writer keeps one
  exception, the corpse monitor's private section, which its own stitch
  consumes. The profile exception went away with the profiler ceasing to be a
  monitor. A key on the table would be a public field serving one private
  built-in, and a free-form key would let a plugin write anywhere under
  `crash.error`.

## Decided for later

- **Whether a plugin gets a metadata store of its own is an open discussion**
  ([#1076](https://github.com/kstenerud/KSCrash/issues/1076)): the plugin
  would only write keys and values, and KSCrash would stitch them into reports
  at delivery, scoped to the run or to a report. Today a plugin outside
  KSCrash cannot open a `SidecarMetadata` store (`creating(at:)` is `package`,
  `reading(at:)` internal), so it writes its own file and its own stitch.
- **Writing a report is its own capability of KSCrash, separate from
  monitors.** A monitor is a detector: chosen at install, fixed for the run,
  hooked into the process. Writing a report needs no monitor and no
  registration: any code (the app, an SDK built on KSCrash, the profiler,
  MetricKit) can write one at any time after install. KSCrash supplies what
  every report shares (its identity, its run, system and process state, the
  app's metadata, the session, stitching, storage and sending); the writer
  supplies only its own part, through the report model. The call is on
  `KSCrash`, Swift only and public. `KSCrashMonitorPlugins` is for monitor
  plugins and holds none of it; a module that writes reports depends on
  `KSCrash`. The profiler and MetricKit use the public call, with no side door:
  if it is not enough for them it is not enough for anyone. A report has a
  lifecycle and the surface grows into it: first write one now, then start a
  report, keep it staged while its data collects, and finish or cancel it
  ([#924](https://github.com/kstenerud/KSCrash/issues/924),
  [#1068](https://github.com/kstenerud/KSCrash/issues/1068)); the one-shot write
  is the simplest case of that surface, not a separate one. Writing a report
  never ends the process: the call has no terminate option, so it never
  collects something and then kills the app, and a report that ends the process
  stays with `reportException`. What the report describes is separate from
  that: it may describe a fatal event (a MetricKit crash diagnostic is the
  death of an earlier run), and the writer says so in the model. Not built:
  setting
  `monitor_data` through the model, which is read-only today and which a writer
  outside the repo will need; in-repo writers add typed fields to the model.
- **The call is `KSCrash.shared.report(...)`.** "Report" names the act, where
  "write" named the mechanism and stops fitting once a report can be started
  and finished later. It sits beside `reportException`, the same act for one
  kind of event, which is meant to become an overload of it. The caller passes
  the report's error type and the writer's id (`ReportWriterID`, a type of its
  own that lands in `report.monitor_id`), so neither can be left out, then
  completes the report in a closure that receives it as the model:
  `report(_ type:, id:, capturing:, complete:)`, returning the report's id.
- **The writer says what KSCrash captures for the report.** The call takes the
  kind of capture (`capturing:`, a `ReportCapture`), named for what gets run to
  build the report the writer receives: `.snapshot`, where the report pipeline captures this process now,
  for a report about this process (a profile), or `.identity`, where nothing is
  captured beyond the report's own identity, for a report about something else
  (a MetricKit diagnostic describes a process that already died, and keeps
  nothing else the pipeline writes). `.identity` does not run the pipeline, so a
  writer that would replace what the pipeline writes does not pay for it.
  An identity report only adds data to the store, so none of the app's
  crash-time callbacks run for it. Swift has the one call; C has one function
  per capture (`kscrash_reportSnapshot`, `kscrash_reportIdentity`), since the
  two share only their argument checks: one raises an event through the User
  monitor, as `kscrash_reportUserException` does, and the other adds to the
  store, as `kscrash_addUserReport` does. Rejected, after being built once: one
  C function with a bool choosing the path, which left arguments that mean
  nothing to one of the two.
- **A part the writer has no use for is never captured.** A snapshot takes the
  parts to leave out (`.snapshot(omitting: .binaryImages)`), which reach the
  event's context before the report is written (`omitBinaryImages`, the field
  the profiler set on its own event before it wrote through this call), so the
  pipeline does not write them. Rejected: writing the part and letting the
  writer's closure remove it, which builds, decodes and discards it on every
  report. The image list is the only part with an option, since it is the only
  one a writer asks to leave out. Threads are the opposite case, a snapshot
  records none, and asking for them is an addition to the snapshot, not an
  omission.
- **The writer completes a snapshot from inside the pipeline's pass.** The
  pipeline owns a report write from start to finish: the will-write callback,
  the report built, whoever adds to it, the write into the store, the did-write
  callback, finalization, with the write gate held throughout. The pipeline
  builds the report in memory and calls out before the write to disk; the
  writer's closure runs in that callout, and the pipeline then stores the
  result and runs every later step itself, as for any report. The closure lives
  by the rules of everything else that runs in a pass (the app's
  is-writing callback, a monitor's section writer): a crash in it is a crash in
  the handler, events that yield to a report in flight are dropped while it
  runs, and it cannot raise another event. Rejected, after being built once:
  handing the report out of the pipeline for the caller to complete and store,
  copied from how MetricKit did it by hand. Every step the pipeline runs after
  a write then had to be rebuilt outside it: finalize by id, then the did-write
  callback with the event's requirements carried out, and the write gate, which
  was missed, so the report was stitched with nothing marking it in flight.
  The call takes no lock of its own: an identity report never enters the
  pipeline, and a snapshot enters it as any event does.
- **An event's report goes to the event's destination, which is its file or
  its memory.** A `KSCrashReportDestination` is a struct of callbacks (open,
  write, flush, close) and a context, and the report writer hands its bytes to
  one without knowing what is behind it. Two exist, a file and heap memory, and
  a new place for a report to go is a new destination. The event context holds
  one destination, never empty: the pipeline hands every event out writing to
  its file, and a source that wants the report completed first points it at
  the event's memory. The handler writes the report to the destination. For a
  report in memory it then calls out to the completion, which writes the
  finished report to the event's file, and from there the report is any other
  report. A file with no path of its own gets its place in the store, which
  replaces the `reportPath` member. Rejected, after being built once: one
  member on the context per place a report can go, and fields on
  `KSBufferedWriter` that made it a file or a sink depending on which were
  set. `KSBufferedWriter` stays a file writer and is private to the file
  destination. Whether a write is async-signal-safe follows from its
  destination, so an event that needs async safety gets no report in memory.
- **The app owns what it configures; KSCrash keeps it from breaking the
  system, not from choosing.** The install is where the app decides how its
  reporting is set up, and the results of that choice are the app's:
  - Which monitors and stitchers are installed. A writer that leaves data in a
    sidecar needs its stitcher installed at the launch that delivers the
    report. An app that writes such reports and later installs without that
    stitcher gets them delivered without that data.
  - The report cap (`maxReportCount`). Every written report counts toward it,
    oldest deleted first whatever the kind, so an app that writes many reports
    sets a cap that fits.
  - When a report is sent. A send skips reports of the current run; an app that
    wants one sent in the run that wrote it names it
    (`sendReports(with:only:)`), with the id the write returned.
- **The profiler stops being a monitor.** It detects nothing and is never
  started or stopped; it only writes a report when the app asks for one. It
  writes through the report-writing call above, which runs the report pipeline
  underneath, hands the caller the report as the model to change, and stores
  the result. MetricKit writes through the same call. Rejected: registering the profiler at install as
  a plugin (it is not a monitor, and the app would have to list it), and a call
  that builds the report without the pipeline (the app's crash-time callbacks and
  the monitors' event-time updates would stop running for these reports).
- **A profile's report starts when the profile starts**
  ([#1068](https://github.com/kstenerud/KSCrash/issues/1068)), after
  [#1042](https://github.com/kstenerud/KSCrash/issues/1042) and report staging
  ([#924](https://github.com/kstenerud/KSCrash/issues/924)). Today the samples
  live in memory and the report is written at the end, so a long profile is
  heaviest when it is written and a crash loses every sample. The report is
  written at the start and staged while the profile runs, and the samples go to
  a per-report sidecar tied to it, holding addresses only. A built-in profiler
  monitor that only stitches, as UserInfo does, builds the profile at delivery.
  `endProfile` keeps the report, a new `cancelProfile` deletes it and its
  sidecar, and a crash mid-profile leaves it staged for the next launch to
  promote; `writeReport()` goes away. The report carries `binary_images` as
  every report does and the backend symbolicates, so the in-process symbol
  lookup goes. A profile is always a report of its own, never part of a crash
  report: a run has many reports.
- **A failed install leaves the thread-cache worker running**
  ([#1074](https://github.com/kstenerud/KSCrash/issues/1074)). The worker
  starts before the last step that can fail (plugin registration), and it is a
  detached thread nothing can stop. Known and left as is: the worker becomes a
  dispatch timer that can be cancelled, which removes it. Rejected in the
  meantime: starting the worker later, which leaves a thread that still cannot
  be stopped, and making the thread stoppable or joinable.
- **Recording an install failure on the run summary is on hold.** The failure
  reaches the app through the error the install throws (see "The install's
  error carries what the failing step knew").
