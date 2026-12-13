//
//  KSCrashMonitor_User.c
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

#include "KSCrashMonitor_User.h"

#include "KSCompilerDefines.h"
#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorHelper.h"
#include "KSID.h"
#include "KSStackCursor_SelfThread.h"
#include "KSThread.h"

// #define KSLogger_LocalLevel TRACE
#include <mach/exception_types.h>
#include <memory.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>

#include "KSLogger.h"

/** Context to fill with crash information. */

/** The app calls the report functions whenever it likes, so they check this themselves. */
static atomic_bool g_isRunning = false;

static KSCrash_ExceptionHandlerCallbacks g_callbacks;

/** How a terminating report ends the process. Only a test puts anything else here. */
static void (*g_exit)(int code, bool requiresAsyncSafety) = kscm_exit;

/** Replaces how a terminating user report ends the process, so a test can see how the report
 *  would have exited and keep running.
 *
 * @param exitFunction Called where the report would have ended the process, with the exit code
 *                     and whether the report needs the async-safe `_exit`. NULL puts the real
 *                     exit back.
 */
__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscm_user_testcode_setExitFunction(void (*exitFunction)(int code, bool requiresAsyncSafety))
{
    g_exit = exitFunction != NULL ? exitFunction : kscm_exit;
}

void kscm_reportUserException(const char *name, const char *reason, const char *language, const char *lineOfCode,
                              const char *stackTrace, bool logAllThreads,
                              bool terminateProgram) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    if (!g_isRunning) {
        KSLOG_WARN("User-reported exception monitor is not installed. Exception has not been recorded.");
        return;
    }

    thread_t thisThread = (thread_t)ksthread_self();
    KSCrash_MonitorContext *ctx = g_callbacks.notify(
        thisThread, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = false,
                                                              .isFatal = terminateProgram,
                                                              .isCleanExit = false,
                                                              .shouldRecordAllThreads = logAllThreads,
                                                              .shouldWriteReport = true });
    // Read now: handling the event frees a heap context, so nothing below the handle call may
    // read ctx. Only the event's own async safety decides the exit. The other reason for it,
    // threads suspended to record them all, is over by then: the handler resumes them before it
    // returns.
    const bool exitRequiresAsyncSafety = ctx->requirements.asyncSafety;
    if (ctx->requirements.shouldExitImmediately) {
        goto exit_immediately;
    }

    KSMachineContext machineContext = { 0 };
    ksmc_getContextForThread(thisThread, &machineContext, true);
    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 3);

    KSLOG_DEBUG("Filling out context.");
    kscm_fillMonitorContext(ctx, kscm_user_getAPI());
    ctx->offendingMachineContext = &machineContext;
    ctx->registersAreValid = false;
    ctx->crashReason = reason;
    ctx->userException.name = name;
    ctx->userException.language = language;
    ctx->userException.lineOfCode = lineOfCode;
    ctx->userException.customStackTrace = stackTrace;
    ctx->mach.type = EXC_CRASH;
    ctx->signal.signum = SIGABRT;
    ctx->stackCursor = &stackCursor;

    KSCrash_ReportResult result = { 0 };
    g_callbacks.handleWithResult(ctx, &result, !terminateProgram);

exit_immediately:
    if (terminateProgram) {
        g_exit(1, exitRequiresAsyncSafety);
    }

    KS_THWART_TAIL_CALL_OPTIMISATION
}

KSCrashReportOutcome kscm_user_reportSnapshot(const char *writerID, const char *errorType,
                                              KSCrashReportOmission omitting, KSCrashReportCompletion complete,
                                              void *context)
{
    if (!g_isRunning) {
        return KSCrashReportOutcomeNotInstalled;
    }

    // No offending thread: the report is about the process, not about what this thread was doing.
    KSCrash_MonitorContext *ctx = g_callbacks.notify(
        (thread_t)MACH_PORT_NULL, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = false,
                                                                            .isFatal = false,
                                                                            .isCleanExit = false,
                                                                            .shouldRecordAllThreads = false,
                                                                            .shouldWriteReport = true });
    if (ctx == NULL || ctx->requirements.shouldExitImmediately) {
        return KSCrashReportOutcomeRefused;
    }

    kscm_fillMonitorContext(ctx, kscm_user_getAPI());
    // The report is the caller's, so it carries the caller's id and type. The event stays this
    // monitor's: the caller's id names who wrote the report and decides nothing else, so no
    // monitor that shares it is asked for a section.
    ctx->reportWriterId = writerID;
    ctx->errorTypeOverride = errorType;
    ctx->omitBinaryImages = (omitting & KSCrashReportOmissionBinaryImages) != 0;
    // Built in memory, so the caller completes it before it reaches the disk.
    ctx->reportDestination = kscrd_memoryDestination(&ctx->reportMemory);
    ctx->completeReport = complete;
    ctx->completeReportContext = context;

    KSCrash_ReportResult result = { 0 };
    g_callbacks.handleWithResult(ctx, &result, true);
    return result.reportId[0] != '\0' ? KSCrashReportOutcomeStored : KSCrashReportOutcomeNotStored;
}

static const char *monitorId(__unused void *context) { return "UserReported"; }

static bool onInstall(__unused void *context)
{
    g_isRunning = true;
    return true;
}

static void onUninstall(__unused void *context) { g_isRunning = false; }

static void init(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context) { g_callbacks = *callbacks; }

KSCrashMonitorAPI *kscm_user_getAPI(void)
{
    static KSCrashMonitorAPI api = { 0 };
    if (kscma_initAPI(&api)) {
        api.init = init;
        api.monitorId = monitorId;
        api.onInstall = onInstall;
        api.onUninstall = onUninstall;
    }
    return &api;
}
