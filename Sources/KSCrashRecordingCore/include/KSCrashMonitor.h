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
 * Enable all added crash monitors.
 *
 * Enables all monitors that have been added to the system. However, not all
 * monitors may be activated due to certain conditions. Monitors that are
 * considered unsafe in a debugging environment or require specific safety
 * measures for asynchronous operations may not be activated.
 *
 * @return bool True if at least one monitor was successfully enabled, false if no monitors were enabled.
 */
bool kscm_enableMonitors(void);

/**
 * Notify all enabled monitors that monitors have been enabled.
 *
 * Called after enableMonitors but before RunContext init.  Monitors that
 * populate current-run sidecar data needed by RunContext (e.g. boot time)
 * should do so here.
 */
void kscm_notifyPostMonitorsEnabled(void);

/**
 * Notify all enabled monitors that the system is fully initialized.
 *
 * Monitors may use this callback to read previous-run analysis from RunContext.
 * Must only be called after RunContext has been initialized.
 */
void kscm_notifyPostSystemEnable(void);

/**
 * Disables all active crash monitors.
 *
 * Turns off all currently active monitors.
 */
void kscm_disableAllMonitors(void);

/**
 * Adds a plugin monitor to the system.
 *
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was successfully added, `false` if it was not.
 *
 * This function attempts to add a monitor to the system. Monitors with `NULL`
 * identifiers or identical identifiers to already added monitors are not
 * added to avoid issues and duplication. Even if a monitor is successfully
 * added, it does not guarantee that the monitor will be activated. Activation
 * depends on various factors, including the environment, debugger presence,
 * and async safety requirements.
 *
 * The system holds a plugin's enabled state, and never asks the plugin for it.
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

/** Set one registered monitor's enabled state, outside the bulk enable pass.
 *
 * Applies the same debugger policy as `kscm_enableMonitors`: while a debugger is attached, a
 * monitor flagged `KSCrashMonitorFlagDebuggerUnsafe` stays disabled. It skips the bulk pass's
 * any-monitor-active accounting, and does nothing for a monitor that is not registered.
 *
 * @param api The monitor's API, as registered.
 * @param isEnabled The state to set.
 */
void kscm_setMonitorEnabled(const KSCrashMonitorAPI *api, bool isEnabled);

/** Whether the monitor registered under `monitorId` is enabled.
 *
 * @param monitorId The monitor's id.
 * @return false when no monitor is registered under that id.
 */
bool kscm_isMonitorEnabledById(const char *monitorId);

/**
 * Removes a crash monitor from the system.
 *
 * @param api Pointer to the monitor's API.
 *
 * If the monitor is found, it is removed from the system.
 */
void kscm_removeMonitor(const KSCrashMonitorAPI *api);

/** Copy every registered monitor that implements createStitchedReport into `buffer`, by value,
 * up to `capacity`. Drives the final stitch pass (KSCrashSidecarScopeFinal).
 *
 * @return The number of monitors copied.
 */
size_t kscm_copyStitchableMonitors(KSCrashStitchableMonitor *buffer, size_t capacity);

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
