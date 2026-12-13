//
//  KSCrashMonitor_CPPException.c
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

#include "KSCrashMonitor_CPPException.h"

#include "KSCompilerDefines.h"
#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorHelper.h"
#include "KSCrashMonitor_CPPException+Private.h"
#include "KSCrashMonitor_CPPException+ThrowRecord.h"
#include "KSID.h"
#include "KSMachineContext.h"
#include "KSStackCursor_Backtrace.h"
#include "KSStackCursor_SelfThread.h"
#include "KSThread.h"

// #define KSLogger_LocalLevel TRACE
#include <cxxabi.h>
#include <dlfcn.h>
#include <mach/exception_types.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <atomic>
#include <exception>
#include <string>
#include <typeinfo>

#include "KSCxaThrowSwapper.h"
#include "KSLogger.h"

#define STACKTRACE_BUFFER_LENGTH 30
#define DESCRIPTION_BUFFER_LENGTH 1000

// Compiler hints for "if" statements
#define likely_if(x) if (__builtin_expect(x, 1))
#define unlikely_if(x) if (__builtin_expect(x, 0))

// ============================================================================
#pragma mark - Globals -
// ============================================================================

static struct {
    std::atomic<KSCM_HandlerState> handlerState { KSCM_HandlerNotSet };
    std::atomic<bool> isRunning { false };

    std::atomic<bool> cxaSwapEnabled { false };

    std::terminate_handler originalTerminateHandler;
    decltype(&__cxxabiv1::__cxa_current_primary_exception) currentPrimaryException;
    decltype(&__cxxabiv1::__cxa_decrement_exception_refcount) releasePrimaryException;

    KSCrash_ExceptionHandlerCallbacks callbacks;
} g_state;

/** Exception backtrace prepared for the report in the terminate handler. */
static thread_local KSStackCursor g_exceptionStackCursor;

/** Handler backtrace captured in the terminate handler. */
static thread_local KSStackCursor g_handlerStackCursor;

static bool copyCurrentThrowCursor()
{
    if (g_state.currentPrimaryException == nullptr || g_state.releasePrimaryException == nullptr) {
        return false;
    }
    void *object = g_state.currentPrimaryException();
    if (object == nullptr) {
        return false;
    }

    const KSStackCursor *saved = kstr_find(object);
    bool found = false;
    if (saved != nullptr) {
        const auto *bt = reinterpret_cast<const KSStackCursor_Backtrace_Context *>(saved->context);
        // Keep the frames after the backtrace header, just as kssc_initSelfThread does.
        auto *context = reinterpret_cast<KSStackCursor_Backtrace_Context *>(g_exceptionStackCursor.context);
        auto *reportFrames = reinterpret_cast<uintptr_t *>(context + 1);
        const size_t capacity = (sizeof(g_exceptionStackCursor.context) - sizeof(*context)) / sizeof(*reportFrames);
        const size_t length = static_cast<size_t>(bt->backtraceLength);
        found = length <= capacity;
        if (found) {
            memcpy(reportFrames, bt->backtrace, length * sizeof(reportFrames[0]));
            kssc_initWithBacktrace(&g_exceptionStackCursor, reportFrames, bt->backtraceLength, bt->skippedEntries);
        }
    }

    g_state.releasePrimaryException(object);

    return found;
}

/** Whether this monitor deals with what reaches its handler. Once in place the handler is
 *  never taken out to stop the monitor, since that would cut off whoever is chained behind
 *  it, so it checks this and passes the event on when the monitor is not running.
 */
static bool isRunning(void) { return g_state.isRunning && g_state.handlerState == KSCM_HandlerSet; }

// ============================================================================
#pragma mark - Callbacks -
// ============================================================================

static KS_NOINLINE ksct_destructor captureStackTrace(void *object, std::type_info *tinfo,
                                                     ksct_destructor destroy) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    // Process-wide state, not per thread: a throw on any thread must record its site.
    if (!isRunning() || kscm_cppexception_isObjCExceptionType(tinfo)) {
        return destroy;
    }

    KSStackCursor *cursor = kstr_reserve(object);
    if (cursor == nullptr) {
        return destroy;
    }

    kssc_initSelfThread(cursor, 2);
    kstr_publish(cursor, object, destroy);

    return kstr_release;
}

typedef void (*cxa_throw_type)(void *, std::type_info *, void (*)(void *));

extern "C" {
void __cxa_throw(void *thrown_exception, std::type_info *tinfo, void (*dest)(void *)) __attribute__((weak));

void __cxa_throw(void *thrown_exception, std::type_info *tinfo, void (*dest)(void *)) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    static std::atomic<cxa_throw_type> orig_cxa_throw { nullptr };
    if (!g_state.cxaSwapEnabled.load(std::memory_order_acquire)) {
        dest = captureStackTrace(thrown_exception, tinfo, dest);
    }
    cxa_throw_type orig = orig_cxa_throw.load(std::memory_order_acquire);
    unlikely_if(orig == nullptr)
    {
        orig = (cxa_throw_type)dlsym(RTLD_NEXT, "__cxa_throw");
        orig_cxa_throw.store(orig, std::memory_order_release);
    }
    orig(thrown_exception, tinfo, dest);
    KS_THWART_TAIL_CALL_OPTIMISATION
    __builtin_unreachable();
}
}

static const char *cpp_demangleSymbol(const char *mangledSymbol)
{
    int status = 0;
    // Use thread-local buffer to avoid data races between threads
    static thread_local char demangleBuffer[DESCRIPTION_BUFFER_LENGTH] = { 0 };
    size_t length = DESCRIPTION_BUFFER_LENGTH;
    char *demangled = __cxxabiv1::__cxa_demangle(mangledSymbol, demangleBuffer, &length, &status);
    return demangled != nullptr && status == 0 ? demangled : mangledSymbol;
}

/** Rethrows the active exception to describe it. Returns `buffer`, or NULL if the exception has no description.
 *
 * A rethrow unwinds, and so it may take dyld locks: never call it while other threads are suspended.
 */
static const char *cpp_discoverDescription(std::type_info *tinfo, char *buffer, size_t bufferLength)
{
    const char *description = buffer;

    KSLOG_DEBUG("Discovering what kind of exception was thrown.");

    // Rethrow only when an exception is active; throw; with no active
    // exception would recurse into std::terminate().
    if (tinfo != nullptr) {
        // We need to be very explicit about what type is thrown or it'll drop through.
        try {
            throw;
        } catch (std::exception *exc) {
            snprintf(buffer, bufferLength, "%s", exc->what());
        } catch (std::exception &exc) {
            snprintf(buffer, bufferLength, "%s", exc.what());
        } catch (std::string *exc) {
            snprintf(buffer, bufferLength, "%s", exc->c_str());
        } catch (std::string &exc) {
            snprintf(buffer, bufferLength, "%s", exc.c_str());
        }
#define CATCH_VALUE(TYPE, PRINTFTYPE) \
    catch (TYPE value) { snprintf(buffer, bufferLength, "%" #PRINTFTYPE, value); }
        CATCH_VALUE(char, d)
        CATCH_VALUE(short, d)
        CATCH_VALUE(int, d)
        CATCH_VALUE(long, ld)
        CATCH_VALUE(long long, lld)
        CATCH_VALUE(unsigned char, u)
        CATCH_VALUE(unsigned short, u)
        CATCH_VALUE(unsigned int, u)
        CATCH_VALUE(unsigned long, lu)
        CATCH_VALUE(unsigned long long, llu)
        CATCH_VALUE(float, f)
        CATCH_VALUE(double, f)
        CATCH_VALUE(long double, Lf)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wexceptions"
        CATCH_VALUE(char *, s)
        CATCH_VALUE(const char *, s)
#pragma clang diagnostic pop
        catch (...) { description = NULL; }
    } else {
        description = NULL;
    }
    return description;
}

static void CPPExceptionTerminate(void)
{
    KSLOG_DEBUG("Trapped c++ exception");
    std::type_info *tinfo = __cxxabiv1::__cxa_current_exception_type();
    // nullptr when std::terminate() is invoked without an active exception
    // (explicit call, noexcept violation after exception is consumed, etc.).
    if (kscm_cppexception_isNSException(tinfo)) {
        // Let NSException and subclasses flow to objc_terminate()/NSSetUncaughtExceptionHandler. Arbitrary Objective-C
        // object throws are not handled by NSSetUncaughtExceptionHandler, so the C++ monitor still reports those.
        KSLOG_DEBUG("Detected NSException. Letting the current NSException handler deal with it.");
        goto skip_handling;
    }

    if (isRunning()) {
        const char *name = tinfo != nullptr ? cpp_demangleSymbol(tinfo->name()) : NULL;
        thread_t thisThread = (thread_t)ksthread_self();

        // Must run before notify() suspends the other threads. The rethrow unwinds, and the unwinder's
        // unwind-section lookup (_dyld_find_unwind_sections) can take the dyld loaders lock: dyld only
        // answers lock-free for addresses it finds in the shared cache or in a permanent image, and
        // falls back to the locked image list otherwise (always on the simulator, where the shared-cache
        // shortcut is compiled out). A suspended thread that holds that lock never releases it, so
        // rethrowing after suspension can block the crash handler forever and no report is written.
        // https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/DyldAPIs.cpp#L902-L1026
        char descriptionBuff[DESCRIPTION_BUFFER_LENGTH] = { 0 };
        const bool hasCapturedCursor =
            tinfo != nullptr && !kscm_cppexception_isObjCExceptionType(tinfo) && copyCurrentThrowCursor();
        const char *description = cpp_discoverDescription(tinfo, descriptionBuff, sizeof(descriptionBuff));

        // This requires async-safety because the environment is suspended.
        KSCrash_MonitorContext *crashContext = g_state.callbacks.notify(
            thisThread, (KSCrash_ExceptionHandlingRequirements) { .shouldRecordAllThreads = true,
                                                                  .shouldWriteReport = true,
                                                                  .isFatal = true,
                                                                  .isCleanExit = false,
                                                                  .asyncSafety = true });
        if (crashContext->requirements.shouldExitImmediately) {
            goto skip_handling;
        }

        if (tinfo == nullptr) {
            // No active exception to look up. Report the terminate context, skipping this function.
            kssc_initSelfThread(&g_exceptionStackCursor, 1);
        } else if (kscm_cppexception_isObjCExceptionType(tinfo)) {
            // Arbitrary Objective-C object throw (for example @throw @"..."). It reaches terminate through
            // objc_exception_throw inside libobjc, a path our __cxa_throw interception does not see, so
            // there is no saved throw record. Capture the current stack instead. This path carries one extra frame
            // (objc_exception_throw) above the throw site versus a foreign C++ throw, so skip 5 (vs 4 below). The exact
            // frame this lands on is platform-dependent: on macOS/devices it is the throw site itself; on the simulator
            // objc_exception_throw may remain just above it (libobjc is not prebound there). We deliberately under-skip
            // rather than risk overshooting and dropping the throw site. Covered by
            // CppTests.testObjectiveCObjectExceptionAfterCaughtCppUsesCurrentThrowSite.
            kssc_initSelfThread(&g_exceptionStackCursor, 5);
        } else if (!hasCapturedCursor) {
            // No saved stack for this exception (e.g. the hook was missed or all candidate slots were occupied).
            // Fall back to the current stack, skipping the terminate internals and __cxa_throw.
            kssc_initSelfThread(&g_exceptionStackCursor, 4);
        }

        // Capture the handler's actual call stack (the terminate handler context).
        // Skip 1 frame: CPPExceptionTerminate itself.
        kssc_initSelfThread(&g_handlerStackCursor, 1);

        // TODO: Should this be done here? Maybe better in the exception handler?
        KSMachineContext machineContext = { 0 };
        ksmc_getContextForThread(thisThread, &machineContext, true);

        KSLOG_DEBUG("Filling out context.");
        kscm_fillMonitorContext(crashContext, kscm_cppexception_getAPI());
        crashContext->registersAreValid = false;
        crashContext->stackCursor = &g_handlerStackCursor;
        crashContext->exceptionStackCursor = &g_exceptionStackCursor;
        crashContext->CPPException.name = name;
        crashContext->exceptionName = name;
        crashContext->crashReason = description;
        crashContext->mach.type = EXC_CRASH;
        crashContext->signal.signum = SIGABRT;
        crashContext->offendingMachineContext = &machineContext;

        g_state.callbacks.handle(crashContext);
    }

    KSLOG_DEBUG("Calling original terminate handler.");
skip_handling:
    g_state.originalTerminateHandler();
}

static void setHandler()
{
    KSCM_HandlerState expectedState = KSCM_HandlerNotSet;
    if (!atomic_compare_exchange_strong(&g_state.handlerState, &expectedState, KSCM_HandlerSet)) {
        return;
    }

    kssc_initCursor(&g_exceptionStackCursor, NULL, NULL);
    kssc_initCursor(&g_handlerStackCursor, NULL, NULL);
    // Older Apple runtimes export these from libc++abi, not libc++. Resolve both at install time so
    // loading the client doesn't depend on which dylib the build SDK assigns them to.
    g_state.currentPrimaryException = reinterpret_cast<decltype(g_state.currentPrimaryException)>(
        dlsym(RTLD_DEFAULT, "__cxa_current_primary_exception"));
    g_state.releasePrimaryException = reinterpret_cast<decltype(g_state.releasePrimaryException)>(
        dlsym(RTLD_DEFAULT, "__cxa_decrement_exception_refcount"));
    g_state.originalTerminateHandler = std::set_terminate(CPPExceptionTerminate);
}

// ============================================================================
#pragma mark - Public API -
// ============================================================================

static const char *monitorId(__unused void *context) { return "CPPException"; }

static KSCrashMonitorFlag monitorFlags(__unused void *context) { return KSCrashMonitorFlagNone; }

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

extern "C" void kscm_enableSwapCxaThrow(void)
{
    bool expected = false;
    if (g_state.cxaSwapEnabled.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        ksct_swap(captureStackTrace);
    }
}

static void init(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    g_state.callbacks = *callbacks;
}

extern "C" KSCrashMonitorAPI *kscm_cppexception_getAPI()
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
