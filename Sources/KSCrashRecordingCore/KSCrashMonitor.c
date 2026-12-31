//
//  KSCrashMonitor.c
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

#include "KSCrashMonitor.h"

#include <inttypes.h>
#include <memory.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorHelper.h"
#include "KSCrashMonitorRegistry.h"
#include "KSDebug.h"
#include "KSID.h"
#include "KSSpinLock.h"
#include "KSString.h"
#include "KSSystemCapabilities.h"
#include "KSThread.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

// ============================================================================
#pragma mark - Globals -
// ============================================================================

#define ASYNC_SAFE_INDEX_MASK 1
#define ASYNC_SAFE_ITEM_COUNT (ASYNC_SAFE_INDEX_MASK + 1)
// 99.99999% sure we'll never exceed this.
#define MAX_SIMULTANEOUS_EXCEPTIONS 200

static struct {
    KSCrashMonitorAPIList monitors;

    atomic_bool crashedDuringExceptionHandling;
    atomic_bool isHandlingFatalException;

    KSCrash_MonitorContext asyncSafeContext[ASYNC_SAFE_ITEM_COUNT];
    atomic_int asyncSafeContextIndex;

    /**
     * Special context to use when we need to bail out and ignore the exception.
     * bailoutContext.requirements.exitImmediately MUST always be true.
     */
    KSCrash_MonitorContext exitImmediatelyContext;
    /** Returned to an event that yields rather than be written beside another report. */
    KSCrash_MonitorContext reportInFlightContext;

    _Atomic thread_t threadsHandlingExceptions[MAX_SIMULTANEOUS_EXCEPTIONS];
    /** The event each of those handlers is working on, so a recrash can rewrite the report
     * belonging to the handler that crashed rather than whichever was written last. Cleared
     * with the thread, which happens before a heap context is freed. */
    _Atomic(struct KSCrash_MonitorContext *) contextsHandlingExceptions[MAX_SIMULTANEOUS_EXCEPTIONS];
    atomic_int handlingExceptionIndex;

    /**
     * deprecated. We recommend users set `onExceptionEventWithResult` instead.
     */
    void (*onExceptionEvent)(struct KSCrash_MonitorContext *monitorContext);

    void (*onExceptionEventWithResult)(struct KSCrash_MonitorContext *monitorContext, KSCrash_ReportResult *result);

    /** Called after threads are resumed to finalize a non-fatal report. */
    void (*onFinalizeReport)(struct KSCrash_MonitorContext *monitorContext, const KSCrash_ReportResult *result);
} g_state;

static atomic_bool g_initialized;

// ============================================================================
#pragma mark - Internal -
// ============================================================================

static KSCrash_MonitorContext *asyncSafeContextAtIndex(int index)
{
    return &g_state.asyncSafeContext[((size_t)index) & ASYNC_SAFE_INDEX_MASK];
}

/** How many events are having their reports written right now.
 *
 * A counter rather than a lock, because the two tiers are not a mutual exclusion: an event
 * the app or the OS asked for always proceeds and so always counts itself in, whether or not
 * anyone else is writing. Only an event nobody asked for consults the count, and it does so
 * by claiming the count itself, which is why it compares-and-exchanges from zero rather than
 * reading and then incrementing.
 *
 * Atomics only: this is reached on crash paths, where nothing else is safe.
 */
static atomic_int g_reportsInFlight;

static void init(void)
{
    bool expectInitialized = false;
    if (!atomic_compare_exchange_strong(&g_initialized, &expectInitialized, true)) {
        return;
    }

    memset(&g_state, 0, sizeof(g_state));
    atomic_store(&g_reportsInFlight, 0);
    g_state.exitImmediatelyContext.requirements.shouldExitImmediately = true;
    g_state.reportInFlightContext.requirements.refusedReportInFlight = true;
}

/** The slot of the handler this event is a recrash of, or -1 when it is not one. */
static int handlerSlotAlreadyHandlingAnException(int maxCount, thread_t offendingThread, thread_t handlingThread)
{
    if (maxCount > MAX_SIMULTANEOUS_EXCEPTIONS) {
        maxCount = MAX_SIMULTANEOUS_EXCEPTIONS;
    }
    for (int i = 0; i < maxCount; i++) {
        thread_t handlerThread = atomic_load(&g_state.threadsHandlingExceptions[i]);
        if (handlerThread == MACH_PORT_NULL) {
            // Freed slot. Skipping it also keeps a MACH_PORT_NULL offendingThread (an event
            // where no thread of this process faulted) from matching it.
            continue;
        }
        if (handlerThread == handlingThread || handlerThread == offendingThread) {
            return i;
        }
    }
    return -1;
}

/** Count this event in, unless it would rather be dropped than share.
 *
 * false only for an event that declared `yieldsToReportInFlight` while another report is in
 * flight. Nothing ever waits here: a report write suspends every thread and unwinds every
 * stack, so any spin short enough for a crash path would expire long before the write
 * finished and the event would proceed anyway, having bought delay and no exclusion.
 */
static bool acquireReportWriteGate(KSCrash_ExceptionHandlingRequirements requirements)
{
    if (requirements.yieldsToReportInFlight) {
        int noneInFlight = 0;
        return atomic_compare_exchange_strong(&g_reportsInFlight, &noneInFlight, 1);
    }
    atomic_fetch_add(&g_reportsInFlight, 1);
    return true;
}

static void releaseReportWriteGate(void) { atomic_fetch_sub(&g_reportsInFlight, 1); }

static int beginHandlingException(thread_t handlerThread)
{
    int thisThreadHandlerIndex = g_state.handlingExceptionIndex++;
    if (thisThreadHandlerIndex < MAX_SIMULTANEOUS_EXCEPTIONS) {
        atomic_store(&g_state.threadsHandlingExceptions[thisThreadHandlerIndex], handlerThread);
    }
    return thisThreadHandlerIndex;
}

static void endHandlingException(int threadIndex)
{
    // Mirror the bounds check in beginHandlingException: an index past the array
    // was never stored into in the first place, so there's nothing to clear and
    // attempting it would write OOB.
    if (threadIndex >= 0 && threadIndex < MAX_SIMULTANEOUS_EXCEPTIONS) {
        // Context first: a recrash that reads the slot must never see a thread still
        // handling paired with an event that has gone.
        atomic_store(&g_state.contextsHandlingExceptions[threadIndex], NULL);
        atomic_store(&g_state.threadsHandlingExceptions[threadIndex], 0);
    }

    int expectedIndex = g_state.handlingExceptionIndex;
    if (expectedIndex == 0) {
        return;
    }

    // If the list has become empty (all simultaneously running
    // handlers have finished), reset the index back to 0.
    for (int i = 0; i < MAX_SIMULTANEOUS_EXCEPTIONS; i++) {
        if (atomic_load(&g_state.threadsHandlingExceptions[i]) != 0) {
            return;
        }
    }
    // If another thread got added while we were checking, this exchange will fail by
    // design. This is fine because all added threads will eventually perform this
    // same operation, and one of them will succeed.
    atomic_compare_exchange_strong(&g_state.handlingExceptionIndex, &expectedIndex, 0);
}

static KSCrash_MonitorContext *getNextMonitorContext(KSCrash_ExceptionHandlingRequirements requirements)
{
    KSCrash_MonitorContext *ctx = NULL;

    if (kscexc_requiresAsyncSafety(requirements)) {
        // Only fatal exception handlers can be initiated in an environment requiring async
        // safety, so only they will call `notify()` with `asyncSafety = true`.
        //
        // Therefore, only at most two such contexts can ever be simultaneously active
        // (crash and recrash), and they'll never be re-used because the app terminates
        // afterwards.
        //
        // If a third same-thread exception occurs, `notifyException()` calls `_exit(1)`.
        ctx = asyncSafeContextAtIndex(g_state.asyncSafeContextIndex++);
        ksid_generate(ctx->eventID);
    } else {
        // If we're not in an environment requiring async safety, allocate a context on
        // the heap, and then free it in handleException().
        ctx = (KSCrash_MonitorContext *)calloc(1, sizeof(*ctx));
        ksid_generate(ctx->eventID);
        ctx->isHeapAllocated = true;
    }
    // Every event writes to its own file unless its source points it elsewhere.
    ctx->reportDestination = kscrd_fileDestination(&ctx->reportFile);

    return ctx;
}

// ============================================================================
#pragma mark - API -
// ============================================================================

void kscm_setEventCallback(void (*onEvent)(struct KSCrash_MonitorContext *monitorContext))
{
    init();
    g_state.onExceptionEvent = onEvent;
}

void kscm_setEventCallbackWithResult(void (*onEvent)(struct KSCrash_MonitorContext *monitorContext,
                                                     KSCrash_ReportResult *result))
{
    init();
    g_state.onExceptionEventWithResult = onEvent;
}

void kscm_setFinalizeReportCallback(void (*onFinalize)(struct KSCrash_MonitorContext *monitorContext,
                                                       const KSCrash_ReportResult *result))
{
    init();
    g_state.onFinalizeReport = onFinalize;
}

bool kscm_installMonitors(void)
{
    init();
    return kscmr_installMonitors(&g_state.monitors);
}

void kscm_notifyAllMonitorsInstalled(void)
{
    init();
    kscmr_notifyAllMonitorsInstalled(&g_state.monitors);
}

void kscm_notifyRunContextReady(void)
{
    init();
    kscmr_notifyRunContextReady(&g_state.monitors);
}

void kscm_removeAllMonitors(void)
{
    init();
    kscmr_removeAllMonitors(&g_state.monitors);
}

static KSCrash_MonitorContext *notifyException(const mach_port_t offendingThread,
                                               const KSCrash_ExceptionHandlingRequirements initialRequirements)
{
    // This is the main decision point for all exception handling.
    //
    // If another exception occurs while we are already handling an exception, we need to decide what
    // to do based on whether the exception is fatal, what kinds of other exceptions are already in
    // progress, and whether there's already a handler running on this thread (i.e. our handler has crashed).
    //
    // | 1st exc | 2nd exc   | 3rd exc | same handler thread? | Procedure        |
    // | ------- | --------- | ------- | -------------------- | ---------------- |
    // | any     |           |         |                      | normal handling  |
    // | any     | any       |         | N                    | normal handling  |
    // | any     | non-fatal |         | Y                    | refused          |
    // | any     | fatal     |         | Y                    | recrash handling |
    // | any     | fatal     | fatal   | Y                    | exit             |
    //
    // Where:
    // - Normal handling means build a standard crash report.
    // - Refused means the event is turned away: code inside the pass raised it, nothing crashed.
    // - Recrash handling means build a minimal recrash report and be very cautious.
    // - Exit means `_exit(1)` immediately because we can't recover anymore.
    //
    // If we get another exception on the SAME thread, we're dealing with a recrash.
    // If we get YET ANOTHER exception on the same thread (the recrash handler has crashed),
    // we're stuck in a crash loop, so exit the app.
    //
    // Overlapping writes are a separate question from recrash, and the report-write gate
    // below answers it. Nothing waits: an event that declared `yieldsToReportInFlight` is
    // refused while a report is in flight, and every other event is written regardless. A
    // write suspends every thread and unwinds every stack, so any wait a crash path could
    // afford would expire long before it finished.

    // Note: This function needs to be quick to minimize the chances
    //       of a context switch before we (possibly) suspend threads.

    const thread_t thisThread = (thread_t)ksthread_self();
    // The offending thread marks a recrash only for an event that is this process crashing. A
    // non-fatal event is raised by healthy code, so the thread it names being inside a handler
    // is two reports overlapping and no handler crashing. The calling thread is matched
    // either way.
    const thread_t faultingThread = kscexc_isLocallyFatal(initialRequirements) ? offendingThread : MACH_PORT_NULL;

    // Admission for an event that would rather be dropped than share happens before a
    // handler slot is taken. A slot's index is only reclaimed once every slot is free, so
    // refusals arriving while another report is still open would march the index toward the
    // overload bail and eventually uninstall the monitors, which is a steep price for an
    // event we are choosing not to write. A recrash goes the long way round instead and is
    // handled below, since our own handler crashing is never optional. That test reads the
    // slots without taking one, so a slot appearing in the moment between it and the
    // refusal is missed; the event is then dropped rather than recorded as a recrash, which
    // is the same thing we were about to do to it anyway.
    if (initialRequirements.yieldsToReportInFlight &&
        handlerSlotAlreadyHandlingAnException(atomic_load(&g_state.handlingExceptionIndex), faultingThread,
                                              thisThread) < 0 &&
        atomic_load(&g_reportsInFlight) != 0) {
        return &g_state.reportInFlightContext;
    }

    const int thisThreadHandlerIndex = beginHandlingException(thisThread);

    // Our state from before this exception
    const bool wasCrashedDuringExceptionHandling = g_state.crashedDuringExceptionHandling;

    // Our state now
    KSCrash_ExceptionHandlingRequirements requirements = initialRequirements;
    const int recrashedHandlerSlot =
        handlerSlotAlreadyHandlingAnException(thisThreadHandlerIndex, faultingThread, thisThread);
    const bool isCrashedDuringExceptionHandling = recrashedHandlerSlot >= 0;

    if (thisThreadHandlerIndex > MAX_SIMULTANEOUS_EXCEPTIONS) {
        // This should never happen, but it is theoretically possible for tons of
        // threads to cause exceptions at the exact same time, flooding our handler.
        // Drop the exception and disable future crash handling to give at least some
        // of the in-progress exceptions a chance to be reported.
        kscmr_uninstallAsyncSafeMonitors(&g_state.monitors);
        return &g_state.exitImmediatelyContext;
    }

    if (isCrashedDuringExceptionHandling && !initialRequirements.isFatal) {
        // Code running inside a report pass on this thread (a report call's completion, a
        // monitor's section writer, the app's report callbacks) raised an event of its own. That
        // is not our handler crashing, and treating it as one would store a fatal report for a
        // crash that never happened and switch crash detection off for the run. Refuse it, with
        // whichever bail-out the event's own monitor reads, and give the slot straight back.
        endHandlingException(thisThreadHandlerIndex);
        return initialRequirements.yieldsToReportInFlight ? &g_state.reportInFlightContext
                                                          : &g_state.exitImmediatelyContext;
    }

    if (isCrashedDuringExceptionHandling && wasCrashedDuringExceptionHandling) {
        // Something went VERY wrong. We're stuck in a crash loop. Shut down immediately.
        // Note: We don't abort() here because that would trigger yet another exception!
        _exit(1);
    }

    if (isCrashedDuringExceptionHandling) {
        // This is a recrash, so be more conservative in our handling.
        requirements.crashedDuringExceptionHandling = true;
        requirements.asyncSafety = true;
        // Our own handler crashed. Nothing about that is optional, whatever the event
        // that triggered it had declared.
        requirements.yieldsToReportInFlight = false;
        requirements.shouldRecordAllThreads = false;
        requirements.isFatal = true;
        requirements.isCleanExit = false;
        // A recrash is this process's own handler crashing, no matter whose event
        // was being handled when it happened.
        requirements.isRemoteSubject = false;
    }
    // No fixed pause here for an incidental exception arriving while a fatal one is
    // handled. The report-write gate below covers it: such an event either steps aside or
    // is written regardless, decided on what it declared rather than on a guess at how long
    // the other handler needs.

    if (!acquireReportWriteGate(requirements)) {
        // A report is already being written and this event would rather be dropped than
        // written beside it. Give the handler slot straight back: unlike the meltdown bail
        // below, this happens routinely, and a slot leaked per refusal would fill the table.
        endHandlingException(thisThreadHandlerIndex);
        return &g_state.reportInFlightContext;
    }

    g_state.crashedDuringExceptionHandling |= isCrashedDuringExceptionHandling;
    g_state.isHandlingFatalException |= kscexc_isLocallyFatal(requirements);

    KSCrash_MonitorContext *ctx = getNextMonitorContext(requirements);
    ctx->threadHandlerIndex = thisThreadHandlerIndex;
    ctx->requirements = requirements;

    if (isCrashedDuringExceptionHandling) {
        // The report the crashed handler had got to, if it had got to one. Its context is
        // alive: that handler being mid-flight is what made this event a recrash.
        struct KSCrash_MonitorContext *interrupted =
            atomic_load(&g_state.contextsHandlingExceptions[recrashedHandlerSlot]);
        if (interrupted != NULL) {
            // A recrash rewrites the interrupted report in place, so that file is this
            // event's report too.
            strlcpy(ctx->writtenReportPath, interrupted->writtenReportPath, sizeof(ctx->writtenReportPath));
        }
    }
    if (thisThreadHandlerIndex < MAX_SIMULTANEOUS_EXCEPTIONS) {
        atomic_store(&g_state.contextsHandlingExceptions[thisThreadHandlerIndex], ctx);
    }

    if (ctx->requirements.shouldRecordAllThreads && !kscexc_isRemoteSubject(ctx->requirements)) {
        // Suspension freezes this process for a consistent thread walk. A remote subject's
        // threads are frozen in their own task, so shouldRecordAllThreads stays purely a
        // writer directive and this process keeps running (the capture path isn't async-safe).
        KSLOG_DEBUG("shouldRecordAllThreads, so suspending threads");
        ctx->suspendedThreads = NULL;
        ctx->suspendedThreadsCount = 0;
        ksmc_suspendEnvironment(&ctx->suspendedThreads, &ctx->suspendedThreadsCount);
        if (ctx->suspendedThreadsCount > 0) {
            ctx->requirements.asyncSafetyBecauseThreadsSuspended = true;
        }
    }

    return ctx;
}

static void handleException(struct KSCrash_MonitorContext *ctx, KSCrash_ReportResult *result, bool finalize)
{
    if (ctx == NULL) {
        // This should never happen.
        KSLOG_ERROR("ctx is NULL");
        return;
    }

    // Allow all monitors a chance to add contextual info to the event.
    // The monitors will decide what they can do based on ctx->requirements.
    kscmr_willHandleEvent(&g_state.monitors, ctx);

    KSCrash_ReportResult localResult = { 0 };
    if (g_state.onExceptionEventWithResult) {
        g_state.onExceptionEventWithResult(ctx, &localResult);
    } else if (g_state.onExceptionEvent) {
        g_state.onExceptionEvent(ctx);
    }
    if (result) {
        *result = localResult;
    }

    // Resume suspended threads before uninstalling monitors.
    // This must happen first because monitor cleanup (e.g., Watchdog dealloc)
    // may need to synchronize with threads that were suspended.
    ksmc_resumeEnvironment(&ctx->suspendedThreads, &ctx->suspendedThreadsCount);

    // If the exception is fatal, we need to uninstall ourselves so that
    // other installed crash handler libraries can run when we finish.
    // A remote subject's fatal event doesn't end this process, so its monitors stay armed.
    if (kscexc_isLocallyFatal(ctx->requirements)) {
        KSLOG_DEBUG("Exception is fatal. Restoring original handlers.");
        kscmr_uninstallAsyncSafeMonitors(&g_state.monitors);
    }

    endHandlingException(ctx->threadHandlerIndex);

    // Finalize after threads are resumed and the exception slot is freed,
    // since it involves ObjC/JSON/file I/O.
    if (finalize && !kscexc_isLocallyFatal(ctx->requirements) && localResult.reportId[0] != '\0' &&
        g_state.onFinalizeReport) {
        KSLOG_DEBUG("Finalizing non-fatal report %s", localResult.reportId);
        g_state.onFinalizeReport(ctx, &localResult);
    }

    // Only now is this report finished. Finalization stitches and rewrites it, so releasing
    // before that would let an event that yields see nothing in flight and start another
    // report while this one is still being written.
    // The shared bail slots never took the gate; a caller that ignored their flags and
    // handled one anyway must not release someone else's write.
    if (ctx != &g_state.exitImmediatelyContext && ctx != &g_state.reportInFlightContext) {
        releaseReportWriteGate();
    }

    if (ctx->isHeapAllocated) {
        free(ctx);
    }
}

static void handleException_Deprecated(struct KSCrash_MonitorContext *ctx) { handleException(ctx, NULL, false); }

static KSCrash_ExceptionHandlerCallbacks g_exceptionCallbacks = { .notify = notifyException,
                                                                  .handleWithResult = handleException,
                                                                  .handle = handleException_Deprecated };

bool kscm_addPluginMonitor(const KSCrashMonitorAPI *api)
{
    init();
    if (kscmr_addPluginMonitor(&g_state.monitors, api)) {
        if (api->init != NULL) {
            api->init(&g_exceptionCallbacks, api->context);
        }
        return true;
    }
    return false;
}

bool kscm_addBuiltInMonitor(const KSCrashMonitorAPI *api)
{
    init();
    if (kscmr_addBuiltInMonitor(&g_state.monitors, api)) {
        if (api->init != NULL) {
            api->init(&g_exceptionCallbacks, api->context);
        }
        return true;
    }
    return false;
}

bool kscm_isMonitorRunning(const char *monitorId)
{
    init();
    return kscmr_isMonitorRunning(&g_state.monitors, monitorId);
}

void kscm_fillMonitorContext(KSCrash_MonitorContext *monitorContext, const char *monitorId)
{
    if (monitorContext == NULL) {
        return;
    }
    // Runs inside crash handlers: a lookup that takes no lock and calls no monitor code, and no
    // init(), which a monitor raising an event has long since been through.
    const KSCrashMonitorAPI *registered = monitorId != NULL ? kscmr_getMonitor(&g_state.monitors, monitorId) : NULL;
    if (registered != NULL) {
        monitorContext->monitorId = registered->monitorId;
        monitorContext->monitorFlags = registered->flags;
    } else {
        monitorContext->monitorId = monitorId;
        monitorContext->monitorFlags = KSCrashMonitorFlagNone;
    }
}

const KSCrashMonitorAPI *kscm_getMonitor(const char *monitorId)
{
    init();
    return kscmr_getMonitor(&g_state.monitors, monitorId);
}

size_t kscm_copyStitchableMonitors(KSCrashStitchableMonitor *buffer, size_t capacity)
{
    init();
    return kscmr_copyStitchableMonitors(&g_state.monitors, buffer, capacity);
}

bool kscm_copyStitchableMonitor(const char *monitorId, KSCrashStitchableMonitor *out)
{
    init();
    return kscmr_copyStitchableMonitor(&g_state.monitors, monitorId, out);
}

void kscm_setReportSidecarFilePathProvider(KSCrashReportSidecarFilePathProviderFunc provider)
{
    init();
    g_exceptionCallbacks.getReportSidecarFilePath = provider;
}

void kscm_setReportSidecarPathProvider(KSCrashReportSidecarPathProviderFunc provider)
{
    init();
    g_exceptionCallbacks.getReportSidecarPath = provider;
}

void kscm_setRunSidecarPathProvider(KSCrashSidecarRunPathProviderFunc provider)
{
    init();
    g_exceptionCallbacks.getRunSidecarPath = provider;
}

void kscm_setRunSidecarPathForRunIDProvider(KSCrashSidecarRunPathForRunIDProviderFunc provider)
{
    init();
    g_exceptionCallbacks.getRunSidecarPathForRunID = provider;
}

void kscm_setSummarySidecarPathProvider(KSCrashSummarySidecarPathProviderFunc provider)
{
    init();
    g_exceptionCallbacks.getSummarySidecarPath = provider;
}

// ============================================================================
#pragma mark - Testing API -
// ============================================================================

// The install fixes the monitors for the run, so nothing outside a test changes them once they
// are installed. A test does, to try one monitor on its own or to add its monitor to a process
// another suite installed; these five are how.

__attribute__((unused))  // For tests. Declared as extern in MonitorTestControl
bool kscm_testcode_addPluginMonitor(const KSCrashMonitorAPI *api)
{
    init();
    bool wasFixed = atomic_exchange(&g_state.monitors.isFixed, false);
    bool isAdded = kscm_addPluginMonitor(api);
    atomic_store(&g_state.monitors.isFixed, wasFixed);
    return isAdded;
}

__attribute__((unused))  // For tests. Declared as extern in MonitorTestControl
void kscm_testcode_removeMonitor(const char *monitorId)
{
    init();
    kscmr_removeMonitor(&g_state.monitors, monitorId);
}

__attribute__((unused))  // For tests. Declared as extern in MonitorTestControl
void kscm_testcode_installMonitor(const char *monitorId)
{
    init();
    kscmr_installMonitor(&g_state.monitors, monitorId);
}

__attribute__((unused))  // For tests. Declared as extern in MonitorTestControl
void kscm_testcode_uninstallMonitor(const char *monitorId)
{
    init();
    kscmr_uninstallMonitor(&g_state.monitors, monitorId);
}

__attribute__((unused))  // For tests. Declared as extern in MonitorTestControl
void kscm_testcode_uninstallAllMonitors(void)
{
    init();
    kscmr_uninstallAllMonitors(&g_state.monitors);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscm_testcode_resetState(void)
{
    g_initialized = false;
    memset(&g_state, 0, sizeof(g_state));
    atomic_store(&g_reportsInFlight, 0);
}

/** Everything a suite that resets the core must hand back: the registry and
 *  callbacks, plus which registered monitors were running at the time.
 */
struct KSCrashMonitorSavedState {
    __typeof__(g_state) state;
    KSCrash_ExceptionHandlerCallbacks exceptionCallbacks;
    bool initialized;
    bool running[KSCRASH_MONITOR_API_COUNT];
};

__attribute__((unused))  // For tests. Declared as extern in TestCase
struct KSCrashMonitorSavedState *
kscm_testcode_saveState(void)
{
    struct KSCrashMonitorSavedState *saved = calloc(1, sizeof(*saved));
    // Byte copies: g_state holds atomics, and nothing runs concurrently in a test process.
    memcpy(&saved->state, &g_state, sizeof(g_state));
    saved->exceptionCallbacks = g_exceptionCallbacks;
    saved->initialized = g_initialized;
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        const KSCrashMonitorEntry *entry = &g_state.monitors.entries[i];
        saved->running[i] =
            entry->state == KSCrashMonitorEntryLive && kscmr_isMonitorRunning(&g_state.monitors, entry->monitorId);
    }
    // The suite runs against a quiet core: whatever is live stays uninstalled until restore.
    kscmr_uninstallAllMonitors(&g_state.monitors);
    return saved;
}

/** Puts back what kscm_testcode_saveState captured and frees it. The monitors the
 *  suite registered are uninstalled first; the saved ones that were running are installed
 *  again.
 */
__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved)
{
    kscmr_uninstallAllMonitors(&g_state.monitors);
    memcpy(&g_state, &saved->state, sizeof(g_state));
    g_exceptionCallbacks = saved->exceptionCallbacks;
    g_initialized = saved->initialized;
    // The copy was taken before the save uninstalled everything, so it holds each monitor as
    // running while the monitor itself was told to stop. Start them from stopped, so the loop
    // below installs them again.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        atomic_store(&g_state.monitors.entries[i].isRunning, false);
    }
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        const KSCrashMonitorEntry *entry = &g_state.monitors.entries[i];
        const KSCrashMonitorAPI *api = &entry->api;
        if (saved->running[i] && entry->state == KSCrashMonitorEntryLive) {
            // Re-init first: the suite may have re-inited the monitor with its own callbacks.
            if (api->init != NULL) {
                api->init(&g_exceptionCallbacks, api->context);
            }
            kscmr_installMonitor(&g_state.monitors, entry->monitorId);
        }
    }
    free(saved);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
bool kscm_testcode_isHandlingFatalException(void)
{
    return g_state.isHandlingFatalException;
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
// Clears the fatal flag and the in-flight count, and nothing else. kscm_testcode_resetState is
// the wrong tool for that, since it wipes the registered monitors and callbacks along with them.
void kscm_testcode_clearHandlingFatalException(void)
{
    // Nothing in the library reads this flag, so leaving it set refuses no event.
    g_state.isHandlingFatalException = false;
    // The in-flight count is the process-global state a test can leave set that matters, by
    // notifying an event it never hands to the handler. Left standing it outlives the
    // suite and every later yielding event is refused, which would look like a dead
    // monitor rather than a dirty fixture.
    atomic_store(&g_reportsInFlight, 0);
}
