//
//  KSCrashMonitor.h
//
//  Created by Karl Stenerud on 2012-02-12.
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

/** Keeps watch for crashes and informs via callback when one occurs.
 */

#ifndef HDR_KSCrashMonitor_h
#define HDR_KSCrashMonitor_h

#include <stdbool.h>

#include "KSCrashMonitorAPI.h"
#include "KSCrashMonitorContext.h"
#include "KSCrashNamespace.h"

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
#pragma mark - API -
// ============================================================================

/**
 * Installs every monitor that has been added: each one's onInstall is called, and the monitor
 * is running when that returns true. A monitor flagged KSCrashMonitorFlagDebuggerUnsafe is
 * left out while a debugger is attached. A monitor that could not start is left stopped, and
 * the rest go on.
 *
 * This fixes the monitors for the run: it runs once, and from its start no monitor is added.
 * A second call is refused, and asserts in debug.
 *
 * A plugin does not count toward the result. When monitors that count were added and none of
 * them started, the pass uninstalls whatever it did start, so it leaves nothing running.
 *
 * @return bool True if at least one monitor that counts is running. False if none is, or the
 *         call was refused.
 */
bool kscm_installMonitors(void);

/**
 * Tells every running monitor that all the monitors have been installed.
 *
 * Called after kscm_installMonitors and before the run context is set up. A monitor that
 * records current-run data the run context needs (e.g. boot time) does so here.
 */
void kscm_notifyAllMonitorsInstalled(void);

/**
 * Tells every running monitor that the run context is ready, so the previous run's data can
 * be read. Must only be called after the run context has been set up.
 */
void kscm_notifyRunContextReady(void);

/**
 * Removes every monitor, for an install that failed to take back what it registered.
 *
 * Refused, with an assert in debug, while any monitor is running: an install that failed has
 * none running, and monitors that are running stay for the run.
 */
void kscm_removeAllMonitors(void);

/**
 * Adds a plugin monitor to the system.
 *
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was successfully added, `false` if it was not.
 *
 * A monitor without an id, or with one already registered, is not added. Being added does
 * not install the monitor: kscm_installMonitors does that, and the monitor is running only
 * when its onInstall says so. The system holds that, and never asks the monitor for it.
 *
 * The install decides the monitors for the whole run: once kscm_installMonitors has been
 * called, an add is refused, and asserts in debug.
 */
bool kscm_addPluginMonitor(const KSCrashMonitorAPI *api);

/**
 * Adds a built-in monitor, one whose every callback is written to run inside a crash handler.
 * For the built-in monitor table only; everything else registers with kscm_addPluginMonitor.
 *
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was successfully added, `false` if it was not.
 */
bool kscm_addBuiltInMonitor(const KSCrashMonitorAPI *api);

/** Whether the monitor registered under `monitorId` is running.
 *
 * @param monitorId The monitor's id.
 * @return false when no monitor is registered under that id.
 */
bool kscm_isMonitorRunning(const char *monitorId);

/** Copy every registered monitor that stitches (stitchData or createEditedReport) into `buffer`, by value,
 * up to `capacity`. Drives the final stitch pass (KSCrashSidecarScopeFinal).
 *
 * @return The number of monitors copied.
 */
size_t kscm_copyStitchableMonitors(KSCrashStitchableMonitor *buffer, size_t capacity);

/** Copy the monitor registered under `monitorId` into `out`, by value, when it stitches.
 *
 * @param monitorId The monitor's id.
 * @param out Receives the copy.
 * @return false when no monitor is registered under that id, or it does not stitch.
 */
bool kscm_copyStitchableMonitor(const char *monitorId, KSCrashStitchableMonitor *out);

/**
 * Sets the callback for event capture allowing to capture the result of capturing the event.
 *
 * @param onEvent Callback function for events.
 *
 * Registers a callback to be invoked when an event occurs.
 */
void kscm_setEventCallbackWithResult(void (*onEvent)(struct KSCrash_MonitorContext *monitorContext,
                                                     KSCrash_ReportResult *result));

/** Sets the callback for finalizing non-fatal reports.
 *
 * Called after threads are resumed and the exception slot is freed.
 * Not async-signal-safe. Only called for non-fatal reports when
 * handleWithResult is invoked with finalize=true.
 */
void kscm_setFinalizeReportCallback(void (*onFinalize)(struct KSCrash_MonitorContext *monitorContext,
                                                       const KSCrash_ReportResult *result));

/**
 * Sets the callback for event capture.
 *
 * @param onEvent Callback function for events.
 *
 * Registers a callback to be invoked when an event occurs.
 */
void kscm_setEventCallback(void (*onEvent)(struct KSCrash_MonitorContext *monitorContext))
    __attribute__((deprecated("Use `kscm_setEventCallbackWithResult`")));

/**
 * Retrieves a monitor by its unique identifier.
 *
 * @param monitorId The unique identifier of the monitor to retrieve (e.g., "mach", "signal", "profile").
 * @return A pointer to the monitor's API, or NULL if no monitor with the given ID exists.
 */
const KSCrashMonitorAPI *kscm_getMonitor(const char *monitorId);

/**
 * Sets the callback used by monitors to obtain sidecar file paths for generic files.
 *
 * This must be called before monitors are activated. The callback is passed
 * to monitors via the exception handler callbacks struct.
 *
 * @param provider The callback function, or NULL to disable sidecar support.
 */
void kscm_setReportSidecarFilePathProvider(KSCrashReportSidecarFilePathProviderFunc provider);

/**
 * Sets the callback used by monitors to obtain sidecar file paths for report-specific files.
 *
 * This must be called before monitors are activated. The callback is passed
 * to monitors via the exception handler callbacks struct.
 *
 * @param provider The callback function, or NULL to disable sidecar support.
 */
void kscm_setReportSidecarPathProvider(KSCrashReportSidecarPathProviderFunc provider);

/**
 * Sets the callback used by monitors to obtain run-scoped sidecar file paths.
 *
 * Run sidecars are written once per process run and stitched into all reports from that run.
 * This must be called before monitors are activated.
 *
 * @param provider The callback function, or NULL to disable run sidecar support.
 */
void kscm_setRunSidecarPathProvider(KSCrashSidecarRunPathProviderFunc provider);

/**
 * Sets the callback used by monitors to obtain run-scoped sidecar file paths for a specific run ID.
 *
 * This allows monitors to read a previous run's sidecar. Does NOT create directories (read-only).
 * This must be called before monitors are activated.
 *
 * @param provider The callback function, or NULL to disable.
 */
void kscm_setRunSidecarPathForRunIDProvider(KSCrashSidecarRunPathForRunIDProviderFunc provider);

/**
 * Sets the callback used by monitors to obtain run-summary "summary sidecar" file paths.
 *
 * Summary sidecars attach to the run summary, not to crash reports.
 * This must be called before monitors are activated.
 *
 * @param provider The callback function, or NULL to disable.
 */
void kscm_setSummarySidecarPathProvider(KSCrashSummarySidecarPathProviderFunc provider);
/** Test seam: whether this process has handled a locally fatal exception. The flag never
 * clears in production (a crashed process does not keep running), and nothing in the library
 * reads it: a later event is handled the same whether it is set or not.
 */
bool kscm_testcode_isHandlingFatalException(void);

/** Test seam: clear that flag, and with it the count of reports in flight. The count is the one
 * later tests depend on: a test that notifies an event and never hands it to the handler leaves
 * it raised, and every later event that yields to a report in flight is then refused. Use this
 * rather than kscm_testcode_resetState, which also wipes the registered monitors and pipeline
 * callbacks.
 */
void kscm_testcode_clearHandlingFatalException(void);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashMonitor_h
