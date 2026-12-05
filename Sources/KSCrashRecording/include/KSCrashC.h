//
//  KSCrashC.h
//
//  Created by Karl Stenerud on 2012-01-28.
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

/* Primary C entry point into the crash reporting system.
 */

#ifndef HDR_KSCrashC_h
#define HDR_KSCrashC_h

#include <CoreFoundation/CFBase.h>
#include <stdbool.h>

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

#include "KSCrashCConfiguration.h"
#include "KSCrashError.h"
#include "KSCrashMonitorType.h"
#include "KSCrashNamespace.h"
#include "KSCrashReportStoreC.h"
#include "KSCrashReportWriter.h"
#include "KSCrashVersion.h"
#include "KSTerminationReason.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Install the crash reporter. This function initializes and configures the crash
 * reporter for the specified application, allowing it to monitor and record crashes.
 * Upon detecting a crash, the reporter will log detailed information and terminate
 * the application to prevent further damage or inconsistent state.
 *
 * @param installPath The directory where the crash reports and related data will be stored.
 *                    The specified directory must be writable, as it will contain log files,
 *                    crash data, and other diagnostic information. Install sets the data
 *                    protection of it and of the report store's directories to class D
 *                    (`NSFileProtectionNone`), so a crash in a launch before the first unlock
 *                    after a reboot can still be recorded, and everything later created in
 *                    them takes that class. Give KSCrash directories of its own.
 *
 * @param configuration A `KSCrashCConfiguration` struct containing various settings and options
 *                      for the crash reporter. This struct allows you to specify which types of crashes
 *                      to monitor, user-supplied metadata, memory introspection options,
 *                      and other advanced settings.
 *                      Each field in the configuration struct has default values, which can be overridden
 *                      to tailor the behavior of the crash reporter to your specific requirements.
 *
 * @return KSCrashInstallErrorCode indicating the result of the installation.
 *         0 if installation was successful, other values indicate specific errors.
 *         A failed install is final: it leaves no monitor installed, and every later
 *         install call returns the same error without trying again.
 *         kscrash_getInstallFailure says more about it.
 *
 * Example usage:
 * ```
 * KSCrashCConfiguration config = KSCrashCConfiguration_Default();
 * config.monitors = KSCrashMonitorTypeAll;
 * KSCrashInstallErrorCode result = kscrash_install("/path/to/install", &config);
 * if (result != 0) {
 *     // Handle installation error
 * }
 * ```
 *
 * @note This function must be called before any crashes occur to ensure that
 * the crash reporter is properly set up and able to capture the relevant information.
 *
 * @note Once installed, the crash reporter cannot be re-installed or modified
 * without restarting the application.
 */
KSCrashInstallErrorCode kscrash_install(const char *const installPath, KSCrashCConfiguration *configuration);

/** Why an install failed: the error, and what is known about it. */
typedef struct {
    /** What failed. */
    KSCrashInstallErrorCode code;

    /** The path the failure is about, or NULL when it is not about one. */
    const char *path;

    /** The errno of the system call that failed, or 0 when the failure is not a system call's. */
    int systemError;

    /** The id of the monitor the failure is about, or NULL when it is not about one. */
    const char *monitorID;

    /** How many install calls have returned this failure. The first is the call that failed.
     *  Every call after it returned the failure without trying again, so read right after an
     *  install call, anything above 1 says that call did not run. */
    int callCount;
} KSCrashInstallFailure;

/** Why the install failed.
 *
 * A failed install is final, so what failed never changes; only the count of calls that got
 * the failure grows. An install call refused because the process is already installed is not
 * a failed install.
 *
 * @param failure Receives the failure. Its strings stay valid for the process.
 *
 * @return false when no install call has failed, and `failure` is left as it was.
 */
bool kscrash_getInstallFailure(KSCrashInstallFailure *failure);

/** Report a custom, user defined exception.
 * This can be useful when dealing with scripting languages.
 *
 * If terminateProgram is true, all sentries will be uninstalled and the application will
 * terminate with an abort().
 *
 * @param name The exception name (for namespacing exception types).
 *
 * @param reason A description of why the exception occurred.
 *
 * @param language A unique language identifier.
 *
 * @param lineOfCode A copy of the offending line of code (NULL = ignore).
 *
 * @param stackTrace JSON encoded array containing stack trace information (one frame per array entry).
 *                   The frame structure can be anything you want, including bare strings.
 *
 * @param logAllThreads If true, suspend all threads and log their state. Note that this incurs a
 *                      performance penalty, so it's best to use only on fatal errors.
 *
 * @param terminateProgram If true, do not return from this function call. Terminate the program instead.
 */
void kscrash_reportUserException(const char *name, const char *reason, const char *language, const char *lineOfCode,
                                 const char *stackTrace, bool logAllThreads, bool terminateProgram);

#pragma mark-- Reporting --

/** Add a custom report to the store.
 *
 * @param report The report's contents: JSON in the standard KSCrash report
 *               shape. A report of any other shape is never delivered by the
 *               send.
 * @param reportLength The length of the report in bytes.
 *
 * @param reportIDOut Receives the report's id, NUL terminated, in a buffer of at
 *                    least KSID_SIZE bytes: the payload's own report.id when that
 *                    is a UUID, else one minted here and written into the payload.
 *
 * @return true when the report was stored.
 */
bool kscrash_addUserReport(const char *report, int reportLength, char *reportIDOut);

/** Outcome of kscrash_reportSnapshot and kscrash_reportIdentity. */
typedef enum {
    /** The completed report is in the store. */
    KSCrashReportOutcomeStored = 0,

    /** KSCrash is not installed, or is installed in a mode that captures nothing of its own. */
    KSCrashReportOutcomeNotInstalled,

    /** The writer's id or the error type is empty, the id is a built-in monitor's, or there is
     *  no completion. */
    KSCrashReportOutcomeInvalidArgument,

    /** The report pipeline refused the event: it was already handling as many as it can at once. */
    KSCrashReportOutcomeRefused,

    /** No report was stored: it could not be built, the completion stored nothing, or the
     *  store did not take it. */
    KSCrashReportOutcomeNotStored,
} KSCrashReportOutcome;

/** Parts of a snapshot of this process that a report's writer asks KSCrash not to capture. */
typedef CF_OPTIONS(unsigned int, KSCrashReportOmission) {
    /** Nothing is left out. */
    KSCrashReportOmissionNone = 0,

    /** The list of binary images loaded in this process. For a report whose own data already
     *  identifies every image it refers to. */
    KSCrashReportOmissionBinaryImages = 1 << 0,
} CF_SWIFT_NAME(ReportOmissions);

/** Write a report about this process that its caller completes.
 *
 * Runs the report pipeline for this process, as a non-fatal event that suspends nothing:
 * KSCrash builds the report, `complete` finishes it inside that event's handler pass, and the
 * report is stored, announced and finalized as any report of the pipeline is. Never ends the
 * process, and not async-signal-safe.
 *
 * @param writerID Who is writing the report (`report.monitor_id`).
 *
 * @param errorType The report's error type (`crash.error.type`).
 *
 * @param omitting Parts of the snapshot to leave out. They are never captured, so `complete`
 *                 does not receive them.
 *
 * @param complete Finishes the report. Called at most once, before this function returns.
 *
 * @param context Handed to `complete` unchanged.
 *
 * @return The outcome (see KSCrashReportOutcome).
 */
KSCrashReportOutcome kscrash_reportSnapshot(const char *writerID, const char *errorType, KSCrashReportOmission omitting,
                                            KSCrashReportCompletion complete, void *context);

/** Add a report to the store that its caller completes.
 *
 * Captures nothing of this process and raises no event: KSCrash builds a report that holds
 * only its identity, `complete` finishes it, and the result is added to the store and nothing
 * more. Never ends the process, and not async-signal-safe.
 *
 * @param writerID Who is writing the report (`report.monitor_id`).
 *
 * @param errorType The report's error type (`crash.error.type`).
 *
 * @param complete Finishes the report. Called at most once, before this function returns.
 *
 * @param context Handed to `complete` unchanged.
 *
 * @return The outcome (see KSCrashReportOutcome).
 */
KSCrashReportOutcome kscrash_reportIdentity(const char *writerID, const char *errorType,
                                            KSCrashReportCompletion complete, void *context);

/** The installed store's configuration (resolved paths and caps); NULL
 * fields before install. The pointer stays valid for the process.
 */
const KSCrashReportStoreCConfiguration *kscrash_getReportStoreConfiguration(void);

/** Whether kscrash_install has completed successfully. */
bool kscrash_isInstalled(void);

/** Whether this id belongs to one of the framework's built-in monitors, or is
 * otherwise reserved (the id the profiler writes its reports under).
 * A plugin must not use such an id: the id routes report sections,
 * sidecar directories and stitch callbacks.
 */
bool kscrash_isBuiltInMonitorID(const char *monitorID);

/** The reserved metadata key that carries the active user id. */
#define KSCRASH_USERID_KEY "com.kscrash.userid"

/** Why the previous run ended. Only valid after install. */
KSTerminationReason kscrash_getPreviousTerminationReason(void);

#ifdef __OBJC__
/** Report an NSException as if the NSException monitor had caught it. A
 *  no-op, with a log, unless that monitor is enabled.
 *
 *  When the exception carries no callStackReturnAddresses the stack is
 *  captured here, skipping the reporting machinery's own frames;
 *  extraSkipFrames additionally skips that many wrapper frames above this
 *  call, so a caller passing 0 is the top frame of the report.
 */
void kscrash_reportNSException(NSException *exception, bool logAllThreads, int extraSkipFrames);

/** Does nothing. Call immediately after a kscrash_report* call so the calling
 * frame survives optimization and stays in the captured stacktrace.
 */
void kscrash_thwartTailCallOptimisation(void);
#endif

/** Get the run ID for the current process.
 *
 * Returns a UUID string generated once during kscrash_install().
 * The returned buffer is read-only after install, so this is
 * async-signal-safe and can be called from crash handlers.
 *
 * @return A null-terminated UUID string (lowercase, 36 characters).
 *         The returned pointer is valid for the lifetime of the process.
 */
const char *kscrash_getRunID(void);

/** Get the resolved run summaries directory.
 *
 * @return The directory holding per-run `.run` and `.sessions` files, or NULL
 *         before kscrash_install(). Read-only after install; the returned
 *         pointer is valid for the lifetime of the process.
 */
const char *kscrash_getRunSummariesPath(void);

/** Get the resolved run sidecars directory.
 *
 * @return The directory holding per-run monitor sidecars, or NULL before
 *         kscrash_install(). Read-only after install; the returned pointer is
 *         valid for the lifetime of the process.
 */
const char *kscrash_getRunSidecarsPath(void);

/** Get the installed run summary retention cap.
 *
 * @return The maximum number of run summaries kept on disk; 0 or negative
 *         means run summaries are disabled.
 */
int kscrash_getMaxRunSummaryCount(void);
/** Load the run ID of a crashed process from its corpse.
 *
 * For a crash extension (iOS 27 CrashReporterExtension): scans the corpse's images
 * for the section that holds its run ID and copies it into this process's run ID, so a report
 * written here for that corpse is stamped with the crashed run's ID rather than this process's own.
 * Pass the corpse task port and the corpse's image load addresses (from the extension's binary image
 * list); the run ID lives in a known section the scan locates by name.
 *
 * @param corpse The corpse task port.
 * @param imageLoadAddresses The corpse's image load addresses.
 * @param imageCount The number of entries in @c imageLoadAddresses.
 * @return true if the run ID was found and loaded, false otherwise.
 */
bool kscrash_loadRunIDFromCorpse(task_t corpse, const uint64_t *imageLoadAddresses, uint32_t imageCount);

/** Clear the run ID.
 *
 * For a crash extension only, where the run ID is per-corpse state: a capture
 * clears it before calling kscrash_loadRunIDFromCorpse, so a corpse whose run ID cannot be
 * read produces a report with no run ID rather than one stamped with a previous corpse's.
 * Must not be called in a normal install, where the run ID is generated once and stays
 * read-only for async-signal-safety.
 */
void kscrash_clearRunID(void);

/** Install in extension (reporter-only) mode: this process writes reports about other
 * processes and detects no crashes of its own.
 *
 * For a crash extension (iOS 27 CrashReportExtension). The install
 * directory is the extension's OWN report area, typically inside an App Group container so
 * the app can read the reports from it later; it is not the app's install directory. This
 * initializes the report store and the report-writing pipeline and registers the given
 * plugin monitors, and nothing else: no crash handlers, no last-run-id chain, no run
 * summaries, no previous-run analysis, no console log, and no report pruning.
 *
 * @param installPath The extension's report directory (e.g. <app group container>/KSCrash).
 *        The app's store scans this area by the same layout when it ingests, so a
 *        mismatched path writes reports the app never finds. Its data protection is set to
 *        class D (`NSFileProtectionNone`), as for kscrash_install.
 * @param pluginAPIs Plugin monitors to register (e.g. the crash-report-extension monitor).
 *        May be NULL.
 * @param pluginCount The number of entries in @c pluginAPIs.
 * @return KSCrashInstallErrorNone on success. A failed install is final, as for kscrash_install.
 */
KSCrashInstallErrorCode kscrash_installForCorpseReporting(const char *const installPath, KSCrashMonitorAPI *pluginAPIs,
                                                          int pluginCount);

/** Get the run ID from the previous process run.
 *
 * Returns the UUID string that was saved during the previous call to
 * kscrash_install(). Used by the Lifecycle monitor to locate the previous
 * run's sidecar and determine crashedLastLaunch.
 *
 * @return A null-terminated UUID string, or an empty string if this is
 *         the first run or the previous ID could not be read.
 *         The returned pointer is valid for the lifetime of the process.
 */
const char *kscrash_getLastRunID(void);

/** Get the ID that identifies this app on this device.
 *
 * The same value as a report's `system.device_app_hash` and a run summary's
 * `device_id`. It describes the calling process, so a report about another
 * process gets its own from that process's run, never from here.
 *
 * @return A null-terminated string, or an empty string before kscrash_install().
 *         The returned pointer is valid for the lifetime of the process.
 */
const char *kscrash_getDeviceID(void);

/** Get the namespaced KSCrash name.
 *
 * Returns "KSCrash" by default, or "KSCrash<namespace>" when
 * KSCRASH_NAMESPACE is defined.
 *
 * @return A null-terminated string. The pointer is to static storage.
 */
const char *kscrash_namespaceIdentifier(void);

/** Get the namespaced KSCrash path under the Documents directory.
 *
 * Returns "<Documents>/KSCrash" (or "<Documents>/KSCrash<namespace>").
 * The path is computed once and cached for the lifetime of the process.
 *
 * @return A null-terminated path string, or NULL if the directory
 *         could not be resolved. The pointer is valid for the
 *         lifetime of the process.
 */
const char *kscrash_documentsPath(void);

/** Get the namespaced KSCrash path under the Application Support directory.
 *
 * Returns "<AppSupport>/KSCrash" (or "<AppSupport>/KSCrash<namespace>").
 * The path is computed once and cached for the lifetime of the process.
 *
 * @return A null-terminated path string, or NULL if the directory
 *         could not be resolved. The pointer is valid for the
 *         lifetime of the process.
 */
const char *kscrash_applicationSupportPath(void);

/** Get the namespaced KSCrash path under the Caches directory.
 *
 * Returns "<Caches>/KSCrash" (or "<Caches>/KSCrash<namespace>").
 * The path is computed once and cached for the lifetime of the process.
 *
 * @return A null-terminated path string, or NULL if the directory
 *         could not be resolved. The pointer is valid for the
 *         lifetime of the process.
 */
const char *kscrash_cachesPath(void);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashC_h
