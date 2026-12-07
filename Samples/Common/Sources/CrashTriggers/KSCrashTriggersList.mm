//
//  KSCrashTriggersList.mm
//
//  Created by Nikolay Volosatov on 2024-06-23.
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

#import "KSCrashTriggersList.h"

#import <cxxabi.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <signal.h>
#import <sys/mman.h>
#import <unistd.h>
#import <atomic>
#import <exception>
#import <stdexcept>
#import <thread>
#import "CrashCallback.h"
#import "KSCrashC.h"

NSString *const KSCrashSlowNextLaunchKey = @"KSCrashSampleSlowNextLaunch";
NSNotificationName const KSCrashTriggerStatusNotification = @"KSCrashTriggerStatusNotification";
NSString *const KSCrashTriggerStatusMessageKey = @"message";

static void postTriggerStatus(NSString *message)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:KSCrashTriggerStatusNotification
                                                            object:nil
                                                          userInfo:@ { KSCrashTriggerStatusMessageKey : message }];
    });
}

namespace sample_namespace
{
class Report
{
   public:
    static void crash() { throw std::runtime_error("C++ exception"); }
};
}  // namespace sample_namespace

@interface KSCrashTriggersList_TestNSExceptionSubclass : NSException
@end

@implementation KSCrashTriggersList_TestNSExceptionSubclass
@end

static void trigger_ns(void)
{
    NSException *exc = [NSException exceptionWithName:NSGenericException reason:@"Something broke" userInfo:nil];
    [exc raise];
}

static void trigger_cpp(void) { sample_namespace::Report::crash(); }

extern "C" __attribute__((noinline, disable_tail_calls)) void sampleRethrowOnWorker(const std::exception_ptr &exception)
{
    std::rethrow_exception(exception);
}

extern "C" __attribute__((noinline, disable_tail_calls)) void sampleRethrowOnBackgroundThread(void)
{
    try {
        sample_namespace::Report::crash();
    } catch (const std::runtime_error &) {
        throw;
    }
}

static void trigger_cpp_backgroundThread(void)
{
    std::thread t([]() { sample_namespace::Report::crash(); });
    t.join();
}

// Holds the dyld read lock while the C++ monitor's terminate handler runs. dyld calls an add-image callback with that
// lock held, so a thread blocked inside the callback keeps it.
//
// Three gotchas (and their solutions):
// 1. The initial throw also unwinds and, in turn, acquires that dyld lock (at least in the simulator). To only test
//    that rethrow doesn't deadlock (and not the initial throw), we must let the other thread acquire the lock after the
//    initial throw. For that reason the lock is taken from a terminate handler chained in front of the monitor's,
//    running after(!) the initial throw has unwound.
// 2. The lock inside the terminate handler can only be held for a bounded time, because otherwise the monitor would
//    wait indefinitely. So the add-image callback sleeps for 3 seconds, allowing the monitor to continue after it
//    returns (and releases the lock).
// 3. Xcode's thread performance checker interposes semaphore waits and symbolicates through dladdr, which also acquires
//    a dyld read lock. So, the terminate handler would sit out the hold before the monitor ever ran. For that reason,
//    the handoff spins on atomics rather than waiting on a semaphore.
static const unsigned kDyldLockHoldSeconds = 3;
static std::atomic<bool> g_takeDyldLock;
static std::atomic<bool> g_dyldLockHeld;
static std::terminate_handler g_monitorTerminateHandler;

static void holdDyldLock(const struct mach_header *, intptr_t)
{
    static bool held = false;
    if (held) {
        return;
    }
    held = true;
    g_dyldLockHeld = true;
    sleep(kDyldLockHoldSeconds);
}

static void terminateWhileDyldLockHeld()
{
    g_takeDyldLock = true;
    while (!g_dyldLockHeld) {
        usleep(1000);
    }
    g_monitorTerminateHandler();
}

static void trigger_cpp_whileDyldLockHeld(void)
{
    std::thread([]() {
        while (!g_takeDyldLock) {
            usleep(1000);
        }
        // Cannot be unregistered; harmless, the process is about to terminate.
        _dyld_register_func_for_add_image(holdDyldLock);
    }).detach();

    g_monitorTerminateHandler = std::set_terminate(terminateWhileDyldLockHeld);
    sample_namespace::Report::crash();
}

static void trigger_mach(void)
{
    volatile int *ptr = (int *)0x42;
    *ptr = 42;  // This will cause an EXC_BAD_ACCESS (SIGSEGV)
}

static void trigger_signal(void)
{
    abort();  // This will raise a SIGABRT signal
}

static void trigger_user_nonfatal(void)
{
    kscrash_reportUserException("User Exception", "My Reason", "My Language", "loc",
                                "[\"trace line 1\",\"trace line 2\"]", true, false);
}

static void trigger_user_fatalWithoutThreads(void)
{
    // Without the other threads recorded, none are suspended, so the report ends the
    // process through exit() and its exit callbacks run.
    kscrash_reportUserException("User Exception", "My Reason", "My Language", "loc",
                                "[\"trace line 1\",\"trace line 2\"]", false, true);
}

static void trigger_user_fatal(void)
{
    kscrash_reportUserException("User Exception", "My Reason", "My Language", "loc",
                                "[\"trace line 1\",\"trace line 2\"]", true, true);
}

extern "C" void KSStacktraceCheckCrash() __attribute__((disable_tail_calls));
NSString *const KSCrashStacktraceCheckFuncName = @"KSStacktraceCheckCrash";
void KSStacktraceCheckCrash() __attribute__((disable_tail_calls))
{
    NSException *exc = [NSException exceptionWithName:NSGenericException reason:@"Stacktrace Check" userInfo:nil];
    [exc raise];
}

NSString *const KSCrashNSExceptionStacktraceFuncName = @"exceptionWithStacktraceForException";

static void trigger_user_swiftAsync(void) { integrationTestSwiftAsyncTrigger(); }

@implementation KSCrashTriggersList

+ (void)trigger_nsException_genericNSException
{
    NSException *exc = [NSException exceptionWithName:NSGenericException reason:@"Test" userInfo:@{ @"a" : @"b" }];
    [exc raise];
}

+ (void)trigger_nsException_nsExceptionSubclass
{
    [[KSCrashTriggersList_TestNSExceptionSubclass exceptionWithName:@"TestNSExceptionSubclass"
                                                             reason:@"Subclass Test"
                                                           userInfo:nil] raise];
}

+ (void)trigger_nsException_nsArrayOutOfBounds
{
    NSArray *array = @[ @1, @2, @3 ];
    [array objectAtIndex:10];  // This will throw an NSRangeException
}

+ (void)trigger_nsException_user
{
    kscrash_reportNSException([NSException exceptionWithName:@"Custom Exception" reason:@"Custom reason" userInfo:NULL],
                              true, 0);
}

+ (void)trigger_cpp_runtimeException
{
    trigger_cpp();
}

+ (void)trigger_cpp_runtimeExceptionBackgroundThread
{
    trigger_cpp_backgroundThread();
}

+ (void)trigger_cpp_runtimeExceptionDyldLock
{
    trigger_cpp_whileDyldLockHeld();
}

+ (void)trigger_cpp_objcObjectException
{
    @throw @"Objective-C object exception";
}

+ (void)trigger_cpp_objcObjectExceptionAfterCaughtCpp
{
    // The C++ monitor must report the Objective-C object's throw site, not the earlier C++ throw.
    try {
        sample_namespace::Report::crash();
    } catch (...) {
    }
    NSString *exception = @"Objective-C object exception after caught C++";
    @throw exception;
}

+ (void)trigger_cpp_rethrowCaughtCpp
{
    try {
        sample_namespace::Report::crash();
    } catch (const std::runtime_error &) {
        throw;
    }
}

+ (void)trigger_cpp_rethrowCaughtCppBackgroundThread
{
    // The monitor is enabled on the main thread; the throw it must record happens on another one.
    std::thread t([] { sampleRethrowOnBackgroundThread(); });
    t.join();
}

+ (void)trigger_cpp_rethrowOnWorker
{
    std::exception_ptr saved;

    try {
        sample_namespace::Report::crash();
    } catch (const std::runtime_error &) {
        saved = std::current_exception();
    }

    std::thread worker([&saved] { sampleRethrowOnWorker(saved); });
    worker.join();  // The rethrow on the worker is fatal.
}

+ (void)trigger_cpp_releaseOnWorker
{
    struct Witness {
        int &calls;
        std::thread::id &destroyer;
        ~Witness()
        {
            ++calls;
            destroyer = std::this_thread::get_id();
        }
    };
    int calls = 0;
    std::thread::id destroyer;
    std::exception_ptr saved;

    try {
        throw Witness { calls, destroyer };
    } catch (const Witness &) {
        saved = std::current_exception();
    }
    if (calls != 0) {
        throw std::logic_error("exception destroyed while exception_ptr still owns it");
    }

    // Only the worker releases the last reference. Passing by reference avoids an extra exception_ptr copy.
    std::thread worker([&saved] { saved = nullptr; });
    auto expected = worker.get_id();
    worker.join();
    if (calls != 1 || destroyer != expected) {
        throw std::logic_error("expected one destructor call on releasing thread");
    }
}

+ (void)trigger_cpp_unhookedAfterCaughtCpp
{
    try {
        sample_namespace::Report::crash();
    } catch (...) {
        // The throw hook captured this stack. The app catches the exception here, so its stack must not
        // be attributed to the next throw.
    }

    // A library in the dyld shared cache can call __cxa_throw through a binding we can't replace.
    // Calling libc++abi directly simulates that path without relying on a particular system library to throw.
    void *abi = dlopen("/usr/lib/libc++abi.dylib", RTLD_NOW | RTLD_FIRST);
    using Throw = void (*)(void *, void *, void (*)(void *));
    auto runtimeThrow = abi ? reinterpret_cast<Throw>(dlsym(abi, "__cxa_throw")) : nullptr;
    if (!runtimeThrow) {
        abort();
    }

    // The app leaves this new exception uncaught on the same thread. The terminate handler sees it,
    // but the throw hook never did.
    void *storage = __cxxabiv1::__cxa_allocate_exception(sizeof(std::runtime_error));
    new (storage) std::runtime_error("fatal unhooked throw");
    runtimeThrow(storage, const_cast<std::type_info *>(&typeid(std::runtime_error)),
                 [](void *p) { static_cast<std::runtime_error *>(p)->~runtime_error(); });

    // __cxa_throw never returns, but keeping abort() after runtimeThrow() prevents a tail call
    // that would remove this trigger's frame from the crashed-thread backtrace.
    abort();
}

+ (void)trigger_cpp_terminateAfterCaughtCpp
{
    // After the caught exception's lifetime ends, bare terminate must report the terminate context.
    try {
        sample_namespace::Report::crash();
    } catch (...) {
    }
    std::terminate();
}

+ (void)trigger_cpp_terminateInsideCatch
{
    // The exception is still active when terminate runs, but its throw site has already been unwound off the
    // stack, so only the backtrace captured when it was thrown (the __cxa_throw hook) can name it.
    try {
        sample_namespace::Report::crash();
    } catch (...) {
        std::terminate();
    }
}

+ (void)trigger_mach_badAccess
{
    volatile int *ptr = (int *)0x42;
    *ptr = 42;  // This will cause an EXC_BAD_ACCESS (SIGSEGV)
}

+ (void)trigger_mach_badAccessDeadbeef
{
    // A plain load: on x86_64 macOS, objc takes an odd pointer for a tagged one, so messaging it does not fault.
    (void)*(volatile char *)0xDEADBEEF;
}

+ (void)trigger_mach_busError
{
    // Reading a file mapping past the end of its file. A misaligned store, the usual example,
    // does not fault on arm64 or x86_64.
    char path[PATH_MAX];
    strlcpy(path,
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"KSCrashBusError.XXXXXX"].fileSystemRepresentation,
            sizeof(path));
    int fd = mkstemp(path);
    unlink(path);
    volatile char *map = (volatile char *)mmap(NULL, (size_t)getpagesize(), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    (void)map[0];
}

+ (void)trigger_mach_illegalInstruction
{
    void (*funcPtr)() = (void (*)())0xDEADBEEF;
    funcPtr();  // This will cause an EXC_BAD_INSTRUCTION
}

+ (void)trigger_mach_forbiddenExceptionBehavior
{
    // An exception port whose behavior hands the receiver thread and task ports. Under Enhanced
    // Security's runtime platform restrictions the kernel kills the process right here (SIGKILL,
    // EXC_GUARD), before any handler runs. Anywhere else the call succeeds and nothing crashes,
    // and the ports it replaced are put straight back so later crashes still reach KSCrash.
    // tvOS and watchOS prohibit task_set_exception_ports, so there it does nothing.
#if !TARGET_OS_TV && !TARGET_OS_WATCH
    exception_mask_t masks[EXC_TYPES_COUNT];
    mach_port_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t count = EXC_TYPES_COUNT;
    if (task_get_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, masks, &count, ports, behaviors, flavors) !=
        KERN_SUCCESS) {
        count = 0;
    }

    mach_port_t port = MACH_PORT_NULL;
    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, port,
                             (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), THREAD_STATE_NONE);

    task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, MACH_PORT_NULL, EXCEPTION_DEFAULT,
                             THREAD_STATE_NONE);
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        task_set_exception_ports(mach_task_self(), masks[i], ports[i], behaviors[i], flavors[i]);
    }
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
#endif
}

+ (void)trigger_mach_badAccessWithSignalsBlocked
{
    // Block every signal for the whole process, as abort() does on its way to SIGABRT (on Darwin,
    // sigprocmask applies to every thread), then fault. The kernel turns the Mach exception into
    // SIGSEGV once the handler declines it; while SIGSEGV is blocked that signal cannot be
    // delivered, so unless the handler unblocks it the thread faults again forever and the app
    // never exits.
    sigset_t all;
    sigfillset(&all);
    sigprocmask(SIG_SETMASK, &all, NULL);
    volatile int *ptr = (int *)0x42;
    *ptr = 42;
}

+ (void)trigger_signal_abort
{
    abort();  // This will raise a SIGABRT signal
}

+ (void)trigger_signal_sigpipe
{
    raise(SIGPIPE);
}

+ (void)trigger_user_nonfatal
{
    trigger_user_nonfatal();
}

+ (void)trigger_user_fatalWithoutThreads
{
    trigger_user_fatalWithoutThreads();
}

+ (void)trigger_user_fatal
{
    trigger_user_fatal();
}

+ (void)trigger_user_swiftAsync
{
    trigger_user_swiftAsync();
}

+ (void)trigger_memory_oom
{
    // Allocate memory in 500 MiB chunks on a background queue until the
    // system kills us. Done off the main thread so the watchdog monitor
    // doesn't misclassify this as a hang.
    // Requires KSCRASH_SIM_MEMORY_TERMINATION_ENABLED=1 in the environment
    // so the simulator OOM simulation fires SIGKILL at terminal level.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        const size_t chunkSize = 500 * 1024 * 1024;  // 500 MiB
        NSMutableArray *chunks = [NSMutableArray array];
        while (true) {
            void *chunk = malloc(chunkSize);
            if (chunk == NULL) {
                break;
            }
            memset(chunk, 0xFF, chunkSize);
            [chunks addObject:[NSValue valueWithPointer:chunk]];
        }
    });
    // Keep main thread alive and responsive while background allocates.
    // SIGKILL will terminate the process before this expires.
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:100.0]];
}

+ (void)trigger_other_manyThreads
{
    NSUInteger const threadsCount = 1005;
    static NSMutableArray *allThreads = [NSMutableArray arrayWithCapacity:threadsCount + 1];

    for (NSUInteger idx = 0; idx < threadsCount; ++idx) {
        NSThread *thread = [[NSThread alloc] initWithBlock:^{
            // Sleep forever by making short "sleep" calls
            while (YES) {
                [NSThread sleepForTimeInterval:0.01];
            }
        }];
        [thread start];
        [allThreads addObject:thread];
    }

    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        // Sleep 100ms to ensure other threads are running
        [NSThread sleepForTimeInterval:0.1];

        // And then actually crash (specifically in the last thread)
        KSStacktraceCheckCrash();
    }];
    [thread start];
    [allThreads addObject:thread];
}

+ (void)trigger_other_stackOverflow
{
    [self trigger_other_stackOverflow];
}

+ (void)trigger_other_watchdogTimeoutTermination
{
    // Schedule a SIGKILL from a background queue to terminate the app
    // while the main thread is hung, simulating a watchdog termination
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                       kill(getpid(), SIGKILL);
                   });

    // Block the main thread to trigger hang detection
    // The watchdog monitor should detect this and record a hang report
    [NSThread sleepForTimeInterval:100.0];
}

+ (void)trigger_other_hangThenExit
{
    // Block the main thread past the watchdog's threshold, then exit normally without
    // the run loop turning again, as a slow quit does: the hang is still in progress
    // when the process ends. Long enough for a slow simulator to have written the
    // hang's report: one still being written at exit is not removed.
    [NSThread sleepForTimeInterval:3.0];
    exit(0);
}

+ (void)trigger_other_appHang
{
    // Block the main thread long enough for the watchdog to detect a hang
    // (threshold is 250ms), then spin the run loop so the BeforeWaiting
    // observer fires and finalizes the recovered hang report in-place.
    [NSThread sleepForTimeInterval:2.0];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
}

+ (void)trigger_other_sigkill
{
    kill(getpid(), SIGKILL);
}

+ (void)trigger_other_exit
{
    exit(0);
}

+ (void)trigger_other_watchdogTimeoutWithException
{
    // Throw from a background thread well past the watchdog's 250ms
    // threshold, so the exception occurs while the main thread is
    // definitely hanging, and after the hang's report has been written
    // on a slow simulator too: the tests read that report, and a crash
    // in the middle of writing it leaves a torn file. Timed rather than
    // callback-driven: the hang event slot belongs to the framework's
    // hang hub.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                       NSException *exc = [NSException exceptionWithName:NSGenericException
                                                                  reason:@"Exception during hang"
                                                                userInfo:nil];
                       [exc raise];
                   });

    // Block the main thread to trigger hang detection
    [NSThread sleepForTimeInterval:100.0];
}

#define TRIGGER_MULTIPLE(TYPE_A, TYPE_B)                                                               \
    setIntegrationTestIsWritingReportCallback(                                                         \
        ^(const KSCrash_ExceptionHandlingPlan *const plan, const struct KSCrashReportWriter *writer) { \
            if (!plan->crashedDuringExceptionHandling) {                                               \
                trigger_##TYPE_B();                                                                    \
            }                                                                                          \
        });                                                                                            \
    trigger_##TYPE_A()

+ (void)trigger_multiple_mach_mach
{
    TRIGGER_MULTIPLE(mach, mach);
}
+ (void)trigger_multiple_mach_signal
{
    TRIGGER_MULTIPLE(mach, signal);
}
+ (void)trigger_multiple_mach_cpp
{
    TRIGGER_MULTIPLE(mach, cpp);
}
+ (void)trigger_multiple_mach_ns
{
    TRIGGER_MULTIPLE(mach, ns);
}
+ (void)trigger_multiple_mach_user
{
    TRIGGER_MULTIPLE(mach, user_nonfatal);
}

+ (void)trigger_multiple_signal_mach
{
    TRIGGER_MULTIPLE(signal, mach);
}
+ (void)trigger_multiple_signal_signal
{
    TRIGGER_MULTIPLE(signal, signal);
}
+ (void)trigger_multiple_signal_cpp
{
    TRIGGER_MULTIPLE(signal, cpp);
}
+ (void)trigger_multiple_signal_ns
{
    TRIGGER_MULTIPLE(signal, ns);
}
+ (void)trigger_multiple_signal_user
{
    TRIGGER_MULTIPLE(signal, user_nonfatal);
}

+ (void)trigger_multiple_cpp_mach
{
    TRIGGER_MULTIPLE(cpp, mach);
}
+ (void)trigger_multiple_cpp_signal
{
    TRIGGER_MULTIPLE(cpp, signal);
}
+ (void)trigger_multiple_cpp_cpp
{
    TRIGGER_MULTIPLE(cpp, cpp);
}
+ (void)trigger_multiple_cpp_ns
{
    TRIGGER_MULTIPLE(cpp, ns);
}
+ (void)trigger_multiple_cpp_user
{
    TRIGGER_MULTIPLE(cpp, user_nonfatal);
}

+ (void)trigger_multiple_ns_mach
{
    TRIGGER_MULTIPLE(ns, mach);
}
+ (void)trigger_multiple_ns_signal
{
    TRIGGER_MULTIPLE(ns, signal);
}
+ (void)trigger_multiple_ns_cpp
{
    TRIGGER_MULTIPLE(ns, cpp);
}
+ (void)trigger_multiple_ns_ns
{
    TRIGGER_MULTIPLE(ns, ns);
}
+ (void)trigger_multiple_ns_user
{
    TRIGGER_MULTIPLE(ns, user_nonfatal);
}

+ (void)trigger_multiple_user_mach
{
    TRIGGER_MULTIPLE(user_fatal, mach);
}
+ (void)trigger_multiple_user_signal
{
    TRIGGER_MULTIPLE(user_fatal, signal);
}
+ (void)trigger_multiple_user_cpp
{
    TRIGGER_MULTIPLE(user_fatal, cpp);
}
+ (void)trigger_multiple_user_ns
{
    TRIGGER_MULTIPLE(user_fatal, ns);
}
+ (void)trigger_multiple_user_user
{
    TRIGGER_MULTIPLE(user_fatal, user_nonfatal);
}

#pragma mark - MetricKit diagnostics

// These do not crash. Each pushes the process past a limit the OS enforces, so MetricKit
// delivers the matching diagnostic on a later launch.

+ (void)trigger_metricKit_cpuSpin
{
    // Every core busy on background queues, far beyond the CPU monitor's limit, with the
    // main thread left free so the watchdog does not see a hang.
    NSUInteger cores = [NSProcessInfo processInfo].activeProcessorCount;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 90.0;
    dispatch_group_t group = dispatch_group_create();
    postTriggerStatus(@"CPU spin running for 90 s, keep the app in the foreground");
    for (NSUInteger i = 0; i < cores; i++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            volatile uint64_t sink = 0;
            while (CFAbsoluteTimeGetCurrent() < deadline) {
                for (int j = 0; j < 100000; j++) {
                    sink += (uint64_t)j * 2654435761u;
                }
            }
        });
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        postTriggerStatus(@"CPU spin finished, safe to continue");
    });
}

+ (void)trigger_metricKit_diskWrites
{
    // Rewrites one 64 MiB file 80 times, syncing each pass, so 5 GiB of file pages are dirtied
    // without the file growing past 64 MiB. The limit is 1 GiB a day, and the OS raises it to
    // 4 GiB after a violation, so 5 GiB still trips it on a second run the same day.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        const size_t chunkSize = 64 * 1024 * 1024;
        const int passes = 80;
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"metrickit-disk-writes.bin"];
        int fd = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_TRUNC, 0600);
        if (fd < 0) {
            postTriggerStatus(@"Disk writes could not open the temp file");
            return;
        }
        uint8_t *buffer = (uint8_t *)malloc(chunkSize);
        int pass = 0;
        for (; pass < passes && buffer != NULL; pass++) {
            memset(buffer, pass, chunkSize);
            if (pwrite(fd, buffer, chunkSize, 0) != (ssize_t)chunkSize) {
                break;
            }
            fsync(fd);
            postTriggerStatus([NSString stringWithFormat:@"Disk writes: pass %d of %d", pass + 1, passes]);
        }
        free(buffer);
        close(fd);
        unlink(path.fileSystemRepresentation);
        postTriggerStatus(pass == passes ? @"Disk writes finished, safe to continue"
                                         : [NSString stringWithFormat:@"Disk writes stopped after %d passes", pass]);
    });
}

+ (void)trigger_metricKit_slowNextLaunch
{
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:KSCrashSlowNextLaunchKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    exit(0);
}

@end
