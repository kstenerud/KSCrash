//
//  KSCrashMonitor_MachException.c
//
//  Created by Karl Stenerud on 2012-02-04.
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

// Theory of Operation
// ===================
//
// Everything in the Mach kernel revolves around messaging, including the exception subsystem.
//
// To install a Mach exception handler:
// - Create a new Mach port.
// - Give the port receive and send rights.
// - Call 'task_set_exception_ports()' to install this exception handler.
// - Spin up a thread and have it call 'mach_msg()' to wait for an exception message.
// - When it receives a message, respond to that message.
//
// Note that only one exception handler can be installed at a time for a particular exception
// (technically, one at each level: [thread, task, host] - but we only care about the task level).
// This means that the runtime technically doesn't support multiple handlers, but we can get around
// this with a trick.
//
// Once an exception request message has been received, the offending thread won't resume until the
// exception request message is replied to. The "RetCode" field of the reply message tells the
// kernel what the process should do next:
// - KERN_SUCCESS means "I've handled the exception and it's okay to retry the faulting instruction."
//   The process will re-run the instruction that caused the exception and continue processing from there.
// - KERN_FAILURE means "I couldn't handle this exception." The process will look for a higher-up
//   handler (in this case, a host handler) and run that. If no higher-up handlers exist, the process terminates.
//
// In order to chain to other Mach exception handlers, we do the following:
// - On start, use 'task_get_exception_ports()' to save any already established exception handlers.
// - Next, use 'task_set_exception_ports()' to set our own handler ports.
// - After handling an exception, restore the original ports, then check their masks to see
//   if they can handle the exception type we're dealing with.
//   - If they can handle this exception, respond to the exception request message with 'KERN_SUCCESS'.
//     The process will re-run the faulting instruction (which will fault again) and then the kernel
//     will send another exception message to the original port we just restored.
//   - If they can't handle this exception, respond to the exception request message with 'KERN_FAILURE'.
//     The kernel will pass control to the host port (if any), and finish crashing the app.

#include "KSCrashMonitor_MachException.h"

#include "KSCPU.h"
#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorHelper.h"
#include "KSCrashMonitor_Signal.h"
#include "KSID.h"
#include "KSStackCursor_MachineContext.h"
#include "KSSystemCapabilities.h"
#include "KSThread.h"
#include "Unwind/KSStackCursor_Unwind.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

#if KSCRASH_HAS_MACH

#include <mach/exc.h>
#include <mach/mach.h>
#include <mach/machine/thread_state.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// ============================================================================
#pragma mark - Constants -
// ============================================================================

static const char *kThreadPrimary = KSCRASH_NS_STRING("KSCrash") " Exception Handler (Primary)";
static const char *kThreadSecondary = KSCRASH_NS_STRING("KSCrash") " Exception Handler (Secondary)";

enum {
    kContextIdxSystem = 0,
    kContextIdxSecondary = 1,
    kContextIdxPrimary = 2,
    kContextCount = 3,
};

#if __LP64__
#define MACH_ERROR_CODE_MASK 0xFFFFFFFFFFFFFFFF
#else
#define MACH_ERROR_CODE_MASK 0xFFFFFFFF
#endif

static const exception_mask_t kInterestingExceptions =
    EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_SOFTWARE | EXC_MASK_BREAKPOINT;

// ============================================================================
#pragma mark - Types -
// ============================================================================

// The two request layouts the handler can be registered for (see startNewExceptionHandler), as
// mach_exc.defs lays them out, even on SDKs that don't expose the mach_exc MIG request typedefs.
#pragma pack(push, 4)
// EXCEPTION_IDENTITY_PROTECTED | MACH_EXCEPTION_CODES: mach_exception_raise_identity_protected.
typedef struct {
    mach_msg_header_t Head;
    mach_msg_body_t msgh_body;
    mach_msg_port_descriptor_t taskIdentityToken;
    NDR_record_t NDR;
    uint64_t threadID;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    mach_exception_data_type_t code[2];
} IdentityProtectedRequest;

// EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES: mach_exception_raise.
typedef struct {
    mach_msg_header_t Head;
    mach_msg_body_t msgh_body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t NDR;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    mach_exception_data_type_t code[2];
} DefaultRequest;

typedef union {
    mach_msg_header_t Head;
    IdentityProtectedRequest identityProtected;
    DefaultRequest classic;
} ExceptionRequest;

typedef struct {
    mach_msg_header_t Head;
    NDR_record_t NDR;
    kern_return_t RetCode;
} ExceptionReply;
#pragma pack(pop)

typedef struct {
    exception_mask_t masks[EXC_TYPES_COUNT];
    exception_handler_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t count;
} MachExceptionHandlerRestorePoint;

struct ExceptionContext;
typedef void(ExceptionCallback)(struct ExceptionContext *);

typedef struct {
    // ================================
    // These are only set once.
    // ================================

    const char *threadName;
    ExceptionRequest *request;    // Will point to requestBuffer
    mach_msg_size_t requestSize;  // will be sizeof(requestBuffer)
    // Make the buffer from an array of uint64 in order to enforce memory alignment.
    // Notice that the buffer will be 8x larger than "required". The mach subsystem
    // will secretly tack on extra data for its own purposes, so we need this.
    uint64_t requestBuffer[sizeof(ExceptionRequest)];
    pthread_t posixThread;
    thread_t machThread;
    mach_port_t exceptionPort;
    MachExceptionHandlerRestorePoint machExceptionHandlerRestorePoint;
    int contextIndex;

    // ================================
    // These are changeable state.
    // ================================

    KSStackCursor stackCursor;
    atomic_bool isHandlingException;

} ExceptionContext;

// ============================================================================
#pragma mark - Globals -
// ============================================================================

static struct {
    _Atomic(KSCM_InstalledState) installedState;
    atomic_bool isEnabled;
    ExceptionContext contexts[kContextCount];
    KSCrash_ExceptionHandlerCallbacks callbacks;
    int currentRestorePoint;
} g_state;

static bool isEnabled(__unused void *context) { return g_state.isEnabled && g_state.installedState == KSCM_Installed; }

// ============================================================================
#pragma mark - Utility -
// ============================================================================

#define MACH_ERROR(KR, MSG)               \
    do {                                  \
        mach_error(MSG, KR);              \
        KSLOG_ERROR(MSG ": kr = %d", KR); \
    } while (0)

#define EXC_UNIX_BAD_SYSCALL 0x10000 /* SIGSYS */
#define EXC_UNIX_BAD_PIPE 0x10001    /* SIGPIPE */
#define EXC_UNIX_ABORT 0x10002       /* SIGABRT */

static int signalForMachException(exception_type_t exception, mach_exception_code_t code)
{
    switch (exception) {
        case EXC_ARITHMETIC:
            return SIGFPE;
        case EXC_BAD_ACCESS:
            return code == KERN_INVALID_ADDRESS ? SIGSEGV : SIGBUS;
        case EXC_BAD_INSTRUCTION:
            return SIGILL;
        case EXC_BREAKPOINT:
            return SIGTRAP;
        case EXC_EMULATION:
            return SIGEMT;
        case EXC_SOFTWARE:
            switch (code) {
                case EXC_UNIX_BAD_SYSCALL:
                    return SIGSYS;
                case EXC_UNIX_BAD_PIPE:
                    return SIGPIPE;
                case EXC_UNIX_ABORT:
                    return SIGABRT;
                case EXC_SOFT_SIGNAL:
                    return SIGKILL;
                default:
                    return 0;
            }
        default:
            return 0;
    }
}

static exception_mask_t maskForException(exception_type_t exc)
{
    // In mach/excepton_types.h, these are all set up as 1 << type
    return 1 << exc;
}

// mach_exception_raise, the message a port registered with EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES
// receives, and mach_exception_raise_identity_protected, the one for EXCEPTION_IDENTITY_PROTECTED |
// MACH_EXCEPTION_CODES. The handler reads no other message (isExceptionFromATrustedSender).
static const mach_msg_id_t kClassicRequestID = 2405;
static const mach_msg_id_t kIdentityProtectedRequestID = 2408;

static bool isClassicRequest(const ExceptionRequest *request) { return request->Head.msgh_id == kClassicRequestID; }

static exception_type_t requestException(const ExceptionRequest *request)
{
    return isClassicRequest(request) ? request->classic.exception : request->identityProtected.exception;
}

static const mach_exception_data_type_t *requestCode(const ExceptionRequest *request)
{
    return isClassicRequest(request) ? request->classic.code : request->identityProtected.code;
}

static mach_exception_code_t machCodeFromRequest(const ExceptionRequest *request)
{
    return (mach_exception_code_t)(requestCode(request)[0] & (mach_exception_data_type_t)MACH_ERROR_CODE_MASK);
}

static mach_exception_subcode_t machSubcodeFromRequest(const ExceptionRequest *request)
{
    return (mach_exception_subcode_t)(requestCode(request)[1] & (mach_exception_data_type_t)MACH_ERROR_CODE_MASK);
}

/** The excepting thread. The identity-protected message names it by kernel id, so this looks the
 * port up; the classic message carries the port itself. */
static thread_t requestThread(const ExceptionRequest *request)
{
    if (isClassicRequest(request)) {
        return request->classic.thread.name;
    }
    return ksmc_threadForID(mach_task_self(), request->identityProtected.threadID);
}

/** Whether the exception happened in this process. A child process inherits the task's exception
 * ports, so a child that faults sends its exception here too, and it is not ours to report. */
static bool isRequestFromThisTask(const ExceptionRequest *request)
{
    if (isClassicRequest(request)) {
        // With Developer Mode off the kernel sends read ports, but it swaps in the control ports when
        // the message lands in the task they belong to. Our own exception arrives as mach_task_self(),
        // and a child's never does.
        return request->classic.task.name == mach_task_self();
    }
    // A task can always get its own control port from its token; failing to means another task's.
    task_t task = TASK_NULL;
    if (task_identity_token_get_task_port(request->identityProtected.taskIdentityToken.name, TASK_FLAVOR_CONTROL,
                                          &task) != KERN_SUCCESS) {
        return false;
    }
    const bool isThisTask = task == mach_task_self();
    mach_port_deallocate(mach_task_self(), task);
    return isThisTask;
}

/** Whether a received message is one of the two exception messages, sent by the kernel or forwarded
 * by another handler in this process. Anything holding a send right to the port can send it anything,
 * and a child process inherits the task's exception ports and can fetch one. A message from anyone
 * else is not an exception, and the port names in it are only numbers its sender chose. */
static bool isExceptionFromATrustedSender(const ExceptionContext *ctx)
{
    const ExceptionRequest *request = ctx->request;
    if (request->Head.msgh_id != kClassicRequestID && request->Head.msgh_id != kIdentityProtectedRequestID) {
        return false;
    }
    // The kernel puts the trailer the receive asked for right after the message.
    const mach_msg_size_t trailerOffset = round_msg(request->Head.msgh_size);
    if (trailerOffset > ctx->requestSize - sizeof(mach_msg_audit_trailer_t)) {
        return false;
    }
    mach_msg_audit_trailer_t trailer;
    memcpy(&trailer, (const uint8_t *)request + trailerOffset, sizeof(trailer));
    if (trailer.msgh_trailer_size < sizeof(trailer)) {
        return false;
    }
    // The sender's pid, where audit_token_to_pid reads it (libbsm, which this library does not link).
    // The kernel sends its own messages with an all-zero token, and no process has pid 0.
    const pid_t sender = (pid_t)trailer.msgh_audit.val[5];
    return sender == 0 || sender == getpid();
}

/** Drop the port rights an exception message from another process brought in. */
static void releaseRequestRights(const ExceptionRequest *request)
{
    const task_t thisTask = mach_task_self();
    if (isClassicRequest(request)) {
        mach_port_deallocate(thisTask, request->classic.thread.name);
        mach_port_deallocate(thisTask, request->classic.task.name);
    } else {
        mach_port_deallocate(thisTask, request->identityProtected.taskIdentityToken.name);
    }
}

static bool canCurrentPortsHandleException(exception_type_t exc)
{
    const exception_mask_t matchingMask = maskForException(exc);
    const MachExceptionHandlerRestorePoint *ports =
        &g_state.contexts[g_state.currentRestorePoint].machExceptionHandlerRestorePoint;
    for (mach_msg_type_number_t i = 0; i < ports->count; i++) {
        if (MACH_PORT_VALID(ports->ports[i]) && (ports->masks[i] & matchingMask) != 0) {
            return true;
        }
    }
    return false;
}

static bool saveExceptionPortsRestorePoint(int contextIndex)
{
    MachExceptionHandlerRestorePoint *restorePoint = &g_state.contexts[contextIndex].machExceptionHandlerRestorePoint;
    kern_return_t kr =
        task_get_exception_ports(mach_task_self(), kInterestingExceptions, restorePoint->masks, &restorePoint->count,
                                 restorePoint->ports, restorePoint->behaviors, restorePoint->flavors);
    if (kr != KERN_SUCCESS) {
        MACH_ERROR(kr, "task_get_exception_ports");
        return false;
    }
    return true;
}

// Each port goes back with the behavior it was saved with. In an Enhanced Security process that
// inherited a port registered with a classic behavior (from a parent that set one, across spawn or
// exec), that restore is itself a violation and the kernel kills the process, after the report is
// written. Nothing cheap at crash time says whether this process is under the restrictions, so the
// restore is left as it is.
static bool restoreExceptionPorts(int restoreToIndex)
{
    KSLOG_DEBUG("Restoring exception ports to index %d: %s", restoreToIndex,
                g_state.contexts[restoreToIndex].threadName);

    g_state.currentRestorePoint = restoreToIndex;

    MachExceptionHandlerRestorePoint *restorePoint = &g_state.contexts[restoreToIndex].machExceptionHandlerRestorePoint;
    kern_return_t kr;
    for (mach_msg_type_number_t i = 0; i < restorePoint->count; i++) {
        if (restorePoint->masks[i] != 0) {
            kr = task_set_exception_ports(mach_task_self(), restorePoint->masks[i], restorePoint->ports[i],
                                          restorePoint->behaviors[i], restorePoint->flavors[i]);
            if (kr != KERN_SUCCESS) {
                MACH_ERROR(kr, "task_set_exception_ports");
                return false;
            }
        }
    }

    return true;
}

static bool restoreNextLevelExceptionPorts(ExceptionContext *ctx)
{
    return restoreExceptionPorts(ctx->contextIndex - 1);
}

static bool restoreOriginalExceptionPorts(void) { return restoreExceptionPorts(kContextIdxSystem); }

/** Simulate exc_server()
 * We don't actually want to run exc_server(), so instead just fill out the reply as if it had been run.
 * Note: You'll need to fill out RetCode yourself!
 */
static void simulatedExcServer(ExceptionRequest *request, ExceptionReply *reply)
{
    // XNU always replies with an ID 100 higher than the request ID.
    // See: https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/kern/ipc_kobject.c#L428
    const mach_msg_id_t xnu_reply_msg_increment = 100;

    reply->NDR.int_rep = 1;

    reply->Head.msgh_bits = MACH_MSGH_BITS_REMOTE(request->Head.msgh_bits);
    reply->Head.msgh_size = sizeof(*reply);
    reply->Head.msgh_remote_port = request->Head.msgh_remote_port;
    reply->Head.msgh_id = request->Head.msgh_id + xnu_reply_msg_increment;
}

static void deallocExceptionHandler(ExceptionContext *ctx)
{
    // If this context is handling an exception, let it finish and dealloc naturally.
    if (ctx->isHandlingException) {
        KSLOG_DEBUG("Thread %s: Still handling an exception, so not deallocating yet", ctx->threadName);
        return;
    }

    KSLOG_DEBUG("Thread %s: Deallocating exception handler", ctx->threadName);

    mach_port_t exceptionPort = ctx->exceptionPort;
    // Compared by pthread: on the handler's own thread posixThread reads as that thread or as 0, and
    // neither cancels. A machThread that read as 0 there would have cancelled the thread itself.
    pthread_t posixThread = ctx->posixThread;
    memset(ctx, 0, sizeof(*ctx));

    if (MACH_PORT_VALID(exceptionPort)) {
        // This port has both send and receive rights, which must be deallocated in separate steps.
        // https://github.com/apple-oss-distributions/xnu/blob/a1e26a70f38d1d7daa7b49b258e2f8538ad81650/doc/mach_ipc/guard_exceptions.md#port-right-mismanagement
        kern_return_t kr;
        mach_port_t thisTask = mach_task_self();
        mach_port_context_t context = 0;
        if ((kr = mach_port_get_context(thisTask, exceptionPort, &context)) != KERN_SUCCESS) {
            MACH_ERROR(kr, "mach_port_get_context");
        }
        if ((kr = mach_port_destruct(thisTask, exceptionPort, 0, context)) != KERN_SUCCESS) {
            MACH_ERROR(kr, "mach_port_destruct");
        }
        if ((kr = mach_port_deallocate(thisTask, exceptionPort)) != KERN_SUCCESS) {
            MACH_ERROR(kr, "mach_port_deallocate");
        }
    }
    if (posixThread != 0 && !pthread_equal(posixThread, pthread_self())) {
        pthread_cancel(posixThread);
    }
}

// ============================================================================
#pragma mark - Handler Primitives -
// ============================================================================

static kern_return_t waitForException(ExceptionContext *ctx)
{
    KSLOG_DEBUG("Thread %s: Waiting for mach exception", ctx->threadName);

    ctx->request->Head.msgh_local_port = ctx->exceptionPort;
    ctx->request->Head.msgh_size = ctx->requestSize;

    // The audit trailer says who sent the message (isExceptionFromATrustedSender). Without MACH_RCV_LARGE
    // the kernel destroys a message too large for the buffer instead of leaving it queued.
    const mach_msg_option_t options = MACH_RCV_MSG | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                                      MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    kern_return_t kr = mach_msg(&ctx->request->Head, options, 0, ctx->request->Head.msgh_size, ctx->exceptionPort,
                                MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    if (kr == KERN_SUCCESS) {
        KSLOG_DEBUG("Thread %s: Trapped mach exception code 0x%llx, subcode 0x%llx", ctx->threadName,
                    requestCode(ctx->request)[0], requestCode(ctx->request)[1]);
    } else {
        MACH_ERROR(kr, "mach_msg");
    }
    return kr;
}

static void sendExceptionReply(ExceptionContext *ctx, bool exceptionPortsCanHandleThisException)
{
    ExceptionReply reply = { 0 };
    simulatedExcServer(ctx->request, &reply);

    if (exceptionPortsCanHandleThisException) {
        KSLOG_DEBUG(
            "Thread %s: Replying KERN_SUCCESS so that the process will re-run the instruction "
            "that caused the fault, fail again, and call the original handlers",
            ctx->threadName);
        reply.RetCode = KERN_SUCCESS;
    } else {
        KSLOG_DEBUG(
            "Thread %s: Replying KERN_FAILURE so that the process won't try any further "
            "action from this exception raise, and just crash",
            ctx->threadName);
        reply.RetCode = KERN_FAILURE;
    }

    kern_return_t kr = mach_msg(&reply.Head, MACH_SEND_MSG, reply.Head.msgh_size, 0, MACH_PORT_NULL,
                                MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        MACH_ERROR(kr, "mach_msg");
    } else {
        KSLOG_DEBUG("Thread %s: Mach exception reply sent.", ctx->threadName);
    }
}

static void handleException(ExceptionContext *exceptionCtx)
{
    const thread_t thread = requestThread(exceptionCtx->request);
    KSCrash_MonitorContext *monitorCtx =
        g_state.callbacks.notify(thread, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true,
                                                                                   .isFatal = true,
                                                                                   .isCleanExit = false,
                                                                                   .shouldRecordAllThreads = true,
                                                                                   .shouldWriteReport = true });
    if (monitorCtx->requirements.shouldExitImmediately) {
        KSLOG_DEBUG("Thread %s: Should exit immediately, so returning", exceptionCtx->threadName);
        return;
    }

    KSLOG_DEBUG("Thread %s: Fetching machine state.", exceptionCtx->threadName);
    KSMachineContext machineContext = { 0 };
    monitorCtx->offendingMachineContext = &machineContext;
    kssc_initCursor(&exceptionCtx->stackCursor, NULL, NULL);
    bool stackOverflow = false;
    if (thread != MACH_PORT_NULL && ksmc_getContextForThread(thread, &machineContext, true)) {
        kssc_initWithUnwind(&exceptionCtx->stackCursor, KSSC_MAX_STACK_DEPTH, &machineContext);
        // The mach code correction below needs to know whether the stack overflowed, and that is
        // only knowable by walking. Stop as soon as the threshold is reached so this costs no
        // more than the old eager check, then rewind so the report writer walks from frame zero.
        while (!exceptionCtx->stackCursor.state.stackOverflow &&
               exceptionCtx->stackCursor.advanceCursor(&exceptionCtx->stackCursor)) {
        }
        stackOverflow = exceptionCtx->stackCursor.state.stackOverflow;
        exceptionCtx->stackCursor.resetCursor(&exceptionCtx->stackCursor);
        KSLOG_TRACE("Thread %s: Fault address %p, instruction address %p", exceptionCtx->threadName,
                    kscpu_faultAddress(&machineContext), kscpu_instructionAddress(&machineContext));
        if (requestException(exceptionCtx->request) == EXC_BAD_ACCESS) {
            monitorCtx->faultAddress = kscpu_faultAddress(&machineContext);
        } else {
            monitorCtx->faultAddress = kscpu_instructionAddress(&machineContext);
        }
    }

    KSLOG_DEBUG("Thread %s: Filling out context.", exceptionCtx->threadName);
    kscm_fillMonitorContext(monitorCtx, kscm_machexception_getAPI());
    monitorCtx->registersAreValid = true;
    monitorCtx->mach.type = requestException(exceptionCtx->request);
    monitorCtx->mach.code = machCodeFromRequest(exceptionCtx->request);
    monitorCtx->mach.subcode = machSubcodeFromRequest(exceptionCtx->request);
    if (monitorCtx->mach.code == KERN_PROTECTION_FAILURE && stackOverflow) {
        // A stack overflow should return KERN_INVALID_ADDRESS, but
        // when a stack blasts through the guard pages at the top of the stack,
        // it generates KERN_PROTECTION_FAILURE. Correct for this.
        monitorCtx->mach.code = KERN_INVALID_ADDRESS;
    }
    monitorCtx->signal.signum = signalForMachException(monitorCtx->mach.type, monitorCtx->mach.code);
    monitorCtx->stackCursor = &exceptionCtx->stackCursor;

    g_state.callbacks.handle(monitorCtx);
}

/** Unblock, for the whole process, the signals the kernel turns these exceptions into once the
 * handler declines them. abort() blocks every signal process-wide before raising SIGABRT (on Darwin,
 * sigprocmask applies to every thread), and a thread that faults meanwhile is handed a signal it
 * cannot take: it faults again and again and the process never exits. */
static void unblockExceptionSignals(void)
{
    sigset_t signals;
    sigemptyset(&signals);
    sigaddset(&signals, SIGILL);   // EXC_BAD_INSTRUCTION
    sigaddset(&signals, SIGTRAP);  // EXC_BREAKPOINT
    sigaddset(&signals, SIGFPE);   // EXC_ARITHMETIC
    sigaddset(&signals, SIGBUS);   // EXC_BAD_ACCESS
    sigaddset(&signals, SIGSEGV);  // EXC_BAD_ACCESS
    sigprocmask(SIG_UNBLOCK, &signals, NULL);
}

static void *exceptionHandlerThreadMain(void *data)
{
    ExceptionContext *ctx = (ExceptionContext *)data;
    pthread_setname_np(ctx->threadName);

    for (;;) {
        const kern_return_t kr = waitForException(ctx);
        if (kr == MACH_RCV_TOO_LARGE) {
            // Not an exception: the kernel's fit the buffer many times over. The kernel has destroyed it.
            KSLOG_DEBUG("Thread %s: Dropped an oversized message", ctx->threadName);
            continue;
        }
        const bool arrived = kr == KERN_SUCCESS || (kr & ~MACH_MSG_MASK) == MACH_RCV_BODY_ERROR;
        if (arrived && !isExceptionFromATrustedSender(ctx)) {
            // Nothing in it is read and no reply goes back, since no thread the kernel stopped waits on
            // one. mach_msg_destroy goes by the rights the kernel says the message carries, so it gives up
            // only those.
            KSLOG_DEBUG("Thread %s: Dropped a message that is not an exception", ctx->threadName);
            mach_msg_destroy(&ctx->request->Head);
            continue;
        }
        if (kr == KERN_SUCCESS && isRequestFromThisTask(ctx->request)) {
            break;
        }
        if (!arrived) {
            // Nothing usable arrived, so there is nothing to report or reply to, and the buffer may still
            // hold the last request, possibly one already declined. Returning alone would leave the
            // task's exception ports naming a port no thread reads, and the next fault would wait on it
            // forever. So the original ports go back, and destroying this port fails any message still
            // queued on it, which sends that fault on to the signal handler.
            KSLOG_DEBUG("Thread %s: Receive failed, stopping the handler", ctx->threadName);
            // Once the other handler has taken the monitor down, the ports may already belong to
            // someone registered since, so they are left alone then.
            if (g_state.installedState != KSCM_Uninstalled) {
                restoreOriginalExceptionPorts();
            }
            deallocExceptionHandler(ctx);
            // Stored last: a thread that sees it can take that this one is done with its context.
            g_state.installedState = KSCM_Uninstalled;
            return NULL;
        }
        // Another process's exception, or a body error: the header arrived but a port right in the
        // body did not fit in this task's port space, so whose exception it is cannot be checked. A
        // faulting thread waits on the reply either way: decline it and keep waiting for one of ours.
        KSLOG_DEBUG("Thread %s: Declining an exception that is not ours to report", ctx->threadName);
        releaseRequestRights(ctx->request);
        sendExceptionReply(ctx, false);
    }
    const exception_type_t exc = requestException(ctx->request);

    // At this point, an exception has occurred and we need to deal with it.
    // We start by restoring the ports for the next level exception handler
    // in case we crash while handling this exception.

    if (isEnabled(NULL)) {
        if (restoreNextLevelExceptionPorts(ctx)) {
            KSLOG_DEBUG("Thread %s: Handling mach exception %x", ctx->threadName, exc);
            ctx->isHandlingException = true;
            handleException(ctx);
            ctx->isHandlingException = false;
            KSLOG_DEBUG("Thread %s: Crash handling complete. Restoring original handlers.", ctx->threadName);
        } else {
            KSLOG_DEBUG("Thread %s: Could not set next level exception ports", ctx->threadName);
        }
    }

    // Regardless of whether we managed to deal with the exception or not,
    // we restore the original handlers and then send a suitable mach reply.
    KSLOG_DEBUG("Thread %s: Restoring original exception ports", ctx->threadName);
    g_state.installedState = KSCM_Uninstalled;
    restoreOriginalExceptionPorts();
    KSLOG_DEBUG("Thread %s: Replying to exception message", ctx->threadName);
    unblockExceptionSignals();
    sendExceptionReply(ctx, canCurrentPortsHandleException(exc));
    deallocExceptionHandler(ctx);

    return NULL;
}

static bool startNewExceptionHandler(int contextIndex, const char *threadName)
{
    ExceptionContext *ctx = &g_state.contexts[contextIndex];
    memset(ctx, 0, sizeof(*ctx));
    ctx->threadName = threadName;
    ctx->contextIndex = contextIndex;
    ctx->request = (ExceptionRequest *)ctx->requestBuffer;
    ctx->requestSize = sizeof(ctx->requestBuffer);

    const mach_port_t taskSelf = mach_task_self();
    kern_return_t kr = KERN_SUCCESS;

    KSLOG_DEBUG("Thread %s: Installing mach exception handler", ctx->threadName);

    kr = mach_port_allocate(taskSelf, MACH_PORT_RIGHT_RECEIVE, &ctx->exceptionPort);
    if (kr != KERN_SUCCESS) {
        MACH_ERROR(kr, "mach_port_allocate");
        goto onFailure;
    }

    kr = mach_port_insert_right(taskSelf, ctx->exceptionPort, ctx->exceptionPort, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) {
        MACH_ERROR(kr, "mach_port_insert_right");
        goto onFailure;
    }

    // Identity-protected, because a process under Enhanced Security's runtime platform
    // restrictions is killed (EXC_GUARD, SET_EXCEPTION_BEHAVIOR) for setting a behavior that
    // sends the receiver a task or thread port. The kernel requires MACH_EXCEPTION_CODES with it.
    // A handler installed after this one that forwards by building the message itself only
    // reaches us if it knows this behavior's format; one that knows only the classic formats
    // (PLCrashReporter's Mach mode) fails to forward, and the signal monitor reports the crash.
    kr = task_set_exception_ports(taskSelf, kInterestingExceptions, ctx->exceptionPort,
                                  (exception_behavior_t)(EXCEPTION_IDENTITY_PROTECTED | MACH_EXCEPTION_CODES),
                                  THREAD_STATE_NONE);
    if (kr == KERN_INVALID_ARGUMENT) {
        // Rosetta refuses the identity-protected behavior. xnu does not enforce the restriction on
        // translated processes, so the classic one is allowed there; the handler reads both.
        kr = task_set_exception_ports(taskSelf, kInterestingExceptions, ctx->exceptionPort,
                                      (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES),
                                      THREAD_STATE_NONE);
    }
    if (kr != KERN_SUCCESS) {
        MACH_ERROR(kr, "task_set_exception_ports");
        goto onFailure;
    }

    if (!saveExceptionPortsRestorePoint(contextIndex)) {
        goto onFailure;
    }

    if (pthread_create(&ctx->posixThread, NULL, exceptionHandlerThreadMain, (void *)ctx) != 0) {
        perror("pthread_create");
        goto onFailure;
    }
    pthread_detach(ctx->posixThread);
    ctx->machThread = pthread_mach_thread_np(ctx->posixThread);

    ksmc_addReservedThread(ctx->machThread);

    KSLOG_DEBUG("Thread %s: Mach exception handler installed on thread %d", ctx->threadName, ctx->machThread);
    return true;

onFailure:
    g_state.installedState = KSCM_FailedInstall;
    deallocExceptionHandler(ctx);
    return false;
}

static void install(void)
{
    KSCM_InstalledState expectedState = KSCM_NotInstalled;
    if (!atomic_compare_exchange_strong(&g_state.installedState, &expectedState, KSCM_Installed)) {
        return;
    }

    if (!saveExceptionPortsRestorePoint(kContextIdxSystem)) {
        KSLOG_ERROR("Could not save the original mach exception ports. Disabling the mach exception handler.");
        g_state.installedState = KSCM_FailedInstall;
        return;
    }

    g_state.contexts[0].threadName = "Original handlers";

    // Start the secondary handler first because all handlers will try to enable
    // the ports at the next lower index. If we start the primary first, the
    // secondary's ports would still be blank for a short while.
    if (startNewExceptionHandler(kContextIdxSecondary, kThreadSecondary)) {
        startNewExceptionHandler(kContextIdxPrimary, kThreadPrimary);
    }
}

// ============================================================================
#pragma mark - API -
// ============================================================================

static const char *monitorId(__unused void *context) { return "MachException"; }

static KSCrashMonitorFlag monitorFlags(__unused void *context)
{
    return KSCrashMonitorFlagAsyncSafe | KSCrashMonitorFlagDebuggerUnsafe;
}

static void setEnabled(bool enabled, __unused void *context)
{
    bool expectedState = !enabled;
    if (!atomic_compare_exchange_strong(&g_state.isEnabled, &expectedState, enabled)) {
        // We were already in the expected state
        return;
    }

    if (enabled) {
        install();
    }
}

static void addContextualInfoToEvent(__unused struct KSCrash_MonitorContext *eventContext, __unused void *context) {}

static void init(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    g_state.callbacks = *callbacks;
}

#endif

KSCrashMonitorAPI *kscm_machexception_getAPI(void)
{
    static KSCrashMonitorAPI api = { 0 };
    if (kscma_initAPI(&api)) {
#if KSCRASH_HAS_MACH
        api.init = init;
        api.monitorId = monitorId;
        api.monitorFlags = monitorFlags;
        api.setEnabled = setEnabled;
        api.isEnabled = isEnabled;
        api.addContextualInfoToEvent = addContextualInfoToEvent;
#endif
    }
    return &api;
}

/** Takes the monitor down completely, so that the next setEnabled(true) installs it afresh. Each
 * handler's port is destroyed, which ends its thread the way any failed receive does: the thread
 * puts the original ports back and frees its context. Call it with no exception being handled.
 *
 * @return false if a handler thread did not finish within five seconds.
 */
__attribute__((unused))  // For tests. Declared as extern in the test case.
bool kscm_machexception_testcode_uninstall(void)
{
#if KSCRASH_HAS_MACH
    // The primary first: its port is the one registered.
    static const int handlers[] = { kContextIdxPrimary, kContextIdxSecondary };
    for (size_t i = 0; i < sizeof(handlers) / sizeof(handlers[0]); i++) {
        const mach_port_t port = g_state.contexts[handlers[i]].exceptionPort;
        if (!MACH_PORT_VALID(port)) {
            continue;
        }
        // The thread reads the state when its receive fails and stores Uninstalled once it is done
        // with its context. Setting it back to Installed before each one is ended orders this
        // thread's earlier writes before that thread, and seeing its store orders the next install
        // after it.
        g_state.installedState = KSCM_Installed;
        mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        bool ended = false;
        for (int attempt = 0; attempt < 500 && !(ended = g_state.installedState == KSCM_Uninstalled); attempt++) {
            usleep(10000);
        }
        if (!ended) {
            return false;
        }
    }
    g_state.isEnabled = false;
    g_state.installedState = KSCM_NotInstalled;
    return true;
#else
    return true;
#endif
}
