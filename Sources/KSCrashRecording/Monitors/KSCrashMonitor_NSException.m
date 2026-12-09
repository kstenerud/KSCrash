//
//  KSCrashMonitor_NSException.m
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

#import "KSCrashMonitor_NSException+Private.h"

#import "KSCompilerDefines.h"
#import "KSCrashMonitorContext.h"
#import "KSCrashMonitorHelper.h"
#import "KSID.h"
#import "KSStackCursor_Backtrace.h"
#import "KSStackCursor_SelfThread.h"
#import "KSThread.h"

#import <Foundation/Foundation.h>
#import <mach/exception_types.h>
#import <signal.h>
#import <stdatomic.h>

// #define KSLogger_LocalLevel TRACE
#import "KSLogger.h"

// ============================================================================
#pragma mark - Globals -
// ============================================================================

static struct {
    _Atomic(KSCM_HandlerState) handlerState;
    atomic_bool isRunning;

    /** The exception handler that was in place before we installed ours. */
    NSUncaughtExceptionHandler *previousUncaughtExceptionHandler;

    KSCrash_ExceptionHandlerCallbacks callbacks;

    OnNSExceptionHandlerInstalled *onInstalled;
} g_state;

/** Whether this monitor deals with what reaches its handler. Once in place the handler is
 *  never taken out to stop the monitor, since that would cut off whoever is chained behind
 *  it, so it checks this and passes the event on when the monitor is not running.
 */
static bool isRunning(void) { return g_state.isRunning && g_state.handlerState == KSCM_HandlerSet; }

// ============================================================================
#pragma mark - Callbacks -
// ============================================================================

static KS_NOINLINE void initStackCursor(KSStackCursor *cursor, NSException *exception, uintptr_t **callstack,
                                        BOOL isUserReported, int extraSkipFrames) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    // Use stacktrace from NSException if present,
    // otherwise use current thread (can happen for user-reported exceptions).
    NSArray *addresses = [exception callStackReturnAddresses];
    NSUInteger numFrames = addresses.count;
    if (numFrames != 0) {
        *callstack = malloc(numFrames * sizeof(**callstack));
        for (NSUInteger i = 0; i < numFrames; i++) {
            (*callstack)[i] = (uintptr_t)[addresses[i] unsignedLongLongValue];
        }
        kssc_initWithBacktrace(cursor, *callstack, (int)numFrames, 0);
    } else {
        /* Skip frames for user-reported:
         * 1. `initStackCursor`
         * 2. `handleException`
         * 3. `customNSExceptionReporter`
         * 4. `kscrash_reportNSException`
         * plus extraSkipFrames for wrappers above the entry point (the Swift
         * facade passes 1 for its own frame).
         *
         * Skip frames for caught exceptions (unlikely scenario):
         * 1. `initStackCursor`
         * 2. `handleException`
         * 3. `handleUncaughtException`
         */
        int const skipFrames = (isUserReported ? 4 : 3) + extraSkipFrames;
        kssc_initSelfThread(cursor, skipFrames);
    }
    KS_THWART_TAIL_CALL_OPTIMISATION
}

/** Our custom excepetion handler.
 * Fetch the stack trace from the exception and write a report.
 *
 * @param exception The exception that was raised.
 */
static KS_NOINLINE void handleException(NSException *exception, BOOL isUserReported, int extraSkipFrames,
                                        BOOL logAllThreads) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    KSLOG_DEBUG(@"Trapped exception %@", exception);
    if (isRunning()) {
        // Gather this info before we require async-safety (ObjC messaging is not signal-safe):
        const char *exceptionName = exception.name.UTF8String;
        const char *exceptionReason = exception.reason.UTF8String;
        NS_VALID_UNTIL_END_OF_SCOPE NSString *userInfoString =
            exception.userInfo != nil ? [NSString stringWithFormat:@"%@", exception.userInfo] : nil;
        const char *userInfo = userInfoString.UTF8String;

        // Capture the exception's own backtrace (from callStackReturnAddresses).
        // This uses ObjC, so it must happen before notify() enters async-safe mode.
        KSStackCursor exceptionCursor;
        uintptr_t *callstack = NULL;
        initStackCursor(&exceptionCursor, exception, &callstack, isUserReported, extraSkipFrames);

        // Capture the handler's actual call stack while we're still in the handler frame.
        // User-reported skip 3: handleException + customNSExceptionReporter +
        //   kscrash_reportNSException, plus extraSkipFrames for wrappers
        //   above the entry point.
        // Uncaught skip 2: handleException + handleUncaughtException
        KSStackCursor handlerCursor;
        int const handlerSkipFrames = (isUserReported ? 3 : 2) + extraSkipFrames;
        kssc_initSelfThread(&handlerCursor, handlerSkipFrames);

        KSLOG_DEBUG(@"Filling out context.");
        thread_t thisThread = (thread_t)ksthread_self();

        // Notify suspends other threads, establishing async-safe mode.
        KSCrash_MonitorContext *crashContext = g_state.callbacks.notify(
            thisThread, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = false,
                                                                  // User-reported exceptions are not considered fatal.
                                                                  .isFatal = !isUserReported,
                                                                  .isCleanExit = false,
                                                                  .shouldRecordAllThreads = logAllThreads != NO,
                                                                  .shouldWriteReport = true });
        if (crashContext->requirements.shouldExitImmediately) {
            goto exit_immediately;
        }

        // Capture machine context after notify() so the thread list matches the suspended state.
        KSMachineContext machineContext = { 0 };
        ksmc_getContextForThread(thisThread, &machineContext, true);

        kscm_fillMonitorContext(crashContext, kscm_nsexception_getAPI());
        crashContext->offendingMachineContext = &machineContext;
        crashContext->registersAreValid = false;
        crashContext->NSException.name = exceptionName;
        crashContext->NSException.userInfo = userInfo;
        crashContext->exceptionName = exceptionName;
        crashContext->crashReason = exceptionReason;
        crashContext->mach.type = EXC_CRASH;
        crashContext->signal.signum = SIGABRT;

        // The handler backtrace goes into stackCursor (shown as the crashed thread's backtrace).
        // The exception's origin backtrace goes into exceptionStackCursor (last_exception_backtrace).
        crashContext->stackCursor = &handlerCursor;
        crashContext->exceptionStackCursor = &exceptionCursor;

        KSLOG_DEBUG(@"Calling main crash handler.");
        KSCrash_ReportResult result = { 0 };
        g_state.callbacks.handleWithResult(crashContext, &result, isUserReported);

    exit_immediately:
        free(callstack);
    }
    if (!isUserReported && g_state.previousUncaughtExceptionHandler != NULL) {
        KSLOG_DEBUG(@"Calling original exception handler.");
        g_state.previousUncaughtExceptionHandler(exception);
    }
    KS_THWART_TAIL_CALL_OPTIMISATION
}

static void customNSExceptionReporter(NSException *exception, BOOL logAllThreads,
                                      int extraSkipFrames) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    handleException(exception, YES, extraSkipFrames, logAllThreads);
    KS_THWART_TAIL_CALL_OPTIMISATION
}

static void handleUncaughtException(NSException *exception) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    handleException(exception, NO, 0, YES);
    KS_THWART_TAIL_CALL_OPTIMISATION
}

static void setHandler(void)
{
    KSCM_HandlerState expectedState = KSCM_HandlerNotSet;
    if (!atomic_compare_exchange_strong(&g_state.handlerState, &expectedState, KSCM_HandlerSet)) {
        return;
    }

    KSLOG_DEBUG(@"Backing up original handler.");
    g_state.previousUncaughtExceptionHandler = NSGetUncaughtExceptionHandler();
    KSLOG_DEBUG(@"Setting new handler.");
    NSSetUncaughtExceptionHandler(&handleUncaughtException);
}

// ============================================================================
#pragma mark - API -
// ============================================================================

static bool onInstall(__unused void *context)
{
    // Running before the handler goes in, so the handler deals with an event from its first
    // moment in place.
    g_state.isRunning = true;
    setHandler();
    if (g_state.handlerState != KSCM_HandlerSet) {
        g_state.isRunning = false;
        return false;
    }
    if (g_state.onInstalled != NULL) {
        g_state.onInstalled(handleUncaughtException, customNSExceptionReporter);
    }
    return true;
}

static void onUninstall(__unused void *context)
{
    // The handler stays in place and passes on what reaches it.
    g_state.isRunning = false;
}

static const char *monitorId(__unused void *context) { return "NSException"; }

static KSCrashMonitorFlag monitorFlags(__unused void *context) { return KSCrashMonitorFlagNone; }

static void init(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    g_state.callbacks = *callbacks;
}

KSCrashMonitorAPI *kscm_nsexception_getAPI(void)
{
    static KSCrashMonitorAPI api = { 0 };
    if (kscma_initAPI(&api)) {
        api.init = init;
        api.monitorId = monitorId;
        api.monitorFlags = monitorFlags;
        api.onInstall = onInstall;
        api.onUninstall = onUninstall;
    }
    return &api;
}

void kscm_nsexception_setOnInstalledHandler(OnNSExceptionHandlerInstalled *onInstalled)
{
    g_state.onInstalled = onInstalled;
}
