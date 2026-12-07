---
applyTo: "Sources/KSCrash/KSCrash+Report.swift,Sources/KSCrash/ReportCapture.swift,Sources/KSCrash/ReportWriterID.swift,Sources/KSCrash/ReportError.swift,Sources/KSCrashRecording/KSCrashC.c,Sources/KSCrashRecording/include/KSCrashC.h,Sources/KSCrashRecording/KSCrashReportC.c,Sources/KSCrashRecording/Monitors/KSCrashMonitor_User.c,Sources/KSCrashRecordingCore/KSCrashReportDestination.c,Sources/KSCrashRecordingCore/include/KSCrashReportDestination.h,Sources/KSCrashProfiler/**,Sources/KSCrashMonitors/MetricKit/**,Tests/KSCrashTests/ReportCallTests.swift,Tests/KSCrashTests/ProfileReportTests.swift,Tests/KSCrashRecordingCoreTests/KSCrashReportDestination_Tests.m"
---

# Report call decisions

Settled decisions for `KSCrash.shared.report`, the call any code uses to write a
report, and for where a report's bytes go while it is written. Do not flag code
that follows them. When a decision changes or a new one is made, it is recorded
here.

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
  if it is not enough for them it is not enough for anyone.
- **Writing a report never ends the process.** The call has no terminate
  option, so it never collects something and then kills the app, and a report
  that ends the process stays with `reportException`. What the report
  describes is separate from that: it may describe a fatal event (a MetricKit
  crash diagnostic is the death of an earlier run), and the writer says so in
  the model.
- **The call is `KSCrash.shared.report(...)`.** "Report" names the act, where
  "write" names the mechanism and stops fitting once a report can be started
  and finished later. The caller passes the report's error type and the
  writer's id (`ReportWriterID`, a type of its own that lands in
  `report.monitor_id`), so neither can be left out, then completes the report
  in a closure that receives it as the model:
  `report(_ type:, id:, capturing:, complete:)`, returning the report's id. A
  built-in monitor's id is refused as a writer's id.
- **The report keeps the id KSCrash gave it, and the writer's id.** The store
  files a report under the id it carries, and a report stored under an id
  already in use would replace that report. The writer's id is checked on the
  way in (no built-in monitor's), and a closure could otherwise replace it with
  one. A closure that changes either makes the call throw
  `ReportError.identityChanged`, and nothing is stored.
- **The writer's id names who wrote the report and decides nothing else.** A
  snapshot is an event of the User monitor, and the event keeps that monitor's
  id; the writer's id travels beside it (`reportWriterId`) and lands only in
  `report.monitor_id`. The report's error section holds the writer's type and
  no monitor's section. Rejected: putting the writer's id in the event's
  monitor id, which made a monitor sharing the id write its section into a
  report it never raised.
- **The call takes reports from the moment the store and the pipeline are
  ready.** That is before any monitor starts, so a monitor that reports from
  its own start-up, or from `runContextDidBecomeReady`, is not refused (a
  MetricKit diagnostic can arrive while the install is still going, and
  MetricKit delivers it once). Rejected: waiting for the end of the install,
  which dropped those, and moving MetricKit's subscription later, since every
  monitor callback runs before the install ends.
- **A reporter-only install takes no report call.** Its store writes into a
  staging folder that only a corpse capture is published out of, so a report
  written any other way would be swept unseen. Both captures answer
  `.notInstalled`.
- **A completed report larger than the store reads back is not stored.** The
  store reads back at most `KSCRS_MAX_REPORT_SIZE` bytes, so the call answers
  `.notStored` rather than an id that can never be read. The crash pipeline
  has the same limit and cannot refuse, which is left as it is. The limit is
  judged on the bytes the store writes, not only on the report as built:
  reports are written as compact JSON everywhere, since indenting a deeply
  nested report (a profile) multiplied it several times over on disk, and the
  store checks the size of what it writes. A finalization that would grow a
  report past the limit leaves it as it was written, to be stitched at
  delivery instead.
- **The writer says what KSCrash captures for the report.** The call takes the
  kind of capture (`capturing:`, a `ReportCapture`), named for what gets run to
  build the report the writer receives: `.snapshot`, where the report pipeline
  captures this process now, for a report about this process (a profile), or
  `.identity`, where nothing is captured beyond the report's own identity, for
  a report about something else (a MetricKit diagnostic describes a process
  that already died, and keeps nothing else the pipeline writes). `.identity`
  does not run the pipeline, so a writer that would replace what the pipeline
  writes does not pay for it. An identity report only adds data to the store,
  so none of the app's crash-time callbacks run for it, and it carries no
  process name: nothing in it says it is about this process. Swift has the one
  call; C has one function per capture (`kscrash_reportSnapshot`,
  `kscrash_reportIdentity`), since the two share only their argument checks:
  one raises an event through the User monitor, as
  `kscrash_reportUserException` does, and the other adds to the store, as
  `kscrash_addUserReport` does. Rejected, after being built once: one C
  function with a bool choosing the path, which left arguments that mean
  nothing to one of the two.
- **A part the writer has no use for is never captured.** A snapshot takes the
  parts to leave out (`.snapshot(omitting: .binaryImages)`), which reach the
  event's context before the report is written (`omitBinaryImages`), so the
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
  runs, and it cannot raise another event: a non-fatal event raised on the
  thread of a report pass is refused, never taken for the handler crashing,
  which would store a fatal report for a crash that never happened and switch
  crash detection off for the run. Rejected, after being built once:
  handing the report out of the pipeline for the caller to complete and store.
  Every step the pipeline runs after a write then has to be rebuilt outside
  it: finalize by id, then the did-write callback with the event's
  requirements carried out, and the write gate, which was missed, so the
  report was stitched with nothing marking it in flight. The call takes no
  lock of its own: an identity report never enters the pipeline, and a
  snapshot enters it as any event does.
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
  report. A file with no path of its own gets its place in the store, so the
  context has no separate report path. Rejected, after being built once: one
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
- **The profiler is not a monitor.** It detects nothing and is never started or
  stopped; it only writes a report when the app asks for one, through the
  report call, as a snapshot without the image list. MetricKit, which is a
  monitor, writes each diagnostic's report through the same call, as an
  identity report. Rejected: registering the profiler at install as a plugin
  (it is not a monitor, and the app would have to list it), and a call that
  builds a snapshot without the pipeline (the app's crash-time callbacks and
  the monitors' event-time updates would stop running for these reports).

## Decided for later

- **A report has a lifecycle, and the call grows into it.** Today a report is
  written in one call. Later a report can be started, kept staged while its
  data collects, and finished or cancelled
  ([#924](https://github.com/kstenerud/KSCrash/issues/924),
  [#1068](https://github.com/kstenerud/KSCrash/issues/1068)). The one-shot
  write is the simplest case of that surface, not a separate one.
- **`reportException` becomes an overload of `report`.** It is the same act
  for one kind of event. On hold.
- **Setting `monitor_data` through the model.** It is read-only today, and a
  writer outside the repo will need it; in-repo writers add typed fields to the
  model.
- **A profile's report starts when the profile starts**
  ([#1068](https://github.com/kstenerud/KSCrash/issues/1068)), after report
  staging ([#924](https://github.com/kstenerud/KSCrash/issues/924)). Today the
  samples live in memory and the report is written at the end, so a long
  profile is heaviest when it is written and a crash loses every sample. The
  report is written at the start and staged while the profile runs, and the
  samples go to a per-report sidecar tied to it, holding addresses only. A
  built-in monitor that only stitches, as UserInfo does, builds the profile at
  delivery. `endProfile` keeps the report, a new `cancelProfile` deletes it and
  its sidecar, and a crash mid-profile leaves it staged for the next launch to
  promote; `writeReport()` goes away. The report carries `binary_images` as
  every report does and the backend symbolicates, so the in-process symbol
  lookup goes. A profile is always a report of its own, never part of a crash
  report: a run has many reports.
