---
applyTo: "Sources/KSCrashRecording/KSCrashReportStoreC.m,Sources/KSCrashRecording/include/KSCrashReportStoreC.h,Sources/KSCrash/Store.swift,Sources/KSCrash/Store+TakeIn.swift,Sources/KSCrash/SendDriver.swift,Tests/KSCrashRecordingTests/KSCrashReportStoreC_*,Tests/KSCrashTests/StoreTests.swift"
---

# Report store decisions

Settled decisions for the report store and taking reports in. Do not flag code
that follows them. When a decision changes or a new one is made, it is recorded
here.

- **A store belongs to one process.** `g_mutex` and the take-in claim are
  per process, and every exclusion below is built on them. Two processes on one
  reports directory, a second instance of the same macOS app included, are
  outside the store's contract, not a race to harden against: a finding that
  needs a second process on the store (a sweep removing another process's
  `.tmp`, two take-ins from two processes) is not a finding. Only races inside
  one process count, between its threads, or between a crash and the next
  launch.
- **Only a take-in holds the take-in claim.** One take-in runs per store
  directory at a time, and a send that finds the claim taken skips its sources
  for that send rather than waiting. Nothing else takes that claim, the end of
  send cleanup included: a holder that takes nothing in turns that skip into a
  send whose sources are never read, which happens at launch when a run-summary
  send with nothing to send finishes while a report send is starting.
- **Each leftover is swept where its writer's exclusion already holds.** A
  report write's `.tmp` is swept at the end of a send, under `g_mutex`, because
  every writer of one holds `g_mutex` from opening it until it is renamed or
  removed. A take-in's `.incoming` copy is swept by a take-in at its start,
  under its claim, because the copy is written outside `g_mutex`. The one case
  this leaves is a crash in the middle of a cross-volume copy in an app whose
  later sends have no sources: one stray file that nothing lists. That needs a
  copy across volumes, which only happens when a rename fails with `EXDEV`, and
  is not worth a second record of take-in activity or a claim held by cleanup.
- **A recrash's `.old` file is not swept.** `kscrashreport_writeRecrashReport`
  renames the interrupted report, `.old` in place of its `.json` (so not a
  report name plus a suffix, as the swept files are), and removes it once the
  recrash report is written. One is left when the process dies a third time
  inside that write, or when the recrash report cannot be opened, in which case
  the `.old` is the only copy of the interrupted report. Either way it is a
  single file that nothing lists, written by the crash handler, so no lock the
  sweeps hold covers it. A change that sweeps it deletes that copy.
- **Neither sweep runs at `kscrs_initialize`.** It is on the app's startup
  path; a leftover is not a report name, so nothing reads it while it waits.
- **A take-in's copy stays outside `g_mutex`.** The app's own threads take
  `g_mutex` to add user reports and finalize hangs, and a whole report's copy
  and flush must not hold them up. (The crash handler never takes `g_mutex`.)
- **A sweep removes only a report name plus its suffix.** Anything else in the
  reports directory is not the store's to remove.
- **The store's own bookkeeping lives in one index file, `store-index.json`,
  in the reports directory.** It holds the store's bookkeeping about reports
  and run summaries, never data a report carries (today, the failed stitch
  attempts of kept ones; see "What lives in a report and what lives in the
  store's index" in `stitching.instructions.md`), is read and
  written only under `g_mutex`, and is not a report name, so the lister, the
  take-in and the sweeps leave it alone. Its entries for reports and summaries
  that are gone are dropped by the end-of-send sweep, which covers every way
  one leaves the store.
