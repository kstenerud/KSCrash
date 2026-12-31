# Migration Guide: KSCrash 2.6 to 3.0

KSCrash 3.0 replaces the Objective-C front end with a Swift API. The C recording
core, the on-disk report contents, and the crash-time behavior are unchanged,
apart from how a hang still going when the app ends is reported and how that
run is classified (see "Hangs as a stream" in What's New); what changed is how
you install, configure, and talk to KSCrash at runtime.

Unlike 2.6, **3.0 is source-breaking**: the ObjC facade (`KSCrash.h`,
`KSCrashInstallConfiguration`, `KSCrashReportStore`) is gone, with no deprecated
aliases. Migration is mechanical; this guide maps every removed surface to its
replacement, and nothing else. For the capabilities 3.0 adds, see
[What's New in KSCrash 3.0](Whats-New-in-KSCrash-3.0).

## What moved

```mermaid
flowchart LR
  subgraph OLD["2.6, Objective-C"]
    direction TB
    O1["CrashInstallConfiguration"]
    O2["MonitorType masks"]
    O3["linked monitor products"]
    O4["setUserInfo(_:forKey:)"]
    O5["filters, sinks, Doctor"]
  end
  subgraph NEW["3.0, Swift"]
    direction TB
    N1["InstallConfiguration"]
    N2["Monitors option set"]
    N3["plugin instances"]
    N4["metadata[key]"]
    N5["pipeline stages"]
  end
  O1 --> N1
  O2 --> N2
  O3 --> N3
  O4 --> N4
  O5 --> N5
```

Every arrow is a rename or a reshape of the same capability, not a new idea to
learn. What the picture leaves out is the point of it: the C recording core,
the on-disk report format and the crash-time behaviour are untouched, which is
why reports written by 2.6 still read in 3.0.

## What to change in Package.swift

The first thing you hit is the dependency list, because five products are gone
and two are renamed.

| 2.6 product | 3.0 |
| ----------------------------------------------- | ----------------------------------------------- |
| `Recording`                                     | `Recording`, and add `KSCrash` for install and send |
| `Installations`                                 | gone, `KSCrash` installs and sends              |
| `Filters`, `Sinks`, `DemangleFilter`, `Reporting` | gone, replaced by pipeline stages you write   |
| `DiscSpaceMonitor`                              | `DiskMonitor` (`import KSCrashDiskMonitor`)     |
| `BootTimeMonitor`                               | `BootMonitor` (`import KSCrashBootMonitor`)     |
| `Monitors`, `Profiler`, `Report`, `RecordingCore` | unchanged                                     |
| new                                             | `MonitorPlugins`, for writing your own monitor  |
| new                                             | `CrashReportExtension`, for reporting corpses from an iOS 27 `CrashReportExtension` |

## Install

```swift
// 2.6
import KSCrashRecording
let config = CrashInstallConfiguration()
config.installPath = myPath
try KSCrash.shared.install(with: config)

// 3.0
import KSCrash
let config = InstallConfiguration(namespace: "MyApp")
try KSCrash.shared.install(config)
```

`InstallConfiguration` is a value type with one required argument, the
**namespace**: KSCrash derives its whole directory tree from it
(`<container>/KSCrash/<namespace>/<bundleID>/…`), so there is no `installPath`.
Pick where the tree lives with `config.container`: `.default`
(Application Support; Caches on tvOS), `.caches`, `.appGroup("group.id")`, or
`.url(customBase)`. `config.locations` returns the resolved directories
(`root`, `reports`, `runs`, …) without installing.

| 2.6                                   | 3.0                                        |
| ------------------------------------- | ------------------------------------------ |
| `installPath`                         | `namespace` + `container`                  |
| `enableQueueNameSearch`               | `searchesQueueNames`                       |
| `enableMemoryIntrospection` + `doNotIntrospectClasses` | `memoryIntrospection` (`.disabled` / `.enabled(excludingClasses:)`) |
| `addConsoleLogToReport`               | `includesConsoleLog`                       |
| `printPreviousLogOnStartup`           | `printsPreviousLog`                        |
| `enableSwapCxaThrow`                  | `swapsCxaThrow`                            |
| `enableSwiftAsyncStackTraces`         | `usesSwiftAsyncStackTraces`                |
| `enableHangReporting`                 | `reportsResolvedHangs`                     |
| `enableCPUExceptionReporting`         | `reportsCPUExceptions`                     |
| `enableCompactBinaryImages`           | `compactsBinaryImages`                     |
| `userInfoJSON` install seed           | removed; set `KSCrash.shared.metadata` after install |
| `maxReportCount` default 5            | default 50 (`maxRunSummaryCount` likewise) |
| `isWritingReportCallback` etc. on the config | `unsafeCrashTimeCallbacks` (see below)  |

Install throws `InstallError` (`.alreadyInstalled`, `.invalidConfiguration(…)`,
`.containerUnavailable(…)`, …) instead of `KSCrashInstallError` codes.

## Monitors

`MonitorType` masks and the composite sets (`.productionSafe`, `.required`,
`.optional`, …) are replaced by the `Monitors` option set with seven detectors:

```swift
config.monitors = .default            // everything but zombies
config.monitors = [.machExceptions, .signals, .nsExceptions, .hangs]
```

| 2.6 `MonitorType`      | 3.0 `Monitors`     |
| ---------------------- | ------------------ |
| `.machException`       | `.machExceptions`  |
| `.signal`              | `.signals`         |
| `.cppException`        | `.cppExceptions`   |
| `.nsException`         | `.nsExceptions`    |
| `.watchdog`            | `.hangs`           |
| `.termination`        | `.terminations`    |
| `.zombie`             | `.zombies`         |
| `.userReported`        | always on          |
| `.system`, `.applicationState` (infrastructure) | always on |
| composites (`.all`, `.productionSafe`, …) | `.default`, `.all`, or build your own set |

UserReported and the infrastructure monitors (System, Lifecycle, UserInfo,
Resource) can no longer be turned off; they capture nothing on their own.

The monitors of a run are the ones the install is given, built-in and plugin
alike. None can be added, removed, started or stopped after `install` returns.
A saved report is completed by the monitors of the launch that sends it, so a
monitor left out of a later launch does not add its part to the reports it
saved earlier.

## Plugins

Linking `DiscSpaceMonitor` or `BootTimeMonitor` no longer enables anything, and
the `Monitors.metricKit` singleton is gone. Optional monitors are plugin
*instances*:

```swift
config.plugins = [UIMonitor.plugin(), DiskMonitor.plugin(), BootMonitor.plugin(), MetricKitMonitor.plugin()]
// later:
let metricKit = KSCrash.shared.installedPlugin(MetricKitMonitor.self)
```

The products are renamed `DiskMonitor` and `BootMonitor` (`import
KSCrashDiskMonitor` / `KSCrashBootMonitor`); both are pure Swift now, and
`storage` / `freeStorage` / `boot_time` land in the report's `system` section
at delivery.

A custom monitor in Swift is a `CrashMonitor` conformance (module
`KSCrashMonitorPlugins`), registered with `MyMonitor.plugin()`; see
[Writing a monitor in Swift](Whats-New-in-KSCrash-3.0#writing-a-monitor-in-swift).
A C monitor table wraps in `CMonitorPlugin(api:)`, and the table itself
changed: see [C monitor tables](#c-monitor-tables).

KSCrash no longer links UIKit. The `UIMonitor` product (`import
KSCrashUIMonitor`) holds what needs it: register `UIMonitor.plugin()` to have
the battery level and state, and whether protected data is available at
install, on reports. Linking it also starts the app-state tracker when the
process loads, so the tracker sees the app's launch. Without it, a tracker
started at install can label a launch in progress as Background or
Deactivating until the next transition. We recommend it for apps. It is
unavailable to app extensions, which work correctly without it.

## Device ID

`system.device_app_hash` on reports, and `device_id` on run summaries, are now
a UUID KSCrash keeps in its own data directory, not a hash of the vendor
identifier. The ID changes once, on the first launch after upgrading: reports
and run summaries from before the upgrade carry the old one. A MetricKit report
about a run from before the upgrade, delivered after it, carries the new ID and
will not match that run's summary.
The ID is left out of device backups, so a device restored from a backup
starts a new one.

## Runtime surface

| 2.6                                          | 3.0                                            |
| -------------------------------------------- | ---------------------------------------------- |
| `setUserInfo(_:forKey:)` / per-key getters   | `KSCrash.shared.metadata["key"] = value` (a typed `MetadataStore`; same crash-safe store underneath, and it now holds arrays and dictionaries as well as scalars) |
| `crashedLastLaunch`                          | `previousTerminationReason.isAbnormal`         |
| `activeDurationSinceLaunch` / `backgroundDurationSinceLaunch` | `RunSummary.durations.activeMs` / `.backgroundMs` |
| `sessionsSinceLaunch` and the `…SinceLastCrash` counters | derived from run summaries, see below |
| `reportUserException(...)`                   | `reportException(_:reason:language:lineOfCode:stackTrace:logAllThreads:terminateProgram:)` |
| `report(_ exception:logAllThreads:)`         | `reportException(_ exception:logAllThreads:)`  |
| `KSCrash+Hang.h` `addHangObserver:`          | `KSCrash.shared.hangEvents` (an `AsyncStream<HangEvent>`) |
| `KSCrash+Backtrace.h`                        | `Backtrace.capture(thread:maxFrames:)`, `Backtrace.symbolicate(_:)` |
| filters, sinks, `KSCrashDoctor`              | pipeline stages (see Reports and sending)      |
| `userID` setter                              | `setUserID(_:)` (unchanged meaning: metadata key + session boundary) |
| `systemInfo` dictionary                      | removed; the data is on every report's `system` section |

`previousTerminationReason.isAbnormal` differs from `crashedLastLaunch` in one
case: a run that exited normally or by SIGTERM while a hang was in progress is
`.hang`, and so abnormal, where 2.6 called it a clean exit.

`runID`, `previousRunID`, and `sessionID` remain, now typed
(`RunSummary.ID`).

Code that has something to report now and then, and detects nothing, no longer
needs a monitor or `reportUserException`:
`KSCrash.shared.report(_:id:capturing:complete:)` builds a report, hands it to
a closure as the typed model, and stores the result. See
[Writing a report from your own code](Whats-New-in-KSCrash-3.0#writing-a-report-from-your-own-code).

## Profiler

The profiler is no longer a monitor. It writes its report through
`KSCrash.shared.report`, so KSCrash has to be installed when `writeReport()` is
called. `TimeProfile.writeReport()` returned `URL?`; it now throws a
`ProfileReportError` when no report was written and returns the stored report's
`Report.ID`:

```swift
if let profile = profiler.endProfile(id: profileID) {
    let reportID = try profile.writeReport()
}
```

## Crash-time callbacks

The three callbacks move off the configuration's top level into
`UnsafeCrashTimeCallbacks`, named for what they are; the C function types are
unchanged, and everything in them must stay async-signal-safe:

```swift
var callbacks = UnsafeCrashTimeCallbacks()
callbacks.isWritingReport = { plan, writer in ... }   // C convention, no captures
config.unsafeCrashTimeCallbacks = callbacks
```

`didWriteReport` now receives the report id as a string (`const char *`)
instead of an `int64_t`.

## Reports and sending

Report identity changed: `ReportID` (an `Int64`) is gone. Reports are keyed by
`Report.ID`, a validated UUID that is also written into the report as
`report.id`, and filenames are `<timestamp>-<UUID>.json`. `CrashReportStore` is
gone with it; reading and deleting go through the async Swift send. A report
also carries `report.session_id`, the session open when it was finalized.

The Objective-C send is retired along with everything that plugged into it. The
`Filters`, `Sinks`, `DemangleFilter`, `Installations` and `ReportingCore`
products no longer exist, and neither does `KSCrashDoctor`. If you built a
delivery path out of filters and sinks, it becomes a pipeline of stages:

```swift
var send = SendConfiguration()
send.reportPipeline = [.init(MyUploadStage())]
send.runSummaryPipeline = [.init(MySummaryStage())]
let result = try await KSCrash.shared.sendReports(with: send)
```

A stage receives one payload at a time and returns what happens to it, so
keeping a report on disk for a later attempt is a return value rather than a
sink that quietly swallows it. `sendReports(with:only:)` sends a named subset.

## The report model

`CrashReport` is now `Report`, and it is no longer generic over a user-data
type. The section 2.6 called `user` is `metadata` on the model, typed as
`Metadata` rather than a raw dictionary. Values a monitor wrote that the model
does not know are preserved rather than dropped: they read back through
`monitorData(_:for:)` under `crash.error.monitor_data.<id>` and the report's own
`monitor_data` namespace.

Nulls and containers behave differently from 2.6, and that is described in
[What's New](Whats-New-in-KSCrash-3.0#metadata-holds-containers-and-reports-hold-no-nulls).

## Where the launch counters went

3.0 records one telemetry summary per process run (see
[What's New](Whats-New-in-KSCrash-3.0#run-summaries)); the counters that used to
hang off `KSCrash.shared` are read off those instead.

A summary covers exactly one run, so the per-launch durations map straight
across: `durations.activeMs` and `durations.backgroundMs` are what
`activeDurationSinceLaunch` and `backgroundDurationSinceLaunch` returned.

The four `…SinceLastCrash` values are derived rather than stored. Every summary
carries `outcome.terminationReason` and `sessions.records`, so walk the
summaries back to the most recent run whose `terminationReason.isAbnormal` is
true and aggregate. A `.hang` reason covers a hang still in progress however
the run ended, a normal exit or SIGTERM included:

| 2.6 | derive from summaries |
| ---------------------------------- | ------------------------------------------- |
| `launchesSinceLastCrash`           | how many summaries you walked               |
| `sessionsSinceLastCrash`           | total `sessions.records` across them        |
| `activeDurationSinceLastCrash`     | sum of `durations.activeMs`                 |
| `backgroundDurationSinceLastCrash` | sum of `durations.backgroundMs`             |

This is deliberate rather than an omission. Keeping them live would mean the
SDK holding counters across runs that the summary stream already describes,
and the backend is where that aggregation belongs.

## Deployment floor

3.0 requires iOS 15, tvOS 15, watchOS 9, macOS 12, visionOS 1 (from iOS 13 /
tvOS 13 / watchOS 6 / macOS 10.15).

Building it takes Xcode 26 or later (Swift tools 6.2).

## If you were on the C API

`kscrash_install(installPath, KSCrashCConfiguration)` still exists and is the
supported path for embedders that cannot take Swift (the namespaced-library
setup uses it). The C user-info setters are gone; metadata is Swift-only.

### C monitor tables

A monitor written as a `KSCrashMonitorAPI` table describes itself with data
now, and is told to start and stop where it used to be switched on and off.
The system copies the table once, when the monitor is added, so a change made
to it afterwards has no effect.

| 2.6 `KSCrashMonitorAPI`                    | 3.0                                             |
| ------------------------------------------ | ----------------------------------------------- |
| `kscma_initAPI(&api)`, then set the slots  | removed. Write the table yourself; a slot left `NULL` is a callback the monitor does not have |
| `monitorId(context)` callback              | `monitorId` field. The one required member      |
| `monitorFlags(context)` callback           | `flags` field                                   |
| `setEnabled(true, context)`                | `onInstall(context)`, which returns whether the monitor started |
| `setEnabled(false, context)`               | `onUninstall(context)`                          |
| `isEnabled(context)`                       | removed. The system holds whether a monitor is running, and no monitor is asked |
| `addContextualInfoToEvent`                 | `willHandleEvent`                               |
| `notifyPostMonitorsEnabled`                | `notifyAllMonitorsInstalled`                    |
| `notifyPostSystemEnable`                   | `notifyRunContextReady`                         |
| `init`, `writeInReportSection`             | unchanged                                       |
| `createStitchedReport`                     | `createEditedReport`, same signature. Changed meanings below |
| (none)                                     | `stitchData`: hand back your own data as one JSON object, placed under the report's `monitor_data.<monitorId>`. For a monitor that edits nothing else |
| `kscm_addMonitor`, `kscm_removeMonitor`, `kscm_enableMonitors`, `kscm_disableAllMonitors` | not for callers any more. A monitor is given to the install (`plugins`) and stays for the run |

What a monitor can rely on changed with the names:

- A monitor is running from the moment its `onInstall` returns true until its
  `onUninstall` is called. It never has to ask.
- `onInstall` returning false means the monitor could not start and has undone
  what it began. It is then not running: `willHandleEvent`, the two
  notifications and `onUninstall` are not called for it. The install goes on
  without it.
- `willHandleEvent` and the notifications reach only a running monitor.
- `willHandleEvent` can be called from inside a crash handler, for any
  monitor's event, so it must be async-signal-safe. The header says the same
  for each callback: why it is called, whether the call can come from inside a
  crash handler, and what the monitor is expected to do there.

What a stitcher can rely on changed too:

- After the run and report sidecars, every monitor that stitches is called
  once more, with `KSCrashSidecarScopeFinal` and a `NULL` sidecar path, to
  complete a report from the report itself. Check the scope before using the
  path, and return the report retained for a scope you do not handle.
- Every pass runs in one fixed order: KSCrash's own stitchers, then every
  monitor's `stitchData` in monitor id order, then every monitor's
  `createEditedReport` in monitor id order. There is no priority to set. A
  monitor that needs another monitor's data does that work in the final pass,
  when every sidecar's data is in the report.
- `NULL` from `createEditedReport` (or `false` from `stitchData`) asks for
  another try: the report is not handed out on that send, and the last of
  `maxStitchAttempts` sends (3 by default, set on `InstallConfiguration` or
  `KSCrashCConfiguration`) hands it out without your data. In 2.6 a read kept
  the report as it was and handed it out. For a sidecar that is missing, or
  unreadable for good, return the report unchanged (or `true` with no data)
  instead. In the final pass `NULL` and `false` are nothing to add.
- An edit that changes the report's `report.id`, `report.run_id` or
  `report.monitor_id` is refused, and the report goes on as it came in.

## Removed API index

The sections above map capabilities. This is the symbol-by-symbol version, for
working through a compiler's error list.

`KSCrash` instance API:

| 2.6 | 3.0 |
| --------------------------------- | ------------------------------------------- |
| `installWithConfiguration:`       | `install(_ configuration: InstallConfiguration)` |
| `reportUserException:`            | `reportException(_:reason:language:lineOfCode:stackTrace:logAllThreads:terminateProgram:)` |
| `reportNSException:`              | `reportException(_:logAllThreads:)`         |
| `uncaughtExceptionHandler`        | removed, KSCrash installs its own           |
| `crashedLastLaunch`               | `previousTerminationReason.isAbnormal`      |
| `systemInfo`                      | removed, on every report's `system` section |
| `reportStore`                     | `Store`, reached through the send           |
| `sessionsSinceLaunch`, `launchesSinceLastCrash`, `sessionsSinceLastCrash`, `activeDuration…`, `backgroundDuration…` | run summaries, see Run summaries |

User info, all replaced by `KSCrash.shared.metadata["key"]`:

`setUserInfoString:`, `setUserInfoBool:`, `setUserInfoDate:`,
`setUserInfoDouble:`, `setUserInfoInteger:`,
`setUserInfoUnsignedInteger:`, `removeUserInfoValueForKey:`.

Backtrace:

| 2.6 | 3.0 |
| ---------------------------------- | ------------------------------------ |
| `captureBacktraceFromThread:`      | `Backtrace.capture(thread:maxFrames:)` |
| `captureBacktraceFromMachThread:`  | `Backtrace.capture(machThread:maxFrames:)` |
| `symbolicateAddress:`              | `Backtrace.symbolicate(_:)`          |
| `quickSymbolicateAddress:`         | `Backtrace.quickSymbolicate(_:)`     |

Hang observation: `addHangObserver:` becomes `KSCrash.shared.hangEvents`, an
`AsyncStream<HangEvent>`. Its events have one more case than the observer's,
`failed`, for a hang that was detected but could not be recorded: it comes in
place of `started`, and nothing more follows for that hang.

Report store, all replaced by the Swift `Store` and the async send:

`storeWithConfiguration:`, `defaultStoreWithError:`, `defaultInstallSubfolder`,
`reportCount`, `reportIDs`, `nextReportID`, `reportForID:`, `reportDataForID:`,
`deleteReportWithID:`, `deleteAllReports`, `sendAllReportsWithCompletion:`,
`sendReportWithID:`, `sink`, `reportCleanupPolicy`,
`cleanupOrphanedRunSidecars`.

Plugins: `KSCrashBasicMonitorPlugin`, `pluginWithAPI:` and `initWithAPI:` become
the `MonitorPlugin` protocol in `KSCrashMonitorPlugins`, with `CMonitorPlugin(api:)`
wrapping a C monitor table.

C monitor table, mapped in [C monitor tables](#c-monitor-tables): `kscma_initAPI`,
the `monitorId`, `monitorFlags`, `setEnabled`, `isEnabled`,
`addContextualInfoToEvent`, `notifyPostMonitorsEnabled` and
`notifyPostSystemEnable` slots, and `kscm_addMonitor`, `kscm_removeMonitor`,
`kscm_enableMonitors` and `kscm_disableAllMonitors`.

Profiler: `TimeProfile.writeReport() -> URL?` becomes
`writeReport() throws -> Report.ID`.

Whole products, covered above rather than symbol by symbol: `Installations`
(the `KSCrashInstallation` classes), `Filters` (every `KSCrashReportFilter*`,
including `KSCrashDoctor`), `Sinks` (every `KSCrashReportSink*`),
`DemangleFilter`, and `Reporting` (`KSHTTPRequestSender`, `KSReachabilityKSCrash`
and the other delivery helpers). Their replacement is a `PipelineStage` you
write, or your own networking.
