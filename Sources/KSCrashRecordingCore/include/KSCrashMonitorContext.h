//
//  KSCrashMonitorContext.h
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

#ifndef HDR_KSCrashMonitorContext_h
#define HDR_KSCrashMonitorContext_h

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "KSCrashExceptionHandlingRequirements.h"
#include "KSCrashMonitorFlag.h"
#include "KSCrashNamespace.h"
#include "KSCrashReportDestination.h"
#include "KSDynamicLinker.h"
#include "KSID.h"
#include "KSMachineContext.h"

#ifdef __cplusplus
extern "C" {
#endif

/** Completes a report the pipeline has built, before the pipeline stores it.
 *
 * Runs inside the event's handler pass and lives by that pass's rules: a crash in it is a
 * crash in the handler, and it must not raise another event.
 *
 * @param report The report as built: JSON, not NUL terminated.
 *
 * @param reportLength Its length in bytes.
 *
 * @param completed Takes the report to store. Open it and write the report whole; the
 *                  pipeline closes it.
 *
 * @param context The `completeReportContext` set beside the function.
 *
 * @return false to store no report.
 */
typedef bool (*KSCrashReportCompletion)(const char *report, size_t reportLength,
                                        const KSCrashReportDestination *completed, void *context);

/**
 * The monitor context is a clearing house for all information that might be recorded into a crash report.
 * Monitors will each be given a chance to add information to this struct before the crash report is generated.
 */
typedef struct KSCrash_MonitorContext {
    /** If true, this context is on the heap and must be freed. */
    bool isHeapAllocated;

    /** Which thread in the thread handler list is handling this exception. */
    int threadHandlerIndex;

    /** The current requirements for handling this exception. */
    KSCrash_ExceptionHandlingRequirements requirements;

    /** Unique identifier for this event. */
    char eventID[40];

    /** The list of threads that are currently suspended. */
    thread_act_array_t suspendedThreads;
    mach_msg_type_number_t suspendedThreadsCount;

    /** If true, the registers contain valid information about the crash. */
    bool registersAreValid;

    /** The machine context that generated the event. */
    struct KSMachineContext *offendingMachineContext;

    /** Address that caused the fault. */
    uintptr_t faultAddress;

    /** Name of the monitor that captured the crash.
     * This determines which other fields are valid. */
    const char *monitorId;

    /** Flags of the monitor that fired exception processing */
    KSCrashMonitorFlag monitorFlags;

    /** The name of the exception that caused the crash, if any. */
    const char *exceptionName;

    /** Short description of why the crash occurred. */
    const char *crashReason;

    /** The stack cursor for the trace leading up to the crash.
     *  Note: Actual type is KSStackCursor*
     */
    void *stackCursor;

    /** The stack cursor for the exception backtrace (e.g., from NSException.callStackReturnAddresses
     *  or __cxa_throw). Written to last_exception_backtrace in the report.
     *  When set, stackCursor should contain the handler's actual call stack instead.
     *  Note: Actual type is KSStackCursor*
     */
    void *exceptionStackCursor;

    /** If true, don't output binary images.
     *  This can be useful in cases where we have no stack.
     */
    bool omitBinaryImages;

    /** When set, the binary images section is written from this list instead of the live
     *  process's own images. A report about another task (e.g. a corpse) must list that
     *  task's images: this process's images say nothing about the subject, and symbolication
     *  resolves frames against this section.
     *  The array and everything it points to must remain valid until handling completes.
     */
    const KSBinaryImage *providedBinaryImages;
    int providedBinaryImageCount;

    /** When set, written as the report's process_name. A report about a remote subject
     *  (e.g. a corpse) must name the subject process, not the reporting one, so the
     *  reporter sets this from what it knows about the subject. NULL omits the field.
     *  Must remain valid until handling completes.
     */
    const char *processName;

    /** When set, the report writer emits this as crash.error.type instead of the monitor id.
     *  For plugin monitors whose events are standard exceptions (a corpse capture's mach
     *  exception); the monitor's own report section still writes under the monitor id.
     *  Must remain valid until handling completes.
     */
    const char *errorTypeOverride;

    /** Who wrote the report, for a report written through the report call rather than raised by a
     *  monitor. The report carries it as its monitor id, and its error section holds only its type:
     *  no monitor writes a section into it, whatever monitor shares the id. NULL for an event a
     *  monitor raised. Must remain valid until handling completes.
     */
    const char *reportWriterId;

    /** Context available to you in monitor API context.
     */
    void *callbackContext;

    struct {
        /**
         * If available, this will be the termination reason code.
         * For now, only 0x8badf00d is available for watchdog timeouts.
         */
        uint32_t code;

    } exitReason;

    struct {
        /** The mach exception type. */
        int type;

        /** The mach exception code. */
        int64_t code;

        /** The mach exception subcode. */
        int64_t subcode;
    } mach;

    struct {
        /** The exception name. */
        const char *name;

        /** The exception userInfo. */
        const char *userInfo;
    } NSException;

    struct {
        /** The exception name. */
        const char *name;

    } CPPException;

    struct {
        /** User context information. */
        const void *userContext;
        int signum;
        int sigcode;
    } signal;

    struct {
        /** The exception name. */
        const char *name;

        /** The language the exception occured in. */
        const char *language;

        /** The line of code where the exception occurred. Can be NULL. */
        const char *lineOfCode;

        /** The user-supplied JSON encoded stack trace. */
        const char *customStackTrace;
    } userException;

    /* Misc system information.
     * All system fields (device, OS, bundle, CPU, memory, storage, boot time, etc.)
     * are now in the system monitor's mmap'd run sidecar and stitched at delivery time.
     * Other monitors (BootTime, DiscSpace) write their data into the sidecar via
     * notifyPostSystemEnable.
     */

    struct {
        /** Address of the last deallocated exception. */
        uintptr_t address;

        /** Name of the last deallocated exception. */
        const char *name;

        /** Reason field from the last deallocated exception. */
        const char *reason;
    } ZombieException;

    /** Full path to the console log, if any. */
    const char *consoleLogPath;

    /** Where this event's report is written: this event's file or this event's memory.
     *
     * Never empty. The pipeline hands every event out writing to its file, `reportFile`. An
     * event's source points this at `reportMemory` to have the report built in memory and
     * completed (`completeReport`) before it reaches the disk.
     */
    KSCrashReportDestination reportDestination;

    /** This event's file. A file with no path gets its place in the store; a source sets a
     * path to keep the report out of the store, in a file of its own.
     */
    KSCrashReportFile reportFile;

    /** This event's memory: what the report is built in when `reportDestination` is memory.
     * The pipeline frees it.
     */
    KSCrashReportMemory reportMemory;

    /** Completes a report built in `reportMemory` and writes the result to the event's file.
     *
     * Set together with a memory destination. A completion is not async-signal-safe, so an
     * event that needs async safety and sets one gets no report.
     */
    KSCrashReportCompletion completeReport;

    /** Handed to `completeReport` unchanged. */
    void *completeReportContext;

    /** The file this event's report is written to, empty until there is one.
     *
     * Per event rather than process-wide: when two reports are written at once, a single
     * record of "the last report" names whichever finished most recently, and a recrash
     * rewriting that file would destroy a report belonging to another handler entirely.
     *
     * A recrash has this filled in before it writes, with the report the crashed handler
     * was part way through, because rewriting that file is exactly what a recrash does.
     * It is copied in rather than pointed at: a pointer into the other handler's context
     * would be read across the whole recrash write while that context could in principle
     * be freed underneath it.
     */
    char writtenReportPath[PATH_MAX];

} KSCrash_MonitorContext;

typedef struct KSCrash_ReportResult {
    /** The report's id (its UUID text), empty when no report was written. */
    char reportId[KSID_SIZE];

    /** the path on disk of this report */
    char path[PATH_MAX];

    /** No report was written because the app chose not to write one. */
    bool skipped;
} KSCrash_ReportResult;

/**
 * Function type for obtaining a sidecar file path with a custom name and extension.
 *
 * @param monitorId The calling monitor's unique identifier.
 * @param name The filename (without extension).
 * @param extension The file extension (without dot).
 * @param pathBuffer Buffer to receive the sidecar file path.
 * @param pathBufferLength The size of pathBuffer in bytes.
 * @return true if the path was successfully written, false on failure.
 */
typedef bool (*KSCrashReportSidecarFilePathProviderFunc)(const char *monitorId, const char *name, const char *extension,
                                                         char *pathBuffer, size_t pathBufferLength);

/**
 * Function type for obtaining a sidecar file path for a given monitor and report.
 *
 * @param monitorId The calling monitor's unique identifier.
 * @param reportID The report ID to associate the sidecar with.
 * @param pathBuffer Buffer to receive the sidecar file path.
 * @param pathBufferLength The size of pathBuffer in bytes.
 * @return true if the path was successfully written, false on failure.
 */
typedef bool (*KSCrashReportSidecarPathProviderFunc)(const char *monitorId, const char *reportID, char *pathBuffer,
                                                     size_t pathBufferLength);

/**
 * Function type for obtaining a run-scoped sidecar file path.
 *
 * Run sidecars are written once per process run and stitched into all reports from that run.
 * Layout: <runSidecarsPath>/<runID>/<monitorId>.ksscr
 *
 * @param monitorId The calling monitor's unique identifier.
 * @param pathBuffer Buffer to receive the sidecar file path.
 * @param pathBufferLength The size of pathBuffer in bytes.
 * @return true if the path was successfully written, false on failure.
 */
typedef bool (*KSCrashSidecarRunPathProviderFunc)(const char *monitorId, char *pathBuffer, size_t pathBufferLength);

/**
 * Function type for obtaining a run-scoped sidecar file path for a specific run ID.
 *
 * Same layout as KSCrashSidecarRunPathProviderFunc but takes an explicit run ID
 * instead of using the current process run. Does NOT create directories (read-only).
 *
 * @param monitorId The calling monitor's unique identifier.
 * @param runID The run ID to look up.
 * @param pathBuffer Buffer to receive the sidecar file path.
 * @param pathBufferLength The size of pathBuffer in bytes.
 * @return true if the path was successfully written, false on failure.
 */
typedef bool (*KSCrashSidecarRunPathForRunIDProviderFunc)(const char *monitorId, const char *runID, char *pathBuffer,
                                                          size_t pathBufferLength);

/**
 * Function type for obtaining a run-summary "summary sidecar" file path.
 *
 * Summary sidecars attach to the run summary, not to crash reports.
 * Layout: <runSummariesPath>/<runID>.<extension>. Creates the directory if
 * needed. Returns false when run-summary persistence is disabled.
 *
 * @param runID The run the file belongs to (its own filename key).
 * @param extension The file extension without a dot, e.g. "sessions".
 * @param pathBuffer Buffer to receive the file path.
 * @param pathBufferLength The size of pathBuffer in bytes.
 * @return true if the path was successfully written, false on failure.
 */
typedef bool (*KSCrashSummarySidecarPathProviderFunc)(const char *runID, const char *extension, char *pathBuffer,
                                                      size_t pathBufferLength);

/**
 * Callbacks to be used by monitors.
 * In general, exception handling will follow a similar process:
 * - Do the minimum amount of work necessary to call the notify callback.
 * - Call `notify()` to inform of the exception, circumstances, and recommendations.
 * - Fill in the returned monitor context.
 * - Call `handle()` to handle the exception.
 * - Do any necessary cleanup and exception forwarding.
 */
typedef struct {
    /**
     * Notify that an exception has occurred. This function will prepare the system for handling the exception, and make
     * some decisions based on your recommendations and the current system state.
     *
     * This should be called as early as possible in the exception handling process because it will stop all other
     * threads if you've requested to record threads - and stopping threads early minimizes the chances of a context
     * switch causing other threads to run some more before you've had a chance to record them.
     *
     * Also note that requesting thread recording will change the environment into one requiring async-safety. So make
     * sure anything async-unsafe you need is done BEFORE calling this function with `shouldRecordThreads` set!
     * (Exception: with `requirements.isRemoteSubject` set, no threads of this process are ever suspended and no
     * async-safety requirement is introduced; the subject's threads are frozen in their own task.)
     *
     * After calling this function, you should fill out any pertinent information in the returned context, and then call
     * handleWithResult().
     *
     * @param offendingThread The thread of THIS process that faulted, or MACH_PORT_NULL when none did. For an
     *        event that is fatal to this process, it is checked against the threads currently inside
     *        exception handlers, to recognize a handler that crashed and a fault delivered twice. So never
     *        pass such an event a thread it only observes (one being sampled or watched): if that thread is
     *        writing a report of its own at the time, the event is handled as a crash of that thread's
     *        handler. A non-fatal event is no fault, and the thread it names is not checked. The calling
     *        thread is registered for recrash protection either way.
     * @param requirements Requirements and information about how this exception should be handled.
     * @return a monitor context to be filled out and passed to `handleWithResult()`.
     */
    KSCrash_MonitorContext *(*notify)(thread_t offendingThread, KSCrash_ExceptionHandlingRequirements requirements);

    /**
     * Handle the exception. This function will collect any pertinent information into the context and then pass the
     * context on to the event recorder.
     *
     * WARNING: When this function returns, the context will point to invalid memory! DO NOT USE IT ANYMORE!
     *
     * You should call this function last in your handler, right before passing the exception on to the next system
     * handler.
     *
     * @param context The monitor context that was returned by `notify()`
     * @param result Contains the result of handling the exception.
     * @param finalize If true, finalize the report immediately by stitching
     *        in sidecar data. Use this for non-fatal reports where the app
     *        continues running. Not async-signal-safe. Ignored when the
     *        event is locally fatal (isFatal set without isRemoteSubject)
     *        or when the event's file has a path of its own.
     */
    void (*handleWithResult)(KSCrash_MonitorContext *context, KSCrash_ReportResult *result, bool finalize);

    /** Deprecated: Use `handleWithResult` instead. */
    void (*handle)(KSCrash_MonitorContext *context);

    /** Get a sidecar file path with custom name and extension. */
    KSCrashReportSidecarFilePathProviderFunc getReportSidecarFilePath;

    /** Get a sidecar file path for storing auxiliary monitor data alongside a report. */
    KSCrashReportSidecarPathProviderFunc getReportSidecarPath;

    /** Get a run-scoped sidecar file path for storing data shared across all reports in a run. */
    KSCrashSidecarRunPathProviderFunc getRunSidecarPath;

    /** Get a run-scoped sidecar file path for a specific (e.g. previous) run ID. Read-only — no directory creation. */
    KSCrashSidecarRunPathForRunIDProviderFunc getRunSidecarPathForRunID;

    /** Get a run-summary "summary sidecar" file path (attaches to the run summary, not a report). */
    KSCrashSummarySidecarPathProviderFunc getSummarySidecarPath;
} KSCrash_ExceptionHandlerCallbacks;

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashMonitorContext_h
