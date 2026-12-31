---
applyTo: "Sources/KSCrashRecording/KSCrashReportStoreC.m,Sources/KSCrashRecording/include/KSCrashReportStoreC.h,Sources/KSCrashRecording/include/KSCrashCConfiguration.h,Sources/KSCrashRecording/KSCrashRunContext.m,Sources/KSCrashRecording/Monitors/*Stitch*,Sources/KSCrashRecording/Monitors/*Sidecar*,Sources/KSCrashRecordingCore/KS*Sidecar*,Sources/KSCrashRecordingCore/include/KS*Sidecar*,Sources/KSCrashRecordingCore/include/KSCrashMonitorAPI.h,Sources/KSCrashRecordingCore/KSCrashMonitor.c,Sources/KSCrashRecording/Monitors/KSCrashMonitor_Watchdog.c,Sources/KSCrashMonitorPlugins/CrashMonitor.swift,Sources/KSCrashMonitorPlugins/Monitor.swift,Sources/KSCrashMonitorPlugins/ReportPatch.swift,Sources/KSCrashMonitorPlugins/StitchContext.swift,Sources/KSCrashMonitorPlugins/ReportSectionWriter.swift,Sources/KSCrashReportModel/ReportJSONCoding.swift,Sources/KSCrash/Store.swift,Sources/KSCrash/ReportReadError.swift,Sources/KSCrash/SendResult.swift,Sources/KSCrash/InstallConfiguration.swift,Sources/KSCrashCrashReportExtension/*Stitch*,Tests/KSCrashRecordingTests/*Stitch*,Tests/KSCrashRecordingTests/KSCrashReportFinalizer_Tests.m,Tests/KSCrashRecordingCoreTests/KSSidecarFormat_Tests.m,Tests/KSCrashRecordingCoreSwiftTests/SidecarFormatTests.swift,Tests/KSCrashMonitorPluginsTests/ReportPatchTests.swift,Tests/KSCrashReportModelTests/ReportJSONCodingTests.swift"
---

# Stitching decisions

Settled decisions for stitching (adding what a monitor recorded outside a
report to the report when the report is read or finalized) and for the run
sidecars the built-in stitchers read. Do not flag code that follows them. When
a decision changes or a new one is made, it is recorded here.

## Where the stitch runs

- **The stitch runs in the C store, for every install.** `kscrs_readReport`
  and `kscrs_finalizeReport` run it, and Swift takes part only through the
  monitor table's stitch slots (`stitchData`, `createEditedReport`). A Swift
  version of the walk was built and dropped: a C install lost stitching, and
  the port brought bugs the working C did not have, one of them a crash of the
  host app on every send of a crafted report.
- **The built-in stitchers stay Objective-C.** Written in Swift, they would make
  `KSCrashRecording` call a Swift target, and `KSCRASH_NAMESPACE` cannot rename
  Swift symbols, which breaks the namespaced C builds a C install exists for.
- **Stitches run one at a time, under the store's mutex.** It covers the read,
  the stitch, the write-back and the delete, so a write-back cannot bring back
  a report that was just deleted. A stitch must not call into the store: the
  mutex is not recursive.
- **A stitch never runs inside a crash handler, and is not async-signal-safe.**
  It takes the store's mutex, allocates, builds Foundation objects and runs
  Objective-C and Swift, none of which a crash handler may do. A fatal report
  is stitched when it is read for delivery, after the next launch. A report is
  stitched during its own run in two cases, both in a process that is still
  healthy:
  - When it is finalized. The event handler finalizes only an event raised
    with finalize requested, which no crash handler requests, and only when
    the event is not locally fatal and the store gave the report an id. It
    does so after the suspended threads are resumed and the handler slot is
    freed (`KSCrashMonitor.c`). A monitor can also finalize a report it wrote
    earlier, outside any handler, on its own thread, through the store's
    private finalize call.
  - When a report of the live run is read. The Swift bulk send skips the live
    run and sends one named in the selection; a direct read through the C
    store's read calls stitches whatever it is given.

  In both, a stitch can read a live run's sidecar while it is being written.

## Run sidecars

- **The run sidecars share one internal format and one reader, with no header
  in a public module.** They live in `KSCrashRecordingCore`, whose headers are
  not API; a header in a public module would make `magic`, `version` and the
  `_UNUSED` slots API. Typed readers over `kssidecar_read` keep the check that a struct
  matches its format, which one reader taking an enum would lose.
- **A sidecar's size picks its version, and the version it declares must
  match.** A file is one byte longer than its struct, so each version must be
  more than one byte larger than the one before (`KSSIDECAR_ASSERT_VERSION_GROWS`);
  a field added in the previous version's tail padding leaves the size as it
  was and fails that check.
- **A read that no later read can improve is `Unrecoverable`; anything a later
  read might get past is `Failure`.** `Unrecoverable`: a missing file, a
  directory or other non-regular file that opens, a file too short for any
  version, a wrong magic, a version that disagrees with the file's size.
  `Failure`: a file that exists but cannot be opened, whatever the reason, and
  a read that fails. Sorting open errors further is not worth it, since the
  store bounds how often a `Failure` is retried.
- **The hang sidecar's version 2 is 48 bytes.** Version 1's tail padding is the
  named `reserved_UNUSED`, and `duringStartup` follows it. A version 2 file
  written by a develop build before this layout holds the 40-byte struct, so it
  reads as `Unrecoverable` and its report has no hang section. No release wrote
  one.
- **A fixed-size string field is read with its own size as the bound,
  everywhere it is read.** This library's writer always ends them with a NUL;
  another writer, or a damaged file with a valid header, may not. The report's
  System stitch and the run context (the run summary, and how the previous run
  ended) read the same fields, so they must read a damaged one alike.

## The built-in stitchers

- **A built-in stitcher that reads one sidecar goes through
  `ksstitch_stitchedReport`.** The scope guard and the read verdicts live in one
  place, so no stitcher states them differently. A stitcher that also works in
  the final pass, which reads no sidecar, does that first: Lifecycle adds
  `session_id` there from the run's `.sessions` log, so a run whose sidecar is
  gone still gets it, and the Watchdog decides the cause of death of a report
  its run pass could not stitch.
- **A built-in stitcher reads the report and the files of the report's run.**
  The report can be from an earlier run, so this process's memory does not
  describe it. The exceptions: the Watchdog reads the run's lifecycle, resource
  and system sidecars through RunContext, and its final pass leaves a report of
  the live run alone, since that run has not ended.
- **A Watchdog stitch into a report with no `crash.error` delivers the report
  as it is.** No later read adds one, and failing there would block
  finalization or get a recovered hang's report deleted.

## What lives in a report and what lives in the store's index

- **What a report describes or must carry lives in the report; the store's
  bookkeeping about a report lives in the store's index.**
- **`report.finalized` lives in the report.** `kscrs_finalizeReport` sets it on
  a report stitched during its own run, and a read skips stitching for a report
  that has it.
  - It changes in the same write as the stitched data, one atomic rename, so
    the mark and the data cannot disagree. In the index it would be a second
    write, and a failure between the two (a crash, or the second write failing
    while the run goes on) leaves a wrong report either way. Report written
    first: the next read stitches again from the run's files, and if the run
    went on, their later data overwrites the live data finalizing captured.
    Index written first: a report that was never stitched skips stitching, and
    a recovered hang goes out with the faked `SIGKILL` only the rewrite removes.
  - The app reads it, as `ReportInfo.finalized`.
  - Non-fatal reports written during the app's own run are finalized (user
    reports, user-reported exceptions, snapshots and profiles, recovered
    hangs), so the index would hold an entry for each of them for as long as
    it is in the store.
- **The stitch attempt count lives in the store's index.** It is bookkeeping:
  - It changes when a stitch fails during a send's read, where the report is
    left as it is. In the report, every failed try would decode, re-encode and
    rewrite the whole report to change one number.
  - Losing it gives the kept items their tries again: a few more held sends
    (two by default), and nothing in a report goes wrong.
  - It does not need to move with the file: reports are read for sending only
    from the store that sends them, after the take-in.
  - The app has no use for it, and the store would have to strip it from every
    report it hands out.
  - It is rare: the index exists only while some stitch keeps failing.

  A run summary's count is bookkeeping for the same reasons; in the `.run`
  file it would mean rewriting the summary on each failed try.

## A stitch that fails

- **A report whose stitch fails is kept and read again, for at most
  `maxStitchAttempts` sends (default 3).** Sending it at once would lose that
  monitor's data for good over a failure the next send may get past; keeping it
  without a limit would let a failure that never clears (a broken plugin, a
  damaged file) keep it from being sent at all. The last of those sends hands
  the report out without the failing monitors' data (or, when a sidecar folder
  cannot be listed, without that whole pass's data), and every failed stitch is
  logged as an error naming its monitor. A report that has used its tries keeps
  its count at the limit, so a send that keeps it for another reason (offline,
  say) does not give it its tries back. Every kind of failure counts the same.
- **A run summary whose sessions or metadata cannot be read gets the same
  limit.** The same `maxStitchAttempts`, counted in the same index by run id;
  the last send hands the summary out without the part it could not read.
  Without it, a failure that never clears held the summary back until the
  summary cap pushed it out unsent. A `.run` file that cannot be read itself is
  not counted: there is no summary to send without it.
- **The attempts are counted in the store's index, `Reports/store-index.json`.**
  It is the store's own bookkeeping, not part of any report: two tables, report
  id to failed attempts (`stitch_attempts`) and run id to failed attempts
  (`run_stitch_attempts`), written only under the store's mutex (the Swift
  summary send counts through `kscrs_keepRunSummaryAfterStitchFailure`),
  created at the first failure and removed when it records nothing. The
  end-of-send sweep drops entries for reports and summaries that are gone,
  which covers every way one leaves.
  Its name is not a report name, so nothing lists, takes in or sweeps it as one.
  Rejected: counting in the report (it is the store's bookkeeping; see "What
  lives in a report and what lives in the store's index"), in a side file per report (this is the store's, not a
  report's), and in `store.json`
  (written once by the Swift install, read by other processes, absent in a C
  install).
- **A read with no report id has nothing to count with, so it sends the report
  on the first failure** (`kscrs_readReportAtPath`).
- **In the final pass, false, NULL or a throw is nothing to add.** No sidecar was read,
  so a retry cannot go differently, and treating it as a failure would hold back
  every report.

## Editing a report

- **`ReportPatch` edits sections only.** Every edit names a `Section<T>`: no
  string paths, no whole-report edit, no public dictionary. A section's init
  already names any path, and `Section<MetadataValue>` carries any JSON whole.
  Not taken: generated per-section patch types, a model that keeps unknown keys
  through `inout Report` (its own project), and an RFC 7386 merge patch. A
  merge patch is a JSON object applied recursively over the report: an object
  merges into the object there, any other value replaces, and `null` deletes.
  Data a monitor adds to its own section already has `stitchData`, and deleting
  by `null` would give null a meaning in what a stitch returns, when a report
  holds none (`report-nulls.md`).
- **The report model's stored fields are `public var`** (#1069), so a typed
  edit compiles for anyone holding a `ReportPatch`. Which protocol a stitcher
  conforms to decides what it may change, not the model's setters. The report's
  id is the exception: it is `let`, since the store files a report under it.
  A whole section can still be replaced through `ReportPatch`, so the stitch
  walk refuses an edited report whose identity changed (see "The stitch
  protocols"), as the report call refuses a changed id or writer id
  (`ReportError.identityChanged`).
- **Dates in report and run summary JSON are seconds since 1970.** Every coder
  of that JSON in the library comes from `JSONEncoder.forReports()` and
  `JSONDecoder.forReports()`, so no two disagree; Foundation's default, seconds
  since 2001, puts a date 31 years off for any reader using the other. The
  model's own timestamps keep the formats their types write by hand.

## The stitch protocols

- **Two protocols, one hook each.**
  - `ReportStitching.stitchData(_ context:) throws -> Metadata?`, C slot
    `stitchData`: the monitor returns only its own data, and the store places
    it under the report root's `monitor_data.<id>`.
  - `ReportEditing.editReport(_ report: inout ReportPatch, _ context:) throws`,
    C slot `createEditedReport` (was `createStitchedReport`): the monitor edits
    the whole report through `ReportPatch`. The C name keeps the Create Rule
    prefix, since the caller owns what it returns.
  - Rejected: `UnsafeReportStitching` ("unsafe" means code that runs as C,
    where Swift cannot be used, and this is Swift) and `ReportPatching` (it
    names the type the monitor is handed, not what the monitor does).
- **`stitchData` merges, and never removes.** The returned object's top-level
  keys are set over the root `monitor_data.<id>`, each pass (run, report,
  final) over the one before. A nested value is replaced whole, and keys an
  earlier pass returned and this one does not stay. An empty object with no
  section there writes `{}`. The store drops nulls from the payload, so a
  returned key never removes anything; a monitor that needs a key gone uses
  `ReportEditing`.
  - A `monitor_data` or `monitor_data.<id>` that is not an object is replaced
    by an object.
  - The call and the placement both run inside the walk's `@try`: an exception
    that unwinds with the store's mutex held leaves the store locked for good.
  - A read stitches from the file again and is never written back, so merges
    do not pile up; finalize writes once.
- **The `stitchData` slot hands back JSON text, not a dictionary.** A
  dictionary can hold a value the store's encode refuses (an object of another
  class, a key that is not a string), and the report could then not be read at
  all. It can also hold a value the encode writes wrongly: a non-finite number,
  which the Swift decode then refuses, and an `NSDate` or `NSData`, which
  become strings. The store decodes the text the way the UserInfo stitch
  decodes a metadata record, with one shared helper: strings that cannot be
  represented refuse it, depth is measured with the report root and
  `monitor_data` above the value, as `user` is for a metadata record (see
  "Depth is measured from where the value lands" in `metadata-store.md`),
  nulls are dropped after the decode, and an escaped NUL or a non-finite
  number refuses it. A payload that is not an object, does not decode, or is
  refused is nothing to add, logged with the monitor's id. The Swift bridge
  encodes with `JSONEncoder.forReports()`; an integral `Double` is written as
  an integer, which reads back as an integer, and a `Double` read of it gives
  the same value.
  - The editor slot keeps a dictionary: an edit starts from the whole report,
    and a Swift edit reaches it only through `ReportPatch`, whose values are
    JSON's own.
- **An edited report whose identity changed is refused.** The identity is
  `report.id`, `report.run_id` and `report.monitor_id`; each is compared, a
  field absent before and after counting as unchanged. The store files a
  report under its id and a send names it by that id; the run id decides which
  run's files a later pass reads and whether a send treats the report as the
  live run's; the monitor id decides whether the Watchdog treats the report as
  its own. A stitch that changes one makes later stitches and the send treat
  the report as a different one. The walk keeps the report it passed in and
  logs the monitor's id. It is nothing to add, not a retry: the same report
  gives the same result on the next try.
  - Not in the identity: every other `report` field. No library code acts on
    one after a stitch except `finalized`, and a stitch cannot change what it
    decides: a read checks it before stitching, and finalize sets it after.
- **A throw is nothing to add, unless the monitor asks for another try.** A
  monitor that hit something a later try can get past (a sidecar that could
  not be opened, or that its own writer may still be part way through) throws
  `StitchError.tryAgain`, and the report is kept for at most
  `maxStitchAttempts` sends. Every other throw, the library's own
  `ReportPatch` errors included, is nothing to add, logged with the monitor's
  id. The built-in stitchers retry only what they know a later read can get
  past (`KSCrashSidecarReadFailure`); a plugin's unmarked throw is treated as
  something no later read can improve, because a failure is not free. It
  keeps the report from being finalized and holds it back from the send, and
  a recovered hang whose finalization fails is deleted, so an unmarked throw
  at finalize would cost a recovered hang its whole report rather than one
  monitor's data. Elsewhere a failed finalize only moves the stitch to the
  send. In the final pass every throw is nothing to add, as before. A C
  stitcher keeps the same rule through its return: false or NULL asks for
  another try.
  - Where it gives the wrong answer: a monitor that meets a passing failure
    and throws its own error instead of `tryAgain` delivers the report without
    its data, and at finalize, finalizes the report without its data for good.
    A monitor that throws `tryAgain` at finalize still gets a recovered hang
    deleted. Throwing `tryAgain` for a failure that never passes costs at most
    `maxStitchAttempts` held sends.
- **A failure at finalize abandons the write-back**, so the next read stitches
  again. A recovered hang whose finalization fails is still deleted ("keep the
  delete", 2026-10-03). Nothing to add finalizes without that monitor's data.
- **A monitor may have both hooks.** Its `stitchData` and the placement run
  before its `createEditedReport`, which sees the result: a built-in runs both
  in its place in the list, and a plugin's join their groups in the fixed
  order (see "Stitch order"). A failure of one does not stop the other.
- **A throw from `editReport` discards the whole patch.** The report goes on as
  it came in.
- **`StitchContext`** carries the scope, the sidecar's URL (nil in the final
  pass), the report's id and run id when it has them, and `report()`, the
  report as stitched so far, decoded on first use.
- **`CrashMonitor` requires `Sendable`.** The store calls the hooks from
  whichever thread reads or finalizes, so a monitor is used from more than one
  thread.
- **The corpse monitor stitches through `ReportEditing`.** What a deliverable
  report carries does not change. The snapshot is moved first and always (a
  `Section<MetadataValue>` from `crash.error.corpse.snapshot` to `corpse`), and
  each typed edit after it fails on its own, leaving that section as stitched.
- **No rule says who may write where in a report.** The placement contract
  ("a custom monitor puts its data in a framework-owned namespace") is removed
  from `KSCrashMonitorAPI.h` and `monitor-sidecars.md` (ruled 2026-12-07): the
  whole library writes to reports, and a list of who may is an implementation
  detail that breaks the first time it changes. What stays are facts about the
  model: a `monitor_data` section is a JSON object, and data the model does not
  carry is not part of a delivered `Report`.

## Stitch order

- **The stitch `priority` is removed, and stitching runs in one fixed order.**
  In every pass: KSCrash's built-in stitchers first, in a fixed list; then
  every `stitchData`, in id order; then every `createEditedReport`, in id
  order. Removed with it: `KSCrashMonitorAPI.priority`, the
  `KSCrashStitchPriority*` constants and `CrashMonitor.stitchPriority`.
  - The list is Lifecycle, Resource, System, UserInfo, Watchdog
    (`g_builtInStitchOrder` in `KSCrashReportStoreC.m`), the order the
    constants gave. Watchdog is last: its stitch can rewrite the report's type
    and must see every other built-in's data. A built-in that stitches and is
    missing from the list runs just before Watchdog, so forgetting to add one
    cannot break that.
  - Whether a monitor is a built-in comes from the registry's record of how it
    was added, never from its id, so a plugin under a built-in's id runs as a
    plugin.
  - Why: data a monitor returns lands only under its own id, so it cannot
    collide and its order does not matter; a monitor that overrides a KSCrash
    field runs after every built-in, so it always wins, whatever number anyone
    picked; and one list replaces six constants spread over six monitors. A
    number never really ordered two plugins anyway: their authors pick numbers
    without knowing about each other.
  - A monitor that needs another monitor's data does that work in the final
    pass: every monitor's data from the run and report passes is in the report
    by then, whatever the ids. Built-ins run first in every pass, so every
    plugin sees their data.
  - Not built: a monitor declaring which ids it runs after. It is the fix if a
    real case needs one plugin's final-pass work after another's, and adding it
    breaks nothing.

## Decided for later

- **Nothing replaces `SidecarMetadataMonitorPlugin`.** The monitor layer
  removes it (see `monitor-registry.instructions.md`), and step 6 builds no
  rewrite of it. A plugin getting its own metadata store that KSCrash stitches
  is open for discussion in #1076.
