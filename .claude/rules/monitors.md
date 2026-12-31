---
paths:
  - "Sources/KSCrashRecording/Monitors/**"
  - "Sources/KSCrashRecordingCore/**/KSCrashMonitor*.{c,h}"
  - "Sources/KSCrashRecordingCore/**/KS*Sidecar*"
  - "Sources/KSCrashBootMonitor/**"
  - "Sources/KSCrashDiskMonitor/**"
  - "Sources/KSCrashMonitorPlugins/**"
  - "Sources/KSCrashMonitors/**"
  - "Sources/KSCrashRecording/include/KSCrashMonitorType.h"
---

## Monitors

Built-in monitors are selected with the Swift `Monitors` option set on `InstallConfiguration`
(`.default` is every detector but zombies; UserReported and the infrastructure monitors are always
on) and registered via `KSCrashMonitorType` flags in `KSCrashC.c`. Everything else is a plugin,
registered by instance in `InstallConfiguration.plugins`: a `MonitorPlugin` (module
`KSCrashMonitorPlugins`) wraps a `KSCrashMonitorAPI` table, `CMonitorPlugin(api:)` wraps a C
monitor, and a Swift monitor is a `CrashMonitor` conformance. Ready-made
plugins: `UIMonitor.plugin()`, `DiskMonitor.plugin()`, `BootMonitor.plugin()`,
`MetricKitMonitor.plugin(.init())`. Nothing self-registers at link time, with one exception: the UI
module's `+load` starts the shared app-state tracker, so linking the module is what gives the
tracker the app's launch (see `.github/instructions/app-state-tracker.instructions.md`). That covers
only the tracker; the UI monitor itself records nothing until it is registered as a plugin.
`KSCrash.shared.installedPlugin(Type.self)` finds a registered one.
See `.claude/rules/swift-monitors.md` for the Swift monitor layer.

### Monitor Reference

**Built-in monitors** (registered via `KSCrashMonitorType` flags):

| Monitor | ID | Detects | Flags | Sidecar | runContextReady |
|---|---|---|---|---|---|
| MachException | `"MachException"` | Mach-level exceptions (EXC_BAD_ACCESS, etc.) | AsyncSafe, DebuggerUnsafe | — | No |
| Signal | `"Signal"` | POSIX signals (SIGSEGV, SIGABRT, SIGTERM, etc.) | AsyncSafe | — | No |
| CPPException | `"CPPException"` | Uncaught C++ exceptions via `__cxa_throw` | — | — | No |
| NSException | `"NSException"` | Uncaught ObjC exceptions; also user-reported (non-fatal) | — | — | No |
| User | `"UserReported"` | User-triggered reports (API call) | — | — | No |
| System | `"System"` | Device/OS/app info (model, OS version, memory, disk) | — | Run (`KSCrash_SystemData`) | No |
| Termination | `"Termination"` | OS-level terminations that cannot be caught at runtime (OOM, thermal kill, CPU watchdog, reboot, upgrades) | — | — | Yes |
| Lifecycle | `"Lifecycle"` | App state transitions, cleanExit flag | — | Run (`KSCrash_LifecycleData`) | Yes |
| Zombie | `"Zombie"` | Messages sent to deallocated ObjC objects | — | — | No |
| Watchdog | `"Watchdog"` | Main thread hangs (250ms threshold); also fatal when the OS kills the app during a hang | — | Run (`KSCrash_HangData`) | No |
| UserInfo | `"UserInfo"` | User-supplied key-value info (survives crashes) | — | Run (`KSKeyValueStore`) | No |
| Resource | `"Resource"` | Memory level/pressure/headroom, CPU, thermal, battery (fed by the UI monitor) snapshots; optionally emits non-fatal EXC_RESOURCE reports on CPU warning/critical transitions (`enableCPUExceptionReporting`) | — | Run (`KSCrash_ResourceData`) | No |

**Plugin monitors** (registered via `InstallConfiguration.plugins`):

| Monitor | ID | Module | Detects | runContextReady |
|---|---|---|---|---|
| DiskMonitor | `"DiscSpace"` | KSCrashDiskMonitor | Storage and free space, fed into the System run sidecar at install and every 60s; free space refreshed at event time by a C hook; SystemStitch delivers | No |
| UIMonitor | `"UI"` | KSCrashUIMonitor | Battery level and state, followed while running, and protected-data availability at install (an app only), both fed into the Resource run sidecar through `KSCrashResource.h`; reads UIKit on the main thread, so an install off the main thread records them on the main queue's next turn. ResourceStitch delivers | No |
| BootMonitor | `"BootTime"` | KSCrashBootMonitor | Boot time, recorded once into the System run sidecar (all-monitors-installed); SystemStitch delivers | No |
| MetricKit | `"MetricKit"` | Monitors | Apple MetricKit diagnostics (async, hours/days post-crash). Built on the Swift monitor layer (`.claude/rules/swift-monitors.md`). | No |
| Corpse | `"corpse"` | CrashReportExtension | Other processes' corpses, from an iOS 27 CrashReportExtension. In the extension, `KSCrash.shared.installForCorpseReporting(with:)` (module `KSCrashCrashReportExtension`) registers it and `KSCrash.shared.captureCrashReport(from:)` drives it. In the app that pulls the extension's reports (`SendConfiguration.reportSources`), register it via `config.plugins = [CrashReportExtensionMonitor.plugin()]`: it detects nothing there and edits the report in the final pass, after every built-in stitcher, replacing run-cached values with the report's embedded at-death snapshot data and then moving that snapshot out of its private scratch section `crash.error.corpse` to the report root as `corpse` (the snapshot describes the whole dead process, and the section is not part of the public `monitor_data` namespace). Its reports are written with `error.type = "mach"` (context `errorTypeOverride`); the same final stitch retypes one that died of an uncaught language exception to what an in-process report of that crash carries, read from the `__crash_info` messages CoreFoundation and libc++abi leave on its images (`CorpseLanguageException.swift`): `nsexception` with its name, reason and `crash.last_exception_backtrace`, or `cpp_exception` with its type and `what()`. Only a corpse that died of SIGABRT is read (CoreFoundation writes its message before the app's own handler runs, so a handler that keeps the process alive leaves it behind), and wording it does not recognize leaves the report `mach`. Built on the Swift monitor layer (`.claude/rules/swift-monitors.md`). | No (never fires in extension mode) |

**Not monitors**: the profiler (`KSCrashProfiler`) detects nothing and registers nothing. A profile is written with `KSCrash.shared.report(.profile, id: "profile", capturing: .snapshot(omitting: .binaryImages))`, which raises its event through the User monitor; the report carries `monitor_id` `"profile"` and `crash.error.type` `"profile"` (wire format; never rename). Any code can write a report the same way, see `.github/instructions/report-call.instructions.md`.

**Corpse-reporting install** (`kscrash_installForCorpseReporting`): a reporter-only process that writes reports about other processes and detects no crashes of its own. It initializes the report store and pipeline, registers the given plugins, installs them, and fires `notifyAllMonitorsInstalled`; it runs no crash-detection monitors, no RunContext (so `notifyRunContextReady` never fires), no run id of its own (a capture loads the crashed run's), no run summaries, no console log, and no pruning. On the app side, `SendConfiguration.reportSources` lists the same `CorpseReportingConfiguration` (a `ReportSource`); `sendReports(with:)` then first takes the extension's reports into the app store one at a time (`Store.takeIn(from:)`, each report under its own name, never replacing an existing one, and skipping an id the store already holds), where they stitch against their run's sidecars and send like any other report. The extension's store writes each report into a staging directory below its Reports and renames it up on completion, so the app's ingest never sees a report still being written.

### Event Classification

Three fields classify each event. See `run-context.md` for how these feed into termination reason detection.

| Field | Layer | Purpose |
|---|---|---|
| `isFatal` | Report | Whether the event killed or will kill the process |
| `isCleanExit` | Report | Only meaningful when `isFatal=true`; distinguishes clean exit (SIGTERM) from dirty crash |
| `cleanExit` | Lifecycle sidecar | Per-run flag — determines `crashedLastLaunch` on next launch |

Rules: when `isFatal=true`, `isCleanExit` must be explicitly set. When `isFatal=false`, `isCleanExit` is meaningless. Only the Lifecycle observer and clean-exit signal handler set `cleanExit=true`; dirty crashes explicitly set it to `false`.

**Remote-subject exception**: an event with `requirements.isRemoteSubject` (a corpse report written by a crash extension) describes another task's death. Its `isFatal` classifies the event for the report only; no process-local effect fires: no threads of the reporting process are suspended, no fatal handler state latches, monitors stay installed, and Lifecycle leaves `cleanShutdown`/`fatalReported` untouched. Consumers that react to "this process is dying" must use `kscexc_isLocallyFatal()`, never bare `isFatal`.

**Event matrix:**

| Event | Monitor | isFatal | isCleanExit | cleanExit |
|---|---|---|---|---|
| Signal (SIGABRT, SIGSEGV, etc.) | Signal | true | false | false |
| SIGTERM | Signal | true | true | true |
| Mach exception | MachException | true | false | false |
| C++ exception | CPPException | true | false | false |
| NSException (real crash) | NSException | true | false | false |
| NSException (user-reported) | NSException | false | — | unchanged |
| Deadlock | Deadlock | true | false | false |
| Watchdog (standalone hang) | Watchdog | false | — | unchanged |
| Watchdog (unrecovered, OS kills app) | WatchdogStitch | true | false | false (never set) |
| Watchdog (unrecovered, a crash or clean exit ended the run) | WatchdogStitch | false | n/a | unchanged |
| Watchdog (recovered, stitched) | WatchdogStitch | false | — | unchanged |
| User report (terminate) | User | true | false | false |
| User report (non-fatal) | User | false | — | unchanged |
| Memory (breadcrumb, current run) | Memory | false | — | unchanged |
| Memory (OOM confirmed, stitched) | Memory | true | false | false (never set) |
| MetricKit (crash) | MetricKit | true | false | unchanged |
| MetricKit (hang) | MetricKit | false | — | unchanged |
| MetricKit (disk write exception) | MetricKit | false | — | unchanged |
| MetricKit (CPU exception) | MetricKit | false | — | unchanged |
| MetricKit (memory exception, iOS 27+) | MetricKit | true | false | unchanged |
| Profile (`KSCrash.shared.report`, writer id `"profile"`) | User | false | — | unchanged |
| CPU exception (warning/critical) | Resource | false | — | unchanged |
| Corpse capture (remote subject) | Corpse | true (for the subject) | false | unchanged (remote-subject exception) |
| Recrash (crash-in-handler) | Monitor.c | true | false | false |
| Normal exit (UIKit terminating, `exit()`) | Lifecycle observer | — | — | true, unless a fatal handler already ran (a fatal user report ends through `exit()`) |

### Sidecar Usage

Monitors that write sidecar data each have a corresponding `*Stitch.m` file that merges the data into reports at delivery time:

| Monitor | Sidecar scope | Data format | Stitch file |
|---|---|---|---|
| Lifecycle | Run | `KSCrash_LifecycleData` (mmap'd struct) | `KSCrashMonitor_LifecycleStitch.m` |
| Resource | Run | `KSCrash_ResourceData` (mmap'd struct) | `KSCrashMonitor_ResourceStitch.m` |
| System | Run | `KSCrash_SystemData` (mmap'd struct) | `KSCrashMonitor_SystemStitch.m` |
| UserInfo | Run | `KSKeyValueStore` (key-value file) | `KSCrashMonitor_UserInfoStitch.m` |
| Watchdog | Run | `KSCrash_HangData` (mmap'd struct, 48 bytes) | `KSCrashMonitor_WatchdogStitch.m` |

The four mmap'd structs share one format and one reader, in `KSCrashRecordingCore`: `KSSidecarFormat.h` holds the packed `KSSidecarHeader` (magic, version) every struct begins with, `kssidecar_read`, and the layout asserts, and each struct has its own `KS<Name>Sidecar.{h,c}` with its magic, a size per version, and a typed `kssidecar_read<Name>`. A file's size decides which version it holds, and the declared version has to match. A missing, short, or mismatched file, or one that is not a regular file, is `Unrecoverable`; a file that exists but cannot be opened, or a read that fails, is `Failure`, which the store retries for at most `maxStitchAttempts` reads. `KSSidecarFormat.h` lists the steps for adding a sidecar or a version.

### Monitor Lifecycle Callbacks

A monitor has no "enabled" state. The system installs it and later uninstalls it, and in between it is running; the system alone holds that, and a monitor never asks. Monitors implement up to three install-time callbacks, all optional:

- **`onInstall()`** — called during `kscm_installMonitors()`. Set handlers, create sidecars, begin monitoring. Returns whether the monitor started: false means it left itself stopped, it does not count as running, and `onUninstall()` is not called for it. A monitor with no `onInstall` has nothing to start and counts as running. `onUninstall()` stops the work; in an app it runs only for Signal and MachException inside a crash handler, and for a failed install taking back what it started.
- **`notifyAllMonitorsInstalled()`** — called during `kscm_notifyAllMonitorsInstalled()`, after all monitors are installed but before RunContext init. Populate current-run sidecar data that RunContext needs for its analysis (e.g., BootTime writes `kern.boottime`, DiscSpace writes storage sizes). Optional (NULL-safe).
- **`notifyRunContextReady()`** — called during `kscm_notifyRunContextReady()`, after RunContext is initialized. Read previous-run analysis and act on it (e.g., Termination injects a retroactive report). Both notifications reach only monitors that are running.

### Watchdog Monitor

The watchdog monitor uses a fixed 250ms threshold to detect hangs on the main thread. This threshold is intentionally not configurable: it aligns with Apple's definition of a "hang" (250ms+) and should not be changed. See `KSCrashMonitor_Watchdog.h` for the rationale. The settled decisions on how a hang is recorded, announced, finished and stitched are in `.github/instructions/watchdog.instructions.md`. The legacy Deadlock monitor (`KSCrashMonitorTypeMainThreadDeadlock`) is deprecated; use Watchdog instead.

### MetricKit Monitor

The MetricKit monitor turns each received diagnostic into a report, and takes its data from exactly one MetricKit API per process. On iOS, macOS, Mac Catalyst and visionOS 27, in a build with the 27 SDKs, it consumes the `MetricManager` streams (`diagnosticReports`, plus `metricReports` everywhere but visionOS) and never registers the legacy subscriber; everywhere else it uses only the legacy `MXMetricManagerSubscriber`. Never both: an opt-in `MetricManager(enabledStateReportingDomains:)` gets no diagnostics while the legacy subscriber is registered, and the two would deliver every crash and hang twice. The legacy code compiles under `KSCRASH_HAS_METRICKIT_LEGACY` and the stream code under `KSCRASH_HAS_METRICKIT_27_PLUS`, both defined in `Package.swift`: the first on iOS, Mac Catalyst, macOS and visionOS, the second on the same platforms when building with Xcode 27. SwiftPM's `.iOS` condition does not cover Mac Catalyst, so it is listed on its own. Crash, hang, CPU exception and disk write exception diagnostics go through one handler each whichever API delivered them (`processCrash`, `processHang`, `processCPUException`, `processDiskWrite`), fed by a small adapter per API; memory exceptions exist only on the iOS 27 stream. Each diagnostic becomes a report through `KSCrash.shared.report(_:id:capturing:complete:)` with `.identity`, which raises no event and runs no report callbacks. Each added report posts `diagnosticReportAddedNotification` with that report's id in `userInfo`; per-diagnostic handling lives in one `MetricKitMonitor+<Kind>Diagnostic.swift` file per kind, and the 27 streams in `MetricKitMonitor+DiagnosticStream.swift`. With `dumpsPayloadsToDocuments` on, every result is dumped under `MetricKit/27+/` or `MetricKit/Legacy/`, by API.

A crash diagnostic becomes a normal (fatal) crash report. A `MemoryExceptionDiagnostic` is modelled like the heuristic OOMs: a fatal `.termination` with `terminationReason == .memoryLimit`, tagged `error.subtype == .memoryException` to tell it apart from other terminations, carrying the call stack the diagnostic provides. Crash and memory reports are the dead run's last moment, so they are left unfinalized and the store stitches that run's aligned sidecars in on read. A hang diagnostic becomes a **profile report**: its `callStackTree` is a sample-merged trie across all threads, not a single backtrace, so it is converted to weighted per-thread samples (`buildProfileData`) and stored in `ProfileInfo`. The report's `error.type` is `.profile` and it carries the generic `error.subtype == .hang` to identify the hang; this is the same discriminator the watchdog-driven `HangProfiler` should use, rather than matching on a profile name. Because a hang has no per-sample timing, each sample carries a `count` (multiplicity) and the profile's monotonic timing fields are nil; only `duration` (the hang duration) is set. Hang reports are non-fatal, describe a moment within a run that kept going, and stay finalized, so they do not touch current-run `cleanExit` and no sidecar stitching applies. A disk write exception also becomes a profile report: its tree is a sampled trie of where the writes happened (MetricKit merges every thread into one), tagged `error.subtype == .diskWrites`, with no `duration`, since MetricKit gives no length for the writes it counted (`ProfileInfo.duration` is optional for that reason). The bytes written go in `error.monitor_data.MetricKit` (`kind: "disk_write_exception"`, `total_bytes_written`), not in per-sample weights, since MetricKit gives only the total. A CPU exception becomes a profile report the same way, tagged `error.subtype == .cpuUsage`: its tree is a sampled trie of where the CPU time went, its `duration` is how long MetricKit sampled the app (`totalSampledTime`), and `error.monitor_data.MetricKit` holds `kind: "cpu_exception"`, `total_cpu_time_ns` and `total_sampled_time_ns`. Neither tree has a threadcrumb, so neither report has a `run_id`; both carry `system.device_app_hash`, `system.process_id` and MetricKit's time range, `monitor_data.MetricKit.time_range` (`begin_ms`, `end_ms`, the unit of a run summary's `started_at_ms`), and matching those against run summaries is left to the server. The range is MetricKit's period for the diagnostics it delivered together, not the event's own time: a disk write range began 1.3 s before its run's recorded start, and a CPU exception's ended 37 s after its run's end, so a run is matched by the range overlapping its window, not by a timestamp inside it. `report.timestamp` is the range's end on every MetricKit report. Both are non-fatal and finalized, like a hang. MetricKit sets `report.monitor_id` to `"MetricKit"` on every report it writes, which is what tells its hang, CPU and disk write profiles apart from internal ones with the same subtype. App launch diagnostics are not yet ingested (dump-only).

A MetricKit report describes another run than the one writing it, so its `system` section comes from MetricKit's own description of that process (`environment`, `MXMetaData`), and a report that knows its run gets the rest by stitching that run's sidecars. The one thing taken from the run writing the report is `device_app_hash` (`kscrash_getDeviceID()`), because it identifies the app on the device and is the same in every run. That is the rule for anything else: a value may come from the current run only if it cannot differ between runs of the app. Anything that can (app version, OS, memory, time zone) comes from the diagnostic or from its run's sidecar. The ID is left off a diagnostic that names another bundle, since MetricKit can deliver an app extension's diagnostic to its app.

### What the System Knows About a Monitor

A monitor's kind comes from how it was registered, never from what it declares:
`kscm_addBuiltInMonitor` registers a built-in, and only the built-in table (`setMonitors` in
`KSCrashC.c`) uses it; everything else, `kscm_addPluginMonitor` included, is a plugin. The registry asks
a monitor for its id and flags once, when it is added, and answers from that record from then on.
It holds whether each monitor is running itself, built-in or plugin (the install pass sets it),
counting a monitor running only once its `onInstall` has returned true and no longer before its
`onUninstall` runs. Signal, MachException, CPPException and NSException never take their OS handler
out to stop: it stays in place and passes on what reaches it.

Inside a crash handler no plugin code runs except its `willHandleEvent`, which must
therefore be async-signal-safe C (for a Swift monitor, `unsafeCallbacks.willHandleEvent`).

### KSCrashMonitorFlagAsyncSafe

Each monitor declares flags in its table's `flags` field (its id is the `monitorId` field; both are data the system copies when the monitor is added, and only the id is required). If a monitor's `onUninstall()` is async-signal-safe (no ObjC, no locks, no heap allocation), it should declare `KSCrashMonitorFlagAsyncSafe`. Currently only Signal and MachException do this. The crash handling path uses `kscmr_uninstallAsyncSafeMonitors()` to uninstall only these monitors (so a handler of ours still in place passes the crash on to other crash reporters and does not report it twice); it only ever considers built-ins, and tells each one whatever state it is in. Monitors that do not declare this flag (e.g., Lifecycle, Deadlock, Watchdog, Termination) are skipped at crash time because their `onUninstall()` uses ObjC messaging or other non-signal-safe operations, and they don't need cleanup since the process is terminating. If you write a new monitor whose `onUninstall()` uses ObjC or locks, do **not** set `KSCrashMonitorFlagAsyncSafe`.
