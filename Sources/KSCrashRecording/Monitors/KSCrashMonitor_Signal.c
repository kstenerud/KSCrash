//
//  KSCrashMonitor_Signal.c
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

#include "KSCrashMonitor_Signal.h"

#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorHelper.h"
#include "KSID.h"
#include "KSMach.h"
#include "KSMachineContext.h"
#include "KSSignalInfo.h"
#include "KSStackCursor_MachineContext.h"
#include "KSSystemCapabilities.h"
#include "Unwind/KSStackCursor_Unwind.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

#if KSCRASH_HAS_SIGNAL

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ============================================================================
#pragma mark - Globals -
// ============================================================================

static struct {
    _Atomic(KSCM_HandlerState) handlerState;
    atomic_bool isRunning;

#if KSCRASH_HAS_SIGNAL_STACK
    /** Our custom signal stack. The signal handler will use this as its stack. */
    stack_t signalStack;
#endif

    /** Signal handlers that were installed before we installed ours. */
    struct sigaction *previousSignalHandlers;

    KSCrash_ExceptionHandlerCallbacks callbacks;
} g_state;

/** Whether this monitor deals with what reaches its handler. Once in place the handler is
 *  never taken out to stop the monitor, since that would cut off whoever is chained behind
 *  it, so it checks this and passes the event on when the monitor is not running.
 */
static bool isRunning(void) { return g_state.isRunning && g_state.handlerState == KSCM_HandlerSet; }

// ============================================================================
#pragma mark - Private -
// ============================================================================

static void restoreHandlers(void);

// ============================================================================
#pragma mark - Callbacks -
// ============================================================================

/** Our custom signal handler.
 * Restore the default signal handlers, record the signal information, and
 * write a crash report.
 * Once we're done, re-raise the signal and let the default handlers deal with
 * it.
 *
 * @param sigNum The signal that was raised.
 *
 * @param signalInfo Information about the signal.
 *
 * @param userContext Other contextual information.
 */
static void handleSignal(int sigNum, siginfo_t *signalInfo, void *userContext)
{
    KSLOG_DEBUG("Trapped signal %d", sigNum);
    if (isRunning()) {
        thread_t thisThread = (thread_t)ksthread_self();
        KSCrash_MonitorContext *crashContext = g_state.callbacks.notify(
            thisThread, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true,
                                                                  .isFatal = true,
                                                                  .isCleanExit = (sigNum == SIGTERM),
                                                                  .shouldRecordAllThreads = (sigNum != SIGTERM),
                                                                  .shouldWriteReport = (sigNum != SIGTERM) });
        if (crashContext->requirements.shouldExitImmediately) {
            goto exit_immediately;
        }

        KSLOG_DEBUG("Filling out context.");
        KSStackCursor stackCursor = { 0 };
        KSMachineContext machineContext = { 0 };
        ksmc_getContextForSignal(userContext, &machineContext);
        kssc_initWithUnwind(&stackCursor, KSSC_MAX_STACK_DEPTH, &machineContext);

        kscm_fillMonitorContext(crashContext, kscm_signal_getAPI());
        crashContext->offendingMachineContext = &machineContext;
        crashContext->registersAreValid = true;
        crashContext->faultAddress = (uintptr_t)signalInfo->si_addr;
        crashContext->signal.userContext = userContext;
        crashContext->signal.signum = signalInfo->si_signo;
        crashContext->signal.sigcode = signalInfo->si_code;
        crashContext->mach.type = ksmach_machExceptionForSignal(signalInfo->si_signo);
        crashContext->stackCursor = &stackCursor;

        g_state.callbacks.handle(crashContext);
    }

    KSLOG_DEBUG("Re-raising signal for regular handlers to catch.");
exit_immediately:
    // Restore original handlers only — don't free the signal stack while we're
    // executing on it, and don't call free() which isn't async-signal-safe.
    restoreHandlers();
    raise(sigNum);
}

static void logSigactionError(int sigNum, int error)
{
    char sigNameBuff[30];
    const char *sigName = kssignal_signalName(sigNum);
    if (sigName == NULL) {
        snprintf(sigNameBuff, sizeof(sigNameBuff), "%d", sigNum);
        sigName = sigNameBuff;
    }
    KSLOG_ERROR("sigaction (%s): %s", sigName, strerror(error));
}

static void restoreHandlersUpTo(const int *fatalSignals, int fatalSignalsCount)
{
    for (int i = 0; i < fatalSignalsCount; i++) {
        if (g_state.previousSignalHandlers[i].sa_handler == SIG_IGN) {
            continue;
        }
        sigaction(fatalSignals[i], &g_state.previousSignalHandlers[i], NULL);
    }
}

// ============================================================================
#pragma mark - API -
// ============================================================================

static void setHandler(void)
{
    KSCM_HandlerState expectedState = KSCM_HandlerNotSet;
    if (!atomic_compare_exchange_strong(&g_state.handlerState, &expectedState, KSCM_HandlerSet)) {
        return;
    }

    KSLOG_DEBUG("Installing signal handler.");

#if KSCRASH_HAS_SIGNAL_STACK

    if (g_state.signalStack.ss_size == 0) {
        KSLOG_DEBUG("Allocating signal stack area.");
        g_state.signalStack.ss_size = SIGSTKSZ;
        g_state.signalStack.ss_sp = malloc(g_state.signalStack.ss_size);
    }

    KSLOG_DEBUG("Setting signal stack area.");
    if (sigaltstack(&g_state.signalStack, NULL) != 0) {
        KSLOG_ERROR("signalstack: %s", strerror(errno));
        goto failed;
    }
#endif

    const int *fatalSignals = kssignal_fatalSignals();
    int fatalSignalsCount = kssignal_numFatalSignals();

    if (g_state.previousSignalHandlers == NULL) {
        KSLOG_DEBUG("Allocating memory to store previous signal handlers.");
        g_state.previousSignalHandlers = malloc(sizeof(*g_state.previousSignalHandlers) * (unsigned)fatalSignalsCount);
    }

    struct sigaction action = { { 0 } };
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
#if KSCRASH_HOST_APPLE && defined(__LP64__)
    action.sa_flags |= SA_64REGSET;
#endif
    sigemptyset(&action.sa_mask);
    action.sa_sigaction = &handleSignal;

    for (int i = 0; i < fatalSignalsCount; i++) {
        if (sigaction(fatalSignals[i], NULL, &g_state.previousSignalHandlers[i]) != 0) {
            logSigactionError(fatalSignals[i], errno);
            restoreHandlersUpTo(fatalSignals, i);
            goto failed;
        }

        // If the application or runtime explicitly ignored this signal before
        // KSCrash was installed, preserve that behavior. Otherwise KSCrash would
        // turn an ignored signal (for example SIGPIPE) into a reported fatal
        // crash even though the process would normally continue running.
        if (g_state.previousSignalHandlers[i].sa_handler == SIG_IGN) {
            continue;
        }

        KSLOG_DEBUG("Assigning handler for signal %d", fatalSignals[i]);
        if (sigaction(fatalSignals[i], &action, NULL) != 0) {
            logSigactionError(fatalSignals[i], errno);
            restoreHandlersUpTo(fatalSignals, i);
            goto failed;
        }
    }
    KSLOG_DEBUG("Signal handlers installed.");
    return;

failed:
    KSLOG_DEBUG("Failed to install signal handlers.");
    g_state.handlerState = KSCM_HandlerFailed;
}

/// Restore original signal handlers. Async-signal-safe — no heap operations.
static void restoreHandlers(void)
{
    KSCM_HandlerState expectedState = KSCM_HandlerSet;
    if (!atomic_compare_exchange_strong(&g_state.handlerState, &expectedState, KSCM_HandlerRestored)) {
        return;
    }
    KSLOG_DEBUG("Restoring signal handlers.");

    const int *fatalSignals = kssignal_fatalSignals();
    int fatalSignalsCount = kssignal_numFatalSignals();

    restoreHandlersUpTo(fatalSignals, fatalSignalsCount);
}

static const char *monitorId(__unused void *context) { return "Signal"; }

static KSCrashMonitorFlag monitorFlags(__unused void *context) { return KSCrashMonitorFlagAsyncSafe; }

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
    return true;
}

static void onUninstall(__unused void *context)
{
    // The handler stays in place and passes on what reaches it.
    g_state.isRunning = false;
}

static void addContextualInfoToEvent(__unused struct KSCrash_MonitorContext *eventContext, __unused void *context) {}

static void init(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    g_state.callbacks = *callbacks;
}

#endif /* KSCRASH_HAS_SIGNAL */

KSCrashMonitorAPI *kscm_signal_getAPI(void)
{
    static KSCrashMonitorAPI api = { 0 };
    if (kscma_initAPI(&api)) {
#if KSCRASH_HAS_SIGNAL
        api.init = init;
        api.monitorId = monitorId;
        api.monitorFlags = monitorFlags;
        api.onInstall = onInstall;
        api.onUninstall = onUninstall;
        api.addContextualInfoToEvent = addContextualInfoToEvent;
#endif
    }
    return &api;
}
