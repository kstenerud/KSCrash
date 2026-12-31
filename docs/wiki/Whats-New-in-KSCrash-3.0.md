# What's New in KSCrash 3.0

3.0's headline is the Swift API, and the
[migration guide](Migration-Guide-for-KSCrash-2.6-to-3.0) maps every 2.6 symbol
to its replacement. This page is the other half: what 3.0 can do that 2.6 could
not, whether or not you are migrating.

## Telemetry and diagnostics are different things

The Swift API is the visible change. This one shapes everything else: 3.0 stops
treating the crash report as the unit of both measurement and investigation,
and splits those into two payloads with different rules.

**Telemetry is the run summary.** One per process run, crash or no crash. It
says how the run ended, how long it spent foreground and background, on which
app, OS and device, and what sessions it contained. This is what metrics are
built from: crash-free rate, session counts, how a release is behaving in the
field. Summaries are **never sampled**, because a rate computed from a sampled
denominator is not that rate.

**Diagnostics are reports**, and in 3.0 a single run can produce many of them,
from several sources at once:

- KSCrash's own handlers, for signals and Mach exceptions
- MetricKit, whose diagnostics arrive hours or days later
- an iOS 27 `CrashReportExtension` capture, written out of process
- profiles and hangs

They overlap deliberately. Two sources can describe the same crash, which is a
feature when you are trying to understand one, and a trap if you are counting.
**Do not count reports.** The number of reports a run produced is a function of
which sources you enabled and which of them happened to fire, not of how the
app behaved. Counting them measures your configuration.

What this buys you is freedom to choose. Turn MetricKit off and you can still
root-cause a run from the other sources. Use only the iOS 27 extension and skip
in-process handlers entirely. Run all of them and sample, because a diagnostic
does not need full coverage to do its job: you need enough instances of a crash
to understand it, not every instance. The run summaries keep telling you how
often it happens while the reports tell you why.

## Run summaries

2.6 told you about crashes. 3.0 also tells you about the runs that did not
crash.

Every process run produces one **run summary**, a small telemetry record
persisted on the next launch and delivered by its own send and its own
pipeline:

```swift
let summaries = try await KSCrash.shared.sendRunSummaries(with: send)
```

A summary says how the run ended (`outcome.terminationReason`), how long it
spent foreground and background (`durations.activeMs`, `.backgroundMs`), which
app, OS and device it was, and the sessions it contained. One arrives for a
clean exit as well as a crash, which is what makes it the denominator: a
backend can compute a crash-free rate rather than counting only the failures.

### Matching a report to its run

Most reports carry `report.run_id`, the run they describe. Some MetricKit
reports arrive without one, today the disk write exceptions
(`error.subtype == "disk_writes"`) and the CPU exceptions
(`error.subtype == "cpu_usage"`): MetricKit sends no run ID, and their call
stack has nothing KSCrash can recover one from. They do carry the device
(`system.device_app_hash`), the process ID (`system.process_id`) and the period
MetricKit gives for the diagnostic (`error.monitor_data.MetricKit.time_range`,
with `begin_ms` and `end_ms` in milliseconds since 1970). Every run summary
carries its `device_id`, `process_id`, `started_at_ms` and `ended_at_ms`. A
backend can match on those:

1. Take the run summaries whose `device_id` equals the report's
   `system.device_app_hash`.
2. Keep the ones whose `process_id` equals the report's `system.process_id`.
3. Pick the one whose window, `started_at_ms` to `ended_at_ms`, overlaps the
   report's range, `begin_ms` to `end_ms`, allowing a few seconds either side.

Match on the overlap, not on a single time. The range is MetricKit's period for
the diagnostics it delivered together, not the moment of the event, and neither
end has to fall inside the run: a disk write exception's range was a single
instant 1.3 seconds before its run's recorded start, and a CPU exception's range
started 18 seconds into its run and ended 37 seconds after the run did (a
watchdog crash delivered with it had the same range). `report.timestamp` is the
range's end, so it can miss the run by that much. Process IDs get reused, but
not within minutes on the same device, so the overlap settles it. These timings
are from iOS 27.2, where the range is to the millisecond. Before iOS 27 it is
the payload's `timeStampBegin` and `timeStampEnd`, to the second.

The report can arrive first. A run summary is only written on the next launch,
and a disk write exception can be delivered while its run is still going, so
hold an unmatched report until its summary comes in.

## Sessions

A session is one contiguous stretch of a run at a single user id and
perceptibility. A new one is cut whenever either changes, so backgrounding an
app or calling `setUserID(_:)` starts a new session.

Sessions arrive on the run summary as `sessions.records`, each carrying its own
guid, user, start and end, and whether it was user-perceptible. Every report
also carries `report.session_id` (`ReportInfo.sessionId`), the session that was
open when it was finalized, so a crash can be tied to the stretch of the run it
happened in.

## Metadata holds containers, and reports hold no nulls

The crash-safe key-value store behind `KSCrash.shared.metadata` now holds
arrays and dictionaries, not only scalars, so structured context survives a
crash without being flattened into a string first.

Alongside it, a delivered report carries **no JSON nulls at all**. The writer
omits a value it does not have, and every read the store performs resolves any
null that got in from an older or foreign writer to absence. A consumer walking
a report never needs a null check, which 2.6 could not promise. The single
exception is decoding `monitor_data`, which goes through `FaithfulMetadata`,
because a null a monitor deliberately wrote is a value and dropping it would
renumber the array around it.

## Monitor data has a namespace of its own

A monitor's data no longer risks colliding with the report schema. Delivery-time
data lands under `monitor_data.<monitorID>` at the report root, and the crashing
monitor's own section under `crash.error.monitor_data.<monitorID>`. Both survive
the typed model and read back with `monitorData(_:for:)`, so a custom monitor's
payload reaches a consumer intact instead of being dropped as unmodelled.

## Writing a monitor in Swift

2.6's plugin surface was a C `KSCrashMonitorAPI` table: C-convention closures,
`Unmanaged` context recovery, a strdup'd id, a locked enabled flag, and manual
payload boxing, hand-rolled per monitor. 3.0 adds a Swift layer
(`import KSCrashMonitorPlugins`) where a monitor is a protocol conformance:

```swift
final class MyMonitor: ReportSectionWriting {
    typealias EventPayload = MySnapshot
    static let id = "MyMonitor"

    let host: MonitorHost<MySnapshot>
    init(host: MonitorHost<MySnapshot>, configuration: Void) { self.host = host }

    func writeReportSection(payload: MySnapshot, writer: ReportSectionWriter) {
        try? writer.encode("snapshot", payload)
    }
}

config.plugins = [MyMonitor.plugin()]
```

`MonitorHost` is the typed face of the C callbacks: `handle(payload:…)` raises
an event and returns the written report, and the per-event payload is delivered
back to `writeReportSection` typed rather than as a void pointer.

### A monitor's life

The monitors of a run are chosen at install and fixed from then on: the ones
`config.monitors` selects and the ones in `config.plugins`. Nothing is added,
removed, started or stopped while the app runs, so a monitor has no "enabled"
switch to read or to guard.

The system calls a monitor at these moments:

- `init(host:configuration:)`, when `.plugin(...)` creates it. Keep the host
  and the configuration, and start nothing. The host cannot report events yet.
- `install()`, during the install, to tell it to start. Return whether it
  started. A monitor that returns `false` is not running: it gets none of the
  calls below, and the install goes on without it.
- `allMonitorsDidInstall()`, once every monitor has been started, and
  `runContextDidBecomeReady()`, once KSCrash knows how the previous run ended.
  A monitor that reports something about the previous run does it in the
  second.
- `uninstall()`, when the system wants it to stop reporting. Give back what
  `install()` set up.

Each has a default, so a monitor implements only the ones it has work for.

### How a section gets written

`writeReportSection` is called while a report is being written, so it is worth
knowing exactly when that is.

Your monitor calls `host.handle(payload:requirements:…)`. The payload is boxed
onto the event, and the event goes through the C pipeline, which writes a
report. While writing, the writer looks up **one** monitor, the one whose id is
on the event, and calls its `writeInReportSection`. The bridge recovers itself
from the C context, unboxes the payload back to your `EventPayload`, wraps the
raw C writer in `ReportSectionWriter`, and calls you. What you write lands under
`crash.error.monitor_data.<your id>`.

Two consequences worth knowing:

- A `nil` payload writes the report **without** your values:
  `writeReportSection` is not called for that event. Corpse capture uses this
  for a snapshot-less capture.
- If your type does not conform to `ReportSectionWriting`, the bridge leaves the
  C hook `nil`, so you produce no key at all rather than an empty object.

### What runs inside a crash handler

None of the protocol's methods do. The writer only asks the monitor named on
the event, so your `writeReportSection` runs only for events your own monitor
raised, and a Swift monitor raises those from a healthy process. A real crash
arrives carrying `Signal` or `MachException`, so the C monitor is asked and
yours is not. `host.handle` also refuses an event that would suspend this
process's threads to record them (`EventError.suspendsThisProcess`): your Swift
runs while the report is written, and a suspended thread can hold a lock it
needs.

That is why Swift is available here at all: protocol dispatch, ARC, allocation
and locking are all off limits once a signal or Mach exception handler is
running, and this layer uses every one of them.

A monitor that has something to do at the moment of a crash says so through
`unsafeCallbacks`, which holds C function pointers:

```swift
var unsafeCallbacks: UnsafeMonitorCallbacks {
    UnsafeMonitorCallbacks(willHandleEvent: mymonitor_willHandleEvent)  // a C function
}
```

`willHandleEvent` is called when an event is about to be handled, while your
monitor is running. The event can be any monitor's, a crash included, so the
call can come from inside a crash handler with the other threads suspended. The
function must be async-signal-safe C: no allocation, no locks, no Swift and no
Objective-C, and a Swift closure passed as `@convention(c)` is still Swift.
Keep it short, since everything it does delays the report.

Prefer a sidecar: record data as the app runs and merge it into the report at
delivery, with `ReportStitching` below. Use the hook only for a value that has
to be read at the moment of the event. `DiskMonitor` uses it for one number,
the free storage at the time of the event.

Detecting a crash is still C. If you are catching signals or Mach exceptions,
you are writing a `KSCrashMonitorAPI` table under the async-signal-safety rules
and wrapping it with `CMonitorPlugin(api:)`. The
[migration guide](Migration-Guide-for-KSCrash-2.6-to-3.0) lists what changed in
that table.

### Adding to a report later: ReportStitching and ReportEditing

Writing a section happens while the report is being written. Stitching is the
other opportunity, at **delivery** time, when a report is completed: when the
store reads it to send it, typically on a later launch, or right away for a
report that is finalized in its own run.

This exists because of the hot-path rule. A monitor watching a running app
should write as little as it can, as cheaply as it can, usually raw bytes into
a **sidecar** file next to the report. Interpreting those bytes, turning them
into JSON and merging them into the report, is deferred to delivery, which runs
at normal startup in a healthy process where allocation and Objective-C are
fine. The watchdog does this: it cannot parse JSON while the main thread is
hung, so it updates a small mmap'd struct and stitches it in later.

There are two ways in, one protocol each:

```swift
// ReportStitching: add your own data.
func stitchData(_ context: StitchContext) throws -> Metadata?

// ReportEditing: edit the whole report.
func editReport(_ report: inout ReportPatch, _ context: StitchContext) throws
```

`stitchData` is for a monitor with only its own data to add, which is most of
them. Return it, or nil for nothing to add, and the store places it under the
report's `monitor_data.<your id>`. Its keys are set over what is already there,
each call over the one before, and keys it leaves out stay as they were. A key
it returns never removes anything: nulls are dropped.

`editReport` is for a monitor that has to change the report outside its own
section. `ReportPatch` reaches any part of the report through a
`ReportPatch.Section<T>`, which names the keys that lead to it and the type
that models it (`.appMemory`, `.crashError`, or a `Section<MetadataValue>` for
any JSON value). `update` changes only what your edit changed, and keys the
type does not model stay as they were; `set` replaces the section and `remove`
clears it. An edit that changes the report's `id`, `run_id` or `monitor_id` is
refused, since those say which report it is, which run it belongs to and who
wrote it, and the report goes on as it came in. A throw from `editReport`
discards the whole edit.

A monitor may conform to both. Its data is placed before its edit runs, so the
edit sees it.

You get called once per sidecar of yours, with `context.scope` saying which
kind it was (`.run` for a per-run sidecar, `.report` for a per-report one), and
then once more with `.final` and no `sidecarURL`, after all sidecars have been
stitched, so you can complete the report using what is now in it. `context`
also carries the report's id and run id when it has them, and `report()`
decodes the report as stitched so far.

Every pass runs in one fixed order: KSCrash's own stitchers first, then every
monitor's `stitchData` in monitor id order, then every monitor's `editReport`
in monitor id order. There is no priority to set. Data a monitor returns lands
only under its own id, so the order cannot change it. An edit sees KSCrash's
stitches and every monitor's data from its pass, and of two edits to the same
value, the one from the later id stands. A monitor that needs another monitor's
data does that work in the final pass, when every sidecar's data is in the
report.

Take what you add only from the report and the sidecar. The report can be from
an earlier run, so nothing in this process's memory describes it. The call
never comes from inside a crash handler, and it must not call into the report
store. It can come from whichever thread reads or finalizes, which is why
`CrashMonitor` requires `Sendable`.

A throw is nothing to add: the report goes on without what that call would have
added, and KSCrash logs it with your monitor's id. Throw `StitchError.tryAgain`
only for a failure a later try could get past, such as a sidecar that could not
be opened, or one its writer may still be part way through. The report is then
not completed this time. During finalization the write-back is abandoned. On a
send the report is not handed out, and the send reports it kept with
`ReportReadError.stitchFailed`; the last of
`InstallConfiguration.maxStitchAttempts` sends (3 by default) hands it out
without your data. The exception is a recovered hang's report, which is deleted
when its finalization fails. So for a sidecar that is missing, or unreadable
for good, add nothing (return nil, or leave the report as it is) rather than
throw `tryAgain`: a retry holds back every report the sidecar belongs to (one
report for a `.report` sidecar, every report from the run for a `.run` sidecar)
for all of those sends. In the final pass `tryAgain` is nothing to add as well,
since with no sidecar to reread a retry cannot go differently.

A saved report is stitched by the monitors of the launch that sends it. A
monitor left out of a later launch does not stitch the reports it saved
earlier, and they go out without what it would have added.

Like section writing, both are conformances rather than defaulted methods, and
that is deliberate. A default cannot tell a monitor that meant to implement the
method and got the signature wrong from one that had nothing to say, and the
first compiles clean and does nothing forever. A monitor that conforms to
neither is left out of every stitch pass rather than being called to add
nothing.

## Writing a report from your own code

A monitor is a detector: chosen at install and running for the whole run. Code
that only has something to report now and then needs no monitor. Any code can
write a report after install, from any thread:

```swift
extension ReportWriterID {
    static let checkout: ReportWriterID = "com.example.checkout"
}

let id = try KSCrash.shared.report(.user, id: .checkout) { report in
    report.crash.error.reason = "The payment sheet never appeared"
}
```

KSCrash builds the report, hands it to the closure as the typed model to change
in place, and stores the result, to be sent like any other report. The first
argument is the report's error type. The writer's id is a stable name for the
code that writes the report: the report carries it as `report.monitor_id`,
which is how a reader tells one writer's reports from another's. Namespace it,
since the ids of KSCrash's own monitors are refused.

The call never ends the process. A report may still describe a fatal event,
and the writer says so in the model.

`capturing:` says what KSCrash records before the closure runs:

- `.snapshot()`, the default, is for a report about this process now. KSCrash
  records the process and the system as it does for any report, and runs the
  app's report callbacks. It records no threads.
  `.snapshot(omitting: .binaryImages)` leaves out the image list for a writer
  that has no use for it, and the list is then never captured.
- `.identity` records nothing beyond the report's own identity. It is for a
  report about something else, such as another process or an earlier run,
  whose writer supplies everything the report describes.

Three things to know:

- The closure runs while the report is being written, so it does not report
  anything itself. If it throws, nothing is stored.
- Every report counts toward `maxReportCount`, oldest deleted first.
- A send skips reports of the current run. To send this one in the run that
  wrote it, name the returned id in `sendReports(with:only:)`.

KSCrash's own profiler and MetricKit reports are written through this call.

## Hangs as a stream

`addHangObserver:` is replaced by `KSCrash.shared.hangEvents`, an
`AsyncStream<HangEvent>`, so watching the main thread is a `for await` loop and
cancellation is structured rather than an observer you must remember to remove.

A hang arrives as `started`, any number of `updated`, then `ended`, all from
the hang monitor's own thread and in that order. `started` comes once the hang
is recorded, with its report when one is written. A hang that is detected but
cannot be recorded arrives as `failed` in place of `started`, and nothing more
follows for it.

A hang that is still going when the app ends is a hang, whatever ended the
app. Unless a crash ended the run, the run summary's `terminationReason` is
`.hang`, SIGTERM and a normal exit included, since the app was stuck when it
stopped. A crash during a hang keeps the hang in its own report, under
`crash.error.hang`, and with `reportsResolvedHangs` on, the hang keeps a
non-fatal report of its own as well. Each report's `hangRecovered` says whether
the hang had ended at that report's moment, so two reports of the same hang
can differ.

A hang that starts while the app is starting up, before it is first active, is
reported like any other; 2.x dropped one that resolved. Its `duringStartup`
(`during_startup`) is true.

## Reports are written one at a time

An event can now declare that it would rather be dropped than have its report
written alongside one already in progress. The handler refuses it outright and
says so through `refusedReportInFlight`.

This matters for opportunistic captures, a resource sample or an observed hang,
where losing the event costs nothing and interleaving two report writes costs
correctness. Events that must be recorded leave the flag clear and are never
refused or delayed: a report write is far longer than any wait a crash path can
afford, so waiting would buy delay and no exclusion.

## Reports are recorded before the first unlock

An app can be launched in the background before the user unlocks the device for
the first time after a reboot, by a VoIP push, background location or a
`BGTask`. A crash in that launch used to be lost: reports took the container's
default protection class, whose key does not exist until that first unlock, so
the report could not be created.

Every directory KSCrash writes to now has data protection class D
(`NSFileProtectionNone`), and everything it creates there takes that class. The
metadata store and the monitor sidecars were already unprotected for the same
reason. A class D file is encrypted only with the device's own key, not one
derived from the passcode, so it can be read while the device is locked. Reports
can hold user data: keep anything that must stay protected while the device is
locked out of the report and its metadata. Give KSCrash directories of its own,
since a custom container is set to class D too.

## Out-of-process reporting with CrashReportExtension

Everywhere else, KSCrash writes the report from inside the dying process, in a
signal or Mach exception handler, under async-signal-safety rules. iOS 27's
`CrashReportExtension` offers the other arrangement, and 3.0 supports it.

You ship a `CrashReporterExtension`, and the system calls it after your app
dies:

```swift
func processCrashReport(process: CrashedProcess)
```

`CrashedProcess` carries the crash `reason`, the `binaryImages`, symbolication,
and a `corpsePort`, a **read-only** Mach port onto the dead process, enough to
read its threads, registers and memory. So the report is produced by a healthy
process, about a dead one, with no handler running inside the crash and none of
the async-signal-safety constraints that come with one.

The extension's bundle identifier has to be a child of the app's
(`com.example.myapp.crash-handler` for `com.example.myapp`), and its
`Info.plist` has to declare the extension point.

KSCrash captures from that corpse. The extension installs in corpse-reporting
mode and captures each `CrashedProcess` it is handed; the app lists the same
shared area and drains it on its next send.

```mermaid
flowchart LR
  C["a corpse handed to<br/>your extension"] --> W["captureCrashReport"]
  W --> S["Reports/.staging"]
  S -->|"renamed once whole"| R["Reports/"]
  R -->|"drained at the app's<br/>next sendReports"| A["the app's own store"]
  A --> D["delivered through<br/>your pipeline"]
```

Two targets are involved, and the only thing they share is the area: the same
`CorpseReportingConfiguration` value, built independently on each side, which is
how both derive the same directory inside the app group.

In the extension target:

```swift
import CrashReportExtension
import KSCrashCrashReportExtension

@main
struct MyCrashReporter: CrashReporterExtension {
    init() {
        let area = CorpseReportingConfiguration(
            namespace: "MyApp",
            container: .appGroup("group.com.example.app"))
        try? KSCrash.shared.installForCorpseReporting(with: area)
    }

    // Called by the system after the app crashes.
    func processCrashReport(process: CrashedProcess) {
        _ = try? KSCrash.shared.captureCrashReport(from: process)
    }
}
```

In the app, at install, so the captured reports can be read back:

```swift
import KSCrash
import KSCrashCrashReportExtension

var config = InstallConfiguration(namespace: "MyApp")
config.plugins = [CrashReportExtensionMonitor.plugin()]
try KSCrash.shared.install(config)
```

and at send, so the extension's area is drained into the app's own store:

```swift
var send = SendConfiguration()
send.reportPipeline = [.init(MyUploadStage())]
send.reportSources = [
    CorpseReportingConfiguration(
        namespace: "MyApp",
        container: .appGroup("group.com.example.app"))
]
let result = try await KSCrash.shared.sendReports(with: send)
```

List the area in one process's sends only, normally the app's. Sends in
different processes do not coordinate: two taking from the same area log errors
for each other's reports, and where the stores are on different volumes, can
send the same report twice.

The area is one kind of `ReportSource`. Anything that holds finished reports
outside the app's store can be one: conform to `ReportSource`, whose
`ReportReader` hands the send one `IncomingReport` at a time, as a file or as
bytes, and is told whether the store took it. The send takes every source's
reports into the store before listing, so they are delivered like any other.

A corpse-reporting install is not a lighter app install. It arms no crash
detection, owns no run of its own, and keeps no metadata, sessions or run
summaries, because everything it reports belongs to a process that has already
died. The app-facing API is meaningless in that process; install normally
instead if what you want is an extension that reports its own crashes.

## Sending is async Swift

Delivery is `try await KSCrash.shared.sendReports(with:)` against a pipeline of
`PipelineStage`s, one payload at a time. A stage returns the payload to pass it
on, `nil` to discard it, or throws to keep it on disk for the next send, so
"try again later" is a return value rather than a sink silently swallowing a
report. The result names the ids that were delivered, discarded and kept.
