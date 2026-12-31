---
paths:
  - "Sources/KSCrashRecording/KSCrashReportStoreC.m"
  - "Sources/KSCrashRecording/KSCrashReportStoreC+Private.h"
  - "Sources/KSCrashRecording/include/KSCrashReportStoreC.h"
  - "Sources/KSCrashRecording/include/KSCrashCConfiguration.h"
  - "Sources/KSCrashRecordingCore/include/KSCrashMonitorContext.h"
  - "Sources/KSCrashRecordingCore/include/KSCrashMonitorAPI.h"
  - "Sources/KSCrashRecording/Monitors/*Sidecar*"
  - "Sources/KSCrashRecording/Monitors/*Stitch*"
  - "Sources/KSCrashRecordingCore/**/KS*Sidecar*"
  - "Sources/KSCrashRecording/KSCrashC.c"
  - "Sources/KSCrashRecording/include/KSCrashC.h"
---

## Monitor Sidecar Files

Sidecars allow monitors to store auxiliary data alongside crash reports without modifying the main report. This is important for monitors (like the Watchdog) that need to update report data after initial writing — doing so with ObjC JSON parsing during a hang would risk deadlocking on the same runtime locks being monitored.

The settled decisions for stitching and the run sidecars, with their reasons, are in `.github/instructions/stitching.instructions.md`. Read it before changing either.

### How Sidecars Work

1. **Writing**: A monitor can request a sidecar path at any time and write auxiliary data there. For example, a monitor might write the initial sidecar during event handling and update it periodically afterwards as conditions change.

2. **At report delivery time** (next app launch): When the report store reads a report via `kscrs_readReport`, it scans the sidecar directories for matching files and calls each monitor's stitch slots (`stitchData`, `createEditedReport`) to merge sidecar data into the report before delivery.

3. **Cleanup**: Sidecars are automatically deleted when their associated report is deleted (via `kscrs_deleteReportWithID` or `kscrs_deleteAllReports`).

### Directory Layout

```
<container>/KSCrash/<namespace>/<bundleID>/
├── Reports/
│   └── 01234567890123456789-A1B2C3D4-....json         (<startNs>-<UUID>.json)
├── Sidecars/                                          (per-report)
│   ├── Watchdog/
│   │   └── A1B2C3D4-....ksscr                         (<reportID>.ksscr)
│   └── AnotherMonitor/
│       └── A1B2C3D4-....ksscr
├── RunSidecars/                                       (per-run)
│   └── a1b2c3d4-e5f6-7890-abcd-ef1234567890/
│       └── Watchdog.ksscr
├── Runs/                                              (.sessions / .run)
└── Data/
```

Per-report sidecars: `Sidecars/<monitorId>/<reportID>.ksscr` — one file per report per monitor. Per-run sidecars: `RunSidecars/<runID>/<monitorId>.ksscr` — one file per process run per monitor, shared across all reports from that run.

### Requesting a Sidecar Path (Monitor Side)

Monitors receive a `KSCrash_ExceptionHandlerCallbacks` struct during `init()`. Two path callbacks are available:

- `getReportSidecarPath` (`KSCrashReportSidecarPathProviderFunc`) — per-report sidecar, tied to a specific crash report ID.
- `getRunSidecarPath` (`KSCrashSidecarRunPathProviderFunc`) — per-run sidecar, shared across all reports from the current process run.

Usage from within a monitor:

```c
static KSCrash_ExceptionHandlerCallbacks *g_callbacks;

static void monitorInit(KSCrash_ExceptionHandlerCallbacks *callbacks) {
    g_callbacks = callbacks;
}

// Per-report sidecar (when you have a reportID):
char sidecarPath[KSCRS_MAX_PATH_LENGTH];
if (g_callbacks->getReportSidecarPath &&
    g_callbacks->getReportSidecarPath("MyMonitor", reportID, sidecarPath, sizeof(sidecarPath))) {
    // Write sidecar data to sidecarPath using C file I/O
}

// Per-run sidecar (no reportID needed):
char runSidecarPath[KSCRS_MAX_PATH_LENGTH];
if (g_callbacks->getRunSidecarPath &&
    g_callbacks->getRunSidecarPath("MyMonitor", runSidecarPath, sizeof(runSidecarPath))) {
    // Write per-run data to runSidecarPath using C file I/O
}
```

Both callbacks create the necessary subdirectories automatically and return `false` if sidecars are not configured or the path is too long.

### Stitching Sidecars into Reports (Monitor Side)

A monitor takes part in stitching through one or both of two slots on `KSCrashMonitorAPI`. The settled rules, with their reasons, are under "The stitch protocols" in `stitching.instructions.md`.

**`stitchData`** hands back only the monitor's own data:

```c
bool (*stitchData)(CFDictionaryRef report, const char *sidecarPath, KSCrashSidecarScope scope,
                   KSCrashStitchPayload *out, void *context);
```

- `out->json` receives one JSON object as malloc'd UTF-8 text (`out->length` bytes), which the store frees; NULL is nothing to add. The store decodes it with `ksstitch_containerFromJSON` (the same rules the UserInfo stitch applies to a metadata record: nulls dropped after the decode; an unrepresentable string, an escaped NUL, a non-finite number or nesting too deep for where it lands refuses it) and sets its members over `monitor_data.<monitorId>` at the report root, each call over the one before. A payload that is not an object, or is refused, adds nothing and is logged.
- Returns false for a failure a later try could get past; true otherwise, with or without data.

**`createEditedReport`** edits the whole report, under the CF Create Rule:

```c
CFDictionaryRef (*createEditedReport)(CFDictionaryRef reportDict, const char *sidecarPath,
                                      KSCrashSidecarScope scope, void *context);
```

- `reportDict`: The report as stitched so far (toll-free bridged to NSDictionary). Owned by the caller, the callback must not release it.
- Returns: A +1 `CFDictionaryRef` with the (possibly modified) report, or `NULL` for a failure a later try could get past. For no-op returns (e.g. wrong scope), `CFRetain` the input and return it.
- An edited report whose `report.id`, `report.run_id` or `report.monitor_id` changed is refused: the walk keeps the report it passed in and logs the monitor's id.

A monitor with both slots has its `stitchData` placed first, so its edit sees the result. Both slots are called inside an `@try`, as is the placement, since an exception unwinding with the store's mutex held would leave it locked.

A failure (false, or `NULL`) during finalization aborts the write-back so the report can be retried on the next read, except on the hang-recovery path: there `closeHangRecord` deletes the hang report when `kscrs_finalizeReport` returns false, because its on-disk form carries a faked `SIGKILL` that only the recovered rewrite removes. On a read the report is not handed out: it stays on disk unchanged, and the Swift send reports it kept (`ReportReadError.stitchFailed`) and reads it again next send, for at most `maxStitchAttempts` reads (default 3). The store counts them in its index, `Reports/store-index.json` (report id to failed attempts, written under `g_mutex`, entries for reports that are gone dropped by `kscrs_reclaimAbandonedFiles`); the last read hands the report out without the failing monitors' data, and the entry stays at the limit so a send that keeps the report for another reason does not start its tries over. A read with no report id to count (`kscrs_readReportAtPath`) hands it out on the first failure.

The built-in stitchers that read one sidecar keep the `createEditedReport` contract through `ksstitch_stitchedReport` (`KSCrashStitch.{h,m}`): it holds the scope guard and the read verdicts in one place and hands the stitcher a mutable copy of the report to edit, and `ksstitch_object` finds or creates a section. The helper works in ARC `NSDictionary`, so each stitcher converts to the slot's CF ownership once, where it returns. A new built-in stitcher uses it rather than restating the contract. A stitcher that also does work in the final pass, which reads no sidecar, does that before calling the helper: Lifecycle adds `session_id` there (from the run's `.sessions` log, so a run whose sidecar is gone or corrupt still gets it), and Watchdog decides the cause of death of a report its run pass could not stitch.

A Swift monitor conforms to `ReportStitching` (`stitchData`) or `ReportEditing` (`editReport`), and the bridge fills the matching slot (see `swift-monitors.md`).

A `monitor_data` section is a JSON object: anything else fails typed delivery of the whole report. Data the typed `Report` model does not carry is not part of a delivered `Report`; `report.monitorData` and `error.monitorData` carry the monitor sections (decoded on demand via `monitorData(_:for:)`). The corpse monitor's scratch dump lives at `crash.error.corpse` and is moved to the report root as `corpse` by its final-pass stitch.

Run sidecars are stitched first, then per-report sidecars, so per-report data can override per-run data. Every pass runs in one fixed order (`kscrs_sortForStitching`): KSCrash's own stitchers first, in a fixed list in `KSCrashReportStoreC.m` (Lifecycle, Resource, System, UserInfo, Watchdog: Watchdog last, since its stitch can rewrite the report's type and must see every other built-in's data), then every plugin's `stitchData` in id order, then every plugin's `createEditedReport` in id order. A plugin registered under a built-in's id is still a plugin: the registry's kind decides. There is no priority; why is under "The stitch priority is removed" in `stitching.instructions.md`.

After both sidecar scopes, a **final pass** (`KSCrashSidecarScopeFinal`) calls every registered monitor that stitches once with a NULL `sidecarPath`, in the same fixed order: the last chance to modify a report before it is handed out, drawing on the report itself rather than a sidecar file (the corpse monitor overlays its embedded snapshot this way). Because every stitching monitor receives this call, implementations must add nothing for scopes they do not handle; guard on scope before touching `sidecarPath`. A failure in the final pass is taken as "nothing to add", not as a stitch error: there is no sidecar a retry could reread, and a plugin written to the older contract (a path on every call) fails exactly there.

This never runs inside a crash handler, so ObjC and heap allocation are safe here. It runs whenever a report is completed: when the store reads one for delivery, and when one is finalized during its own run.

It also runs **under the report store's mutex**, which is not recursive, so a stitch callback must not call back into the store (reading `reportCount`, deleting a report, reading another report): that deadlocks the calling thread, which at launch is the main thread. This applies to all three passes, not just the final one, but the final pass is where it is easiest to hit, since every stitching monitor receives it whether or not it wrote a sidecar.

### Configuration

The sidecars directories are configured via `KSCrashReportStoreCConfiguration.reportSidecarsPath` and `runSidecarsPath`. If left `NULL` (the default), they are automatically set to `Sidecars` and `RunSidecars` siblings of `reportsPath` during `kscrash_install` (the folder names are the exported `KSCRS_DEFAULT_*_FOLDER` constants the Swift `InstallConfiguration.locations` mirrors). The report store creates these directories at initialization. Orphaned run sidecar directories are removed by `kscrs_reclaimAbandonedFiles`, which the send flows run automatically (see `sessions.md`). Run-sidecar directories referenced by a report or summary are always kept; unreferenced directories are deleted only once older than `runSidecarRetentionSeconds` (default 30 days; zero or negative deletes on sight). The window exists because a crash extension's report can sit in the App Group container until the next app launch, and deleting the run's sidecars before it is ingested would make it unenrichable.

### Key Files

- `KSCrashMonitorContext.h`: `KSCrashReportSidecarPathProviderFunc`, `KSCrashSidecarRunPathProviderFunc` typedefs and `getReportSidecarPath`, `getRunSidecarPath` callback fields
- `KSCrashMonitorAPI.h`: the `stitchData` and `createEditedReport` slots on `KSCrashMonitorAPI`, and `KSCrashStitchPayload`
- `KSCrashMonitor.h/.c`: `kscm_setReportSidecarPathProvider()` and `kscm_setRunSidecarPathProvider()` to register path providers
- `KSCrashReportStoreC.m`: Internal sidecar path generation, cleanup, stitching, and orphan cleanup logic
- `KSCrashStitch.{h,m}`: The stitch contract the built-in stitchers share
- `KSCrashReportStoreC+Private.h`: `kscrs_getReportSidecarFilePathForReport()` and `kscrs_getRunSidecarFilePath()` exported for use by path providers
- `KSCrashCConfiguration.h`: `reportSidecarsPath` and `runSidecarsPath` fields on `KSCrashReportStoreCConfiguration`
- `KSCrashC.c`: Wires up the sidecar path provider callbacks during install

### Report Finalization

By default, sidecars are stitched into reports at next app launch when the report store reads them. Finalization stitches sidecars at runtime instead, so the report reflects current-session state rather than whatever state exists at next launch.

Finalization is triggered by passing `finalize=true` to `handleWithResult`. The handler writes the report and fires `didWriteReport` inside the event callback, then resumes suspended threads, frees the exception slot, and finally calls the separate `onFinalizeReport` callback which runs `kscrs_finalizeReport`. This ordering ensures finalization (ObjC/JSON/file I/O) never runs while threads are suspended.

Monitors that finalize: User (non-terminal reports, and every snapshot written with `KSCrash.shared.report`, profiles included), NSException (user-reported). Watchdog finalizes its own report in `closeHangRecord()` on the watchdog thread, once the hang has ended, so it passes `finalize=false`. Finalization is ignored for locally fatal reports (`kscexc_isLocallyFatal`). A remote-subject fatal report does not end this process, so it could finalize; a corpse capture does not ask to, and is stitched when the app's store reads it.

Finalization is not async-signal-safe, so it must only be used for non-fatal reports where the app continues running normally. Already-finalized reports are skipped on next-launch reads to avoid redundant stitching.
