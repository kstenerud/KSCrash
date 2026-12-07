//
//  KSCrashMonitorAPI.h
//
//  Created by Karl Stenerud on 2025-08-09.
//
//  Copyright (c) 2012 Karl Stenerud. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall remain in place
// in this source code.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
//

#ifndef HDR_KSCrashMonitorAPI_h
#define HDR_KSCrashMonitorAPI_h

#include <CoreFoundation/CFDictionary.h>
#include <stdbool.h>

#include "KSCrashMonitorContext.h"
#include "KSCrashNamespace.h"
#include "KSCrashReportWriter.h"

#ifdef __cplusplus
extern "C" {
#endif

/** The longest monitor id the framework compares against, including the NUL. */
#define KSCRASH_MONITOR_ID_MAX_LENGTH 64

/** Scope of a sidecar file being stitched into a report. */
typedef CF_CLOSED_ENUM(int, KSCrashSidecarScope) {
    /** Per-report sidecar: one file per report, stored in Sidecars/<monitorId>/<reportID>.ksscr */
    KSCrashSidecarScopeReport = 0,
    /** Per-run sidecar: one file per process run, stored in RunSidecars/<runID>/<monitorId>.ksscr */
    KSCrashSidecarScopeRun = 1,
    /** The final pass, after all sidecar stitching: every registered monitor implementing
     *  createStitchedReport is called once with a NULL sidecarPath, in (priority, id) order.
     *  The last chance to modify a report before it is handed out; a monitor draws on the
     *  report itself (e.g. its own embedded section), not a sidecar file. Monitors with
     *  nothing to add return the input retained, the same convention as an unhandled scope.
     */
    KSCrashSidecarScopeFinal = 2,
} CF_SWIFT_NAME(SidecarScope);

/** The built-in monitors' stitch layers (see KSCrashMonitorAPI.priority): one total order in one
 *  place, spaced by 10 so a new monitor can slot between layers. Watchdog must stay highest among
 *  the sidecar layers: its stitch can rewrite the report's type ("hang") and must see every other
 *  sidecar layer's data. Corpse sits above them all: in the final pass it replaces run-cached
 *  sidecar values with the at-death truth from a corpse report's embedded snapshot. A colliding
 *  value does not fail; it silently demotes the ordering to the monitor-id tie-break.
 */
enum {
    KSCrashStitchPriorityLifecycle = 10,
    KSCrashStitchPriorityResource = 20,
    KSCrashStitchPrioritySystem = 30,
    KSCrashStitchPriorityUserInfo = 40,
    KSCrashStitchPriorityWatchdog = 50,
    KSCrashStitchPriorityCorpse = 60,
};

/**
 * A monitor, as it describes itself to the system.
 *
 * The table is read once, when the monitor is added: a change made to it afterwards has no
 * effect. Only `monitorId` is required. A callback left NULL is one the monitor does not have.
 * Every callback receives the table's `context` as its last parameter.
 */
typedef struct KSCrashMonitorAPI {
    /** The monitor's unique id. It is the monitor's identity: every call that names a monitor
     *  names it by this, and its report data is filed under it. Required, not empty, and
     *  shorter than KSCRASH_MONITOR_ID_MAX_LENGTH. The string need not outlive the add. */
    const char *monitorId;

    /** What the monitor declares about itself. */
    KSCrashMonitorFlag flags;

    /** Passed as the last argument to every callback, for a monitor that keeps instance
     *  state. May be NULL. */
    void *context;

    /** Ordering hint for sidecar stitching. When several monitors' sidecars stitch into the same
     *  report, their createStitchedReport callbacks run in ascending priority order, so a
     *  higher-priority monitor is applied last and wins on any overlapping keys. Defaults to 0;
     *  ties break deterministically on monitor id. */
    int priority;

    /**
     * Called once, when the monitor is added, to hand it the callbacks it reports events
     * with. It comes before onInstall and never from inside a crash handler.
     *
     * Keep a copy of the struct. Start nothing here: starting is onInstall.
     * May be NULL for a monitor that needs none of the callbacks.
     *
     * @param callbacks The callbacks the monitor reports events with.
     * @param context The monitor's opaque context pointer.
     */
    void (*init)(KSCrash_ExceptionHandlerCallbacks *callbacks, void *context);

    /**
     * Called once, during install, to tell the monitor to start. From here on the system
     * wants it detecting.
     *
     * Do what the monitor needs to detect, and return whether it started. A monitor never
     * needs to ask whether it is running: it is, from a true return here until onUninstall.
     *
     * It runs on the app's launch path and never inside a crash handler. Do only what must
     * happen before the monitor can detect.
     *
     * May be NULL for a monitor with nothing to start, which then counts as running.
     *
     * @param context The monitor's opaque context pointer.
     *
     * @return true only when the monitor is fully started. false when it could not start,
     *         having undone anything it began: the system then counts it as not running, so
     *         its willHandleEvent, its notifications and its onUninstall are not called.
     */
    bool (*onInstall)(void *context);

    /**
     * Called when the system wants the monitor to stop reporting.
     *
     * Once it returns, the monitor raises no new events. An event it already started may
     * finish. Give back what onInstall set up, except where taking it out would cut off code
     * that depends on it: a handler that others are chained behind stays in place and passes
     * on what reaches it. Nothing is returned, because the monitor counts as stopped once
     * told.
     *
     * It is called outside a crash handler, and only after onInstall returned true. A monitor
     * declaring KSCrashMonitorFlagAsyncSafe is the exception: it is also called from inside a
     * crash handler while a fatal event is handled, so that it does not report the same crash
     * a second time. That call can arrive in any state (never started, running, or part way
     * through onInstall), so it must be async-signal-safe and correct in each.
     *
     * May be NULL.
     *
     * @param context The monitor's opaque context pointer.
     */
    void (*onUninstall)(void *context);

    /**
     * Called when an event is about to be handled, to give the monitor a last moment to bring
     * its recorded data up to date as of the event, or to add to the event's context.
     *
     * The event can be any monitor's, and it can still be dropped afterwards, so a call does
     * not mean a report is written. Only called while the monitor is running.
     *
     * It can be called from inside a crash handler with other threads suspended. It must be
     * async-signal-safe (no allocation, no locks, no Objective-C or Swift) and short, since
     * everything it does delays the report.
     *
     * Prefer a sidecar: record data as the app runs and add it to the report in
     * createStitchedReport. Use this only for a value that has to be read at the moment of
     * the event.
     *
     * May be NULL.
     *
     * @param eventContext The event about to be handled.
     * @param context The monitor's opaque context pointer.
     */
    void (*willHandleEvent)(KSCrash_MonitorContext *eventContext, void *context);

    /**
     * Called once, during install, after every monitor has been started and before the
     * system reads what the previous run left behind.
     *
     * What the system works out next compares this run with the last one, so this run's side
     * has to be recorded first. Record it here.
     *
     * It runs on the app's launch path, never inside a crash handler, and only for a monitor
     * that is running. May be NULL.
     *
     * @param context The monitor's opaque context pointer.
     */
    void (*notifyAllMonitorsInstalled)(void *context);

    /**
     * Called once, during install, when the system knows how the previous run ended.
     *
     * This is the moment to act on that. A monitor that reports something about the previous
     * run does it here.
     *
     * It runs on the app's launch path, never inside a crash handler, and only for a monitor
     * that is running. It is not called in an install that reads no previous run. May be NULL.
     *
     * @param context The monitor's opaque context pointer.
     */
    void (*notifyRunContextReady)(void *context);

    /**
     * Called while the system writes the report of an event this monitor raised, to let the
     * monitor add its own data to that report. It is not called for another monitor's event.
     *
     * Write through `writer`, and only what describes this event. The data lands under
     * `crash.error.monitor_data.<monitorId>`. Keep neither pointer after returning.
     *
     * It runs inside the handling of the event, where the monitor raised it. A monitor that
     * raises events from inside a crash handler is called there, and must be
     * async-signal-safe here.
     *
     * May be NULL, and the monitor then writes no section.
     *
     * @param eventContext The event whose report is being written.
     * @param writer The report writer to add JSON elements with.
     * @param context The monitor's opaque context pointer.
     */
    void (*writeInReportSection)(const KSCrash_MonitorContext *eventContext, const KSCrashReportWriter *writer,
                                 void *context);

    /**
     * Called when a report is being completed for delivery, to let the monitor merge in data
     * it recorded outside the report.
     *
     * It is called once for each sidecar this monitor has for the report, and once more in a
     * final pass with no sidecar, for a monitor that completes a report from the report
     * itself. Return the input retained for a scope the monitor does not handle.
     *
     * Take data only from `reportDict` and the sidecar. The report can be from an earlier
     * run, so nothing in this process's memory describes it.
     *
     * It is never called from inside a crash handler. It must not call into the report
     * store.
     *
     * Placement contract: a custom monitor puts its data in a
     * framework-owned namespace, under `monitor_data.<monitorID>` at the
     * report root (delivery-time data) or under
     * `crash.error.monitor_data.<monitorID>` (the crashing monitor's own
     * section). A section must be a JSON object; anything else fails typed
     * delivery of the whole report. Mutating standard report fields is
     * reserved for built-in monitors whose fields exist in the typed report
     * model; additions to arbitrary unmodeled fields elsewhere are not
     * preserved in delivered payloads.
     *
     * Follows the CF Create Rule: the caller owns the returned dictionary
     * and must release it (via CFRelease or __bridge_transfer to ARC).
     * The input reportDict is owned by the caller; the callback must not
     * release it.
     *
     * May be NULL, and the monitor then takes no part in stitching.
     *
     * @param reportDict The decoded report dictionary. Owned by the caller,
     *        the callback must not release it.
     * @param sidecarPath The full path to the sidecar file for this report;
     *        NULL in the final pass, which has no sidecar.
     * @param scope The sidecar's scope, or KSCrashSidecarScopeFinal for the final pass.
     * @param context The monitor's opaque context pointer.
     *
     * @return A +1 CFDictionaryRef with the report, changed or not, or NULL. NULL says the
     *         stitch failed in a way a later try could get past; the report is not
     *         completed this time. For a sidecar that is absent, or unreadable for good,
     *         return the report unchanged (retained) so it is delivered without this
     *         monitor's data. See KSCrashSidecarReadResult. In the final pass NULL means
     *         nothing to add.
     */
    CFDictionaryRef (*createStitchedReport)(CFDictionaryRef reportDict, const char *sidecarPath,
                                            KSCrashSidecarScope scope, void *context);
} KSCrashMonitorAPI;

/** A monitor taken out of the registry for a stitch walk: its table and the id it was
 *  registered under, so the walk never has to ask the monitor for it. */
typedef struct {
    KSCrashMonitorAPI api;
    char monitorId[KSCRASH_MONITOR_ID_MAX_LENGTH];
} KSCrashStitchableMonitor;

/** How a stitcher's read of its sidecar ended.
 *
 *  The split that matters is whether reading again could ever go better, and
 *  it decides what createStitchedReport hands back: the report unchanged, or
 *  NULL to be retried.
 */
typedef enum {
    KSCrashSidecarReadOK = 0,
    /** Absent, or bytes no later read could make sense of (wrong magic,
     *  a version this build does not know, a torn write). */
    KSCrashSidecarReadUnrecoverable,
    /** An environmental failure (I/O) that may not recur. */
    KSCrashSidecarReadFailure,
} KSCrashSidecarReadResult;

/** Whether a table can be added as a monitor: it has an id, and the id is one the system can
 *  hold whole.
 * @param api The table to check.
 * @return true when `monitorId` is set, is not empty, and is shorter than
 *         KSCRASH_MONITOR_ID_MAX_LENGTH.
 */
bool kscma_hasUsableId(const KSCrashMonitorAPI *api);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashMonitorAPI_h
