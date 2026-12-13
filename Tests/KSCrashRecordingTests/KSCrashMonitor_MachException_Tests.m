//
//  KSCrashMonitor_MachException_Tests.m
//
//  Created by Alexander Cohen on 2026-10-03.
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

#import <XCTest/XCTest.h>

#import "KSCrashMonitorContext.h"
#import "KSCrashMonitor_MachException.h"
#import "KSDebug.h"
#import "KSSystemCapabilities.h"

#if KSCRASH_HAS_MACH
#import <mach/mach.h>
#import <signal.h>
#import <stdatomic.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

typedef struct {
    exception_mask_t masks[EXC_TYPES_COUNT];
    mach_port_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t count;
} ExceptionPorts;

static const exception_mask_t kMonitoredExceptions =
    EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_SOFTWARE | EXC_MASK_BREAKPOINT;

static kern_return_t getExceptionPorts(ExceptionPorts *ports)
{
    *ports = (ExceptionPorts) { .count = EXC_TYPES_COUNT };
    return task_get_exception_ports(mach_task_self(), kMonitoredExceptions, ports->masks, &ports->count, ports->ports,
                                    ports->behaviors, ports->flavors);
}

static bool isTranslated(void)
{
    int translated = 0;
    size_t size = sizeof(translated);
    return sysctlbyname("sysctl.proc_translated", &translated, &size, NULL, 0) == 0 && translated == 1;
}

static bool sameExceptionPorts(const ExceptionPorts *a, const ExceptionPorts *b)
{
    if (a->count != b->count) {
        return false;
    }
    for (mach_msg_type_number_t i = 0; i < a->count; i++) {
        if (a->masks[i] != b->masks[i] || a->ports[i] != b->ports[i] || a->behaviors[i] != b->behaviors[i] ||
            a->flavors[i] != b->flavors[i]) {
            return false;
        }
    }
    return true;
}

extern bool kscm_machexception_testcode_uninstall(void);

// The suite installs the monitor once and takes it down again when it is done, so a later suite finds
// it not installed. A test that takes it down itself installs it again.
static bool g_installed;
static ExceptionPorts g_runnerPorts;

// Every exception the handler takes on is counted and then dropped (shouldExitImmediately), so a
// handler that wrongly took one on fails an assertion instead of writing a report.
static atomic_int g_notifyCount;
static KSCrash_MonitorContext g_context;

static KSCrash_MonitorContext *countingNotify(__unused thread_t offendingThread,
                                              KSCrash_ExceptionHandlingRequirements requirements)
{
    atomic_fetch_add(&g_notifyCount, 1);
    memset(&g_context, 0, sizeof(g_context));
    g_context.requirements = requirements;
    g_context.requirements.shouldExitImmediately = true;
    return &g_context;
}

static void installMonitor(void)
{
    getExceptionPorts(&g_runnerPorts);
    static KSCrash_ExceptionHandlerCallbacks callbacks = { .notify = countingNotify };
    KSCrashMonitorAPI *api = kscm_machexception_getAPI();
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);
}

#if !TARGET_OS_TV && !TARGET_OS_WATCH
/** Faults in a child process, which inherits this task's exception ports, and waits for it to die. */
static bool faultInAChildProcess(void)
{
    pid_t child = fork();
    if (child == 0) {
        // Default actions, so a sanitizer's handler in the child does not report the fault the test means.
        signal(SIGSEGV, SIG_DFL);
        signal(SIGBUS, SIG_DFL);
        *(volatile int *)0x42 = 1;
        _exit(0);
    }
    int status = 0;
    return child > 0 && waitpid(child, &status, 0) == child;
}

// mach_exception_raise's request, as mach_exc.defs lays it out.
#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t head;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t codeCount;
    mach_exception_data_type_t code[2];
} ClassicMessage;
#pragma pack(pop)
#endif
#endif

@interface KSCrashMonitor_MachException_Tests : XCTestCase
@end

@implementation KSCrashMonitor_MachException_Tests

#if KSCRASH_HAS_MACH

+ (void)setUp
{
    [super setUp];
    // Installing would replace a debugger's exception ports, and a monitor another suite has enabled is
    // not this suite's to take down.
    if (ksdebug_isBeingTraced() || kscm_machexception_getAPI()->isEnabled(NULL)) {
        return;
    }
    // Disabling the monitor leaves its handlers installed with the ports registered to them, so a suite
    // that installed KSCrash and then disabled every monitor leaves them behind, and the install below
    // would find the monitor installed and do nothing. Taking them down first puts the runner's own
    // ports back, which are the ones the tests expect to see again.
    if (!kscm_machexception_testcode_uninstall()) {
        return;
    }
    installMonitor();
    g_installed = true;
}

+ (void)tearDown
{
    if (g_installed) {
        kscm_machexception_testcode_uninstall();
        g_installed = false;
    }
    [super tearDown];
}

- (void)setUp
{
    [super setUp];
    if (!g_installed) {
        XCTSkip(@"The Mach monitor is not this suite's to install: under a debugger it would replace the "
                @"debugger's exception ports, or another suite has it enabled, or the handlers an earlier "
                @"install left behind did not come down");
    }
}

// A process with Enhanced Security's additional runtime platform restrictions is killed with
// EXC_GUARD (SET_EXCEPTION_BEHAVIOR) the moment it sets an exception port whose behavior hands the
// receiver a task or thread port, so the monitor must register an identity-protected one. Rosetta
// refuses that behavior and does not enforce the restriction, so there it falls back to the classic one.
- (void)testInstallsWithAnIdentityProtectedBehavior
{
    ExceptionPorts installed;
    XCTAssertEqual(getExceptionPorts(&installed), KERN_SUCCESS);
    const uint32_t expected = (uint32_t)(isTranslated() ? EXCEPTION_DEFAULT : EXCEPTION_IDENTITY_PROTECTED);
    XCTAssertGreaterThan(installed.count, 0u);
    for (mach_msg_type_number_t i = 0; i < installed.count; i++) {
        XCTAssertTrue(MACH_PORT_VALID(installed.ports[i]), @"mask 0x%x has no handler", installed.masks[i]);
        const uint32_t behavior = (uint32_t)installed.behaviors[i];
        XCTAssertEqual(behavior & ~MACH_EXCEPTION_MASK, expected, @"mask 0x%x", installed.masks[i]);
        XCTAssertTrue(behavior & MACH_EXCEPTION_CODES, @"mask 0x%x", installed.masks[i]);
    }
}

#if !TARGET_OS_TV && !TARGET_OS_WATCH
// A child inherits the task's exception ports, so its exceptions arrive at this process's handler.
// They are not this process's crashes: the handler must decline them and stay installed.
- (void)testDeclinesExceptionsFromAChildProcess
{
    const int notifiesBefore = atomic_load(&g_notifyCount);
    XCTAssertTrue(faultInAChildProcess());

    XCTAssertEqual(atomic_load(&g_notifyCount), notifiesBefore, @"The child's exception was handled as ours");
    ExceptionPorts after;
    XCTAssertEqual(getExceptionPorts(&after), KERN_SUCCESS);
    for (mach_msg_type_number_t i = 0; i < after.count; i++) {
        XCTAssertTrue(MACH_PORT_VALID(after.ports[i]), @"mask 0x%x lost its handler", after.masks[i]);
    }
}

// A child can fetch a send right to the handler's port and send it anything. A message from it that
// claims to be this task's exception must not be reported, and the handler stays installed.
- (void)testDoesNotTakeAMessageFromAnotherProcessForAnException
{
    ExceptionPorts before;
    XCTAssertEqual(getExceptionPorts(&before), KERN_SUCCESS);
    ClassicMessage message = {
        .head = { .msgh_size = sizeof(message), .msgh_id = 2405 },
        .task = { .name = mach_task_self() },
        .exception = EXC_BAD_ACCESS,
        .codeCount = 2,
    };
    const int notifiesBefore = atomic_load(&g_notifyCount);
    pid_t child = fork();
    if (child == 0) {
        signal(SIGSEGV, SIG_DFL);
        signal(SIGBUS, SIG_DFL);
        ExceptionPorts ports;
        if (getExceptionPorts(&ports) == KERN_SUCCESS && ports.count > 0) {
            message.head.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
            message.head.msgh_remote_port = ports.ports[0];
            mach_msg(&message.head, MACH_SEND_MSG, sizeof(message), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE,
                     MACH_PORT_NULL);
        }
        // The handler takes messages in order, so once this fault has been dealt with it is past the message.
        *(volatile int *)0x42 = 1;
        _exit(0);
    }
    int status = 0;
    XCTAssertEqual(waitpid(child, &status, 0), child);

    XCTAssertEqual(atomic_load(&g_notifyCount), notifiesBefore,
                   @"A message from another process was handled as an exception");
    ExceptionPorts after;
    XCTAssertEqual(getExceptionPorts(&after), KERN_SUCCESS);
    XCTAssertTrue(sameExceptionPorts(&after, &before), @"The handler did not stay installed");
}
#endif

// A receive that delivers no message leaves the buffer holding the last request, here a child's that
// was already declined. The handler must not take it for an exception: it gives the original ports
// back and ends. Destroying the handlers' ports is one such failure, and the monitor installs again
// afterwards.
- (void)testFailedReceiveIsNotHandledAsAnException
{
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    XCTAssertTrue(faultInAChildProcess());
#endif
    const int notifiesBefore = atomic_load(&g_notifyCount);
    XCTAssertTrue(kscm_machexception_testcode_uninstall(), @"A handler thread did not end");

    XCTAssertEqual(atomic_load(&g_notifyCount), notifiesBefore, @"A failed receive was handled as an exception");
    ExceptionPorts after;
    XCTAssertEqual(getExceptionPorts(&after), KERN_SUCCESS);
    XCTAssertTrue(sameExceptionPorts(&after, &g_runnerPorts), @"The original exception ports did not come back");

    installMonitor();
    XCTAssertTrue(kscm_machexception_getAPI()->isEnabled(NULL), @"The monitor did not install again");
}

#endif

@end
