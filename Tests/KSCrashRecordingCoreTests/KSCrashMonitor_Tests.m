//
//  KSCrashMonitor_Tests.m
//
//  Created by Karl Stenerud on 2013-03-09.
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
#import <objc/runtime.h>
#import <stdatomic.h>
#import <string.h>

#import "KSCrashExceptionHandlingPlan+Private.h"
#import "KSCrashMonitor.h"
#import "KSCrashMonitorHelper.h"
#import "KSDebug.h"
#import "MonitorTestControl.h"

@interface KSCrashMonitor_Tests : XCTestCase
@end

@implementation KSCrashMonitor_Tests

#pragma mark - Dummy monitors -

// First monitor
static _Atomic bool g_dummyRunning = false;
static _Atomic bool g_dummyRunContextReady = false;
static const char *const g_eventID = "TestEventID";
static const char *g_copiedEventID = NULL;
static const char *g_dummyResultReportId = "4C1B2F3E-0000-4000-8000-000000000001";

static KSCrash_ExceptionHandlerCallbacks dummyExceptionHandlerCallbacks;
static void dummyInit(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    dummyExceptionHandlerCallbacks = *callbacks;
}

static bool dummyOnInstall(__unused void *context)
{
    g_dummyRunning = true;
    return true;
}
static void dummyOnUninstall(__unused void *context) { g_dummyRunning = false; }
static void dummyAddContextualInfoToEvent(struct KSCrash_MonitorContext *eventContext, __unused void *context)
{
    if (eventContext != NULL) {
        strncpy(eventContext->eventID, g_eventID, sizeof(eventContext->eventID));
    }
}

static void dummyNotifyRunContextReady(__unused void *context) { g_dummyRunContextReady = true; }

// Second monitor
static KSCrash_ExceptionHandlerCallbacks secondDummyExceptionHandlerCallbacks;
static void secondDummyInit(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    secondDummyExceptionHandlerCallbacks = *callbacks;
}

static bool g_secondDummyRunning = false;
// static const char *const g_secondEventID = "SecondEventID";

static bool secondDummyOnInstall(__unused void *context)
{
    g_secondDummyRunning = true;
    return true;
}
static void secondDummyOnUninstall(__unused void *context) { g_secondDummyRunning = false; }

static KSCrashMonitorAPI g_dummyMonitor = {};
static KSCrashMonitorAPI g_secondDummyMonitor = {};

#pragma mark - Tests -

static BOOL g_exceptionHandled = NO;
static BOOL g_finalizeCalled = NO;
static char g_finalizedReportId[KSID_SIZE] = "";

static void myEventCallback(struct KSCrash_MonitorContext *context, KSCrash_ReportResult *result)
{
    if (result) {
        strlcpy(result->reportId, g_dummyResultReportId, sizeof(result->reportId));
    }
    g_exceptionHandled = YES;
    g_copiedEventID = strdup(context->eventID);
}

static void myFinalizeCallback(__unused struct KSCrash_MonitorContext *context, const KSCrash_ReportResult *result)
{
    g_finalizeCalled = YES;
    strlcpy(g_finalizedReportId, result->reportId, sizeof(g_finalizedReportId));
}

extern void kscm_testcode_resetState(void);
struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;
extern bool kscm_testcode_isHandlingFatalException(void);
extern void kscm_testcode_clearHandlingFatalException(void);
extern void kscmr_testcode_setMisuseAsserts(bool asserts);

- (void)setUp
{
    [super setUp];
    // First monitor
    memset(&g_dummyMonitor, 0, sizeof(g_dummyMonitor));
    free((void *)g_copiedEventID);
    g_copiedEventID = NULL;
    g_dummyMonitor.init = dummyInit;
    g_dummyMonitor.monitorId = "Dummy Monitor";
    g_dummyMonitor.flags = KSCrashMonitorFlagAsyncSafe;
    g_dummyMonitor.onInstall = dummyOnInstall;
    g_dummyMonitor.onUninstall = dummyOnUninstall;
    g_dummyMonitor.addContextualInfoToEvent = dummyAddContextualInfoToEvent;
    g_dummyMonitor.notifyRunContextReady = dummyNotifyRunContextReady;
    g_dummyRunning = false;
    g_dummyRunContextReady = false;
    g_exceptionHandled = NO;
    // Second monitor
    memset(&g_secondDummyMonitor, 0, sizeof(g_secondDummyMonitor));
    g_secondDummyMonitor.init = secondDummyInit;
    g_secondDummyMonitor.monitorId = "Second Dummy Monitor";
    g_secondDummyMonitor.onInstall = secondDummyOnInstall;
    g_secondDummyMonitor.onUninstall = secondDummyOnUninstall;
    g_secondDummyRunning = false;

    g_savedMonitorState = kscm_testcode_saveState();
    kscm_testcode_resetState();
}

- (void)tearDown
{
    kscm_testcode_restoreState(g_savedMonitorState);
    // Tests here notify events they never hand to the handler, which leaves the process-global
    // count of reports in flight raised. It outlives this suite: other bundles sharing the
    // process then have every event that yields to a report in flight refused. This clears it,
    // along with the fatal flag these tests set, which nothing reads. Not resetState, which
    // also wipes the registered monitors and the pipeline callbacks and would leave later
    // suites with no monitor system.
    kscm_testcode_clearHandlingFatalException();
    [super tearDown];
}

- (bool)cstringIsEqual:(const char *)a to:(const char *)b
{
    return strcmp(a, b) == 0;
}

- (dispatch_group_t)startThreads:(int)count withBlock:(void (^)(void))block
{
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < count; i++) {
        dispatch_group_enter(group);
        NSThread *thread = [[NSThread alloc] initWithBlock:^{
            block();
            dispatch_group_leave(group);
        }];
        thread.qualityOfService = NSQualityOfServiceUserInteractive;
        [thread start];
    }
    return group;
}

- (long)waitForGroup:(dispatch_group_t)group timeout:(NSTimeInterval)timeout
{
    return dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
}

#pragma mark - Monitor Registry Tests

// Make sure the registry is hooked up properly.

- (void)testAddingAndActivatingMonitors
{
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor), @"Monitor should be successfully added.");
    kscm_installMonitors();
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after activation.");
}

- (void)testNotifyRunContextReadyFiresCallback
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    XCTAssertFalse(g_dummyRunContextReady, @"Post-system-enable should not have fired yet.");
    kscm_notifyRunContextReady();
    XCTAssertTrue(g_dummyRunContextReady, @"Post-system-enable callback should have fired.");
}

- (void)testNotifyRunContextReadySkipsMonitorsThatAreNotRunning
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    // Don't enable — monitor stays disabled
    XCTAssertFalse(g_dummyRunning);
    kscm_notifyRunContextReady();
    XCTAssertFalse(g_dummyRunContextReady, @"Disabled monitors should not receive post-system-enable.");
}

- (void)testDisablingAllMonitors
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running before the uninstall.");
    monitortest_uninstallAll();  // Uninstall all monitors
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after uninstalling all.");
}

- (void)testAddMonitorWithNullAPI
{
    XCTAssertFalse(kscm_addPluginMonitor(NULL), @"Adding a NULL monitor should return false.");
    kscm_installMonitors();
    // No assertion needed, just verifying no crash occurred
}

- (void)testRemovingMonitor
{
    // Add the dummy monitor first
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor), @"Monitor should be successfully added.");
    kscm_installMonitors();
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after adding.");

    // Remove the dummy monitor
    monitortest_remove("Dummy Monitor");
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after removal.");
    XCTAssertEqual(kscm_getMonitor("Dummy Monitor"), NULL);
}

#pragma mark - The monitors are fixed once enabled

- (void)testNoMonitorIsAddedOnceTheMonitorsAreInstalled
{
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    XCTAssertTrue(kscm_installMonitors());

    // The refusal asserts in debug builds; the seam turns that off for this test.
    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscm_addPluginMonitor(&g_secondDummyMonitor));
    XCTAssertFalse(kscm_addBuiltInMonitor(&g_secondDummyMonitor));
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertEqual(kscm_getMonitor("Second Dummy Monitor"), NULL);
    XCTAssertFalse(g_secondDummyRunning);
}

- (void)testTheMonitorsAreInstalledOnce
{
    g_dummyMonitor.flags = KSCrashMonitorFlagAsyncSafe | KSCrashMonitorFlagDebuggerUnsafe;
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_secondDummyMonitor));
    XCTAssertTrue(kscm_installMonitors());
    // Stopped behind the system's back, so a second pass would have something to start.
    g_secondDummyRunning = false;

    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscm_installMonitors(), @"a second pass is refused");
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertFalse(g_secondDummyRunning, @"the refused pass started nothing");
}

- (void)testATestCanStillAddOnceTheMonitorsAreInstalled
{
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    XCTAssertTrue(kscm_installMonitors());

    XCTAssertTrue(monitortest_addPlugin(&g_secondDummyMonitor));
    XCTAssertNotEqual(kscm_getMonitor("Second Dummy Monitor"), NULL);

    // The seam is the one way in: the monitors are as fixed after it as before.
    monitortest_remove("Second Dummy Monitor");
    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscm_addPluginMonitor(&g_secondDummyMonitor));
    kscmr_testcode_setMisuseAsserts(true);
}

- (void)testAFailedInstallTakesBackEveryMonitorItAdded
{
    // Nothing is enabled yet, which is where an install fails.
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    XCTAssertTrue(kscm_addPluginMonitor(&g_secondDummyMonitor));

    kscm_removeAllMonitors();

    XCTAssertEqual(kscm_getMonitor("Dummy Monitor"), NULL);
    XCTAssertEqual(kscm_getMonitor("Second Dummy Monitor"), NULL);
}

- (void)testRunningMonitorsAreNotRemoved
{
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    XCTAssertTrue(kscm_addPluginMonitor(&g_secondDummyMonitor));
    XCTAssertTrue(kscm_installMonitors());

    kscmr_testcode_setMisuseAsserts(false);
    kscm_removeAllMonitors();
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertNotEqual(kscm_getMonitor("Dummy Monitor"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("Second Dummy Monitor"), NULL);
    XCTAssertTrue(g_dummyRunning);
    XCTAssertTrue(kscm_isMonitorRunning("Second Dummy Monitor"));
}

static bool neverStarts(__unused void *context) { return false; }

- (void)testAPassThatStartsNoMonitorThatCountsLeavesNothingRunning
{
    // A built-in that cannot start, and a plugin that can. A plugin does not count toward the
    // pass's result, so the pass fails, and a failed pass must not leave the plugin running:
    // the install that asked is about to take every monitor back out.
    g_dummyMonitor.onInstall = neverStarts;
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    g_secondDummyMonitor.flags = KSCrashMonitorFlagPlugin;
    XCTAssertTrue(kscm_addPluginMonitor(&g_secondDummyMonitor));

    XCTAssertFalse(kscm_installMonitors());

    XCTAssertFalse(g_secondDummyRunning, @"the plugin was stopped again");
    XCTAssertFalse(kscm_isMonitorRunning("Second Dummy Monitor"));
    kscm_removeAllMonitors();
    XCTAssertEqual(kscm_getMonitor("Second Dummy Monitor"), NULL);
    XCTAssertEqual(kscm_getMonitor("Dummy Monitor"), NULL);
}

- (void)testAnEventIsStampedFromTheSystemsCopyOfItsMonitor
{
    // The monitor names itself by id, and what lands on the event is what the system holds for
    // that id: its own copy of the id, and the flags the monitor had when it was added.
    XCTAssertTrue(kscm_addBuiltInMonitor(&g_dummyMonitor));
    g_dummyMonitor.flags = KSCrashMonitorFlagNone;

    char idTheMonitorPasses[] = "Dummy Monitor";
    KSCrash_MonitorContext context = { 0 };
    kscm_fillMonitorContext(&context, idTheMonitorPasses);

    XCTAssertEqual(strcmp(context.monitorId, "Dummy Monitor"), 0);
    XCTAssertTrue(context.monitorId != idTheMonitorPasses, @"The id on the event is the system's copy.");
    XCTAssertTrue(context.monitorId == kscm_getMonitor("Dummy Monitor")->monitorId);
    XCTAssertEqual(context.monitorFlags, KSCrashMonitorFlagAsyncSafe);
}

- (void)testAnEventFromAnIdTheSystemDoesNotHoldCarriesThatIdAndNoFlags
{
    static const char *const unregistered = "Not Registered";
    KSCrash_MonitorContext context = { 0 };
    context.monitorFlags = KSCrashMonitorFlagAsyncSafe;
    kscm_fillMonitorContext(&context, unregistered);

    XCTAssertTrue(context.monitorId == unregistered);
    XCTAssertEqual(context.monitorFlags, KSCrashMonitorFlagNone);

    kscm_fillMonitorContext(NULL, unregistered);  // Nothing to stamp, and no crash.
}

- (void)testInstallingOneMonitorAppliesTheDebuggerMask
{
    // Stated against ksdebug_isBeingTraced() so the test holds with or without a debugger attached.
    const bool expectedUnderMask = !ksdebug_isBeingTraced();

    // Flags are read when a monitor is added, so each case registers it afresh.
    g_dummyMonitor.flags = KSCrashMonitorFlagAsyncSafe | KSCrashMonitorFlagDebuggerUnsafe;
    kscm_addPluginMonitor(&g_dummyMonitor);
    monitortest_install("Dummy Monitor");
    bool isRunning = g_dummyRunning;
    XCTAssertEqual(isRunning, expectedUnderMask, @"A debugger-unsafe monitor is not installed under a debugger");
    monitortest_uninstall("Dummy Monitor");
    isRunning = g_dummyRunning;
    XCTAssertFalse(isRunning);
    monitortest_remove("Dummy Monitor");

    // Control: a monitor without the flag enables either way.
    g_dummyMonitor.flags = KSCrashMonitorFlagAsyncSafe;
    kscm_addPluginMonitor(&g_dummyMonitor);
    monitortest_install("Dummy Monitor");
    isRunning = g_dummyRunning;
    XCTAssertTrue(isRunning);
    monitortest_remove("Dummy Monitor");
}

#pragma mark - Monitor Exception Handling Tests

- (void)testHandlingFatalException
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);

    dummyExceptionHandlerCallbacks.handle(ctx);  // Handle the exception
    XCTAssertTrue(g_exceptionHandled, @"The exception should have been handled by the event callback.");
    XCTAssertFalse(g_dummyRunning, @"A fatal exception should uninstall the monitor");
}

- (void)testHandlingNonFatalException
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);

    dummyExceptionHandlerCallbacks.handle(ctx);  // Handle the exception
    XCTAssertTrue(g_exceptionHandled, @"The exception should have been handled by the event callback.");
    XCTAssertTrue(g_dummyRunning, @"A non-fatal exception should not uninstall the monitor");
}

- (void)testHeapAllocAsyncSafety
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .asyncSafety = true, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertTrue(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertFalse(ctx->isHeapAllocated,
                   @"When async safety is required, the context should not be allocated on the heap");
}

- (void)testHeapAllocNoAsyncSafety
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .asyncSafety = false, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertTrue(ctx->isHeapAllocated,
                  @"When async safety is not required, the context should be allocated on the heap");
}

static atomic_int g_counter = 0;

- (bool)isCounterIncrementing
{
    int counter = atomic_load(&g_counter);
    usleep(1000);  // 1ms
    return atomic_load(&g_counter) != counter;
}

#if KSCRASH_HAS_THREADS_API
- (void)testThreadsStoppedToCaptureTraces
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    KSCrash_MonitorContext *ctx = NULL;

    // Reset counter to ensure clean state
    atomic_store(&g_counter, 0);

    dispatch_semaphore_t threadStarted = dispatch_semaphore_create(0);

    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        dispatch_semaphore_signal(threadStarted);
        while (!NSThread.currentThread.isCancelled) {
            atomic_fetch_add(&g_counter, 1);
            usleep(100);
        }
    }];
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];

    // Wait for the thread to signal it has started
    long result = dispatch_semaphore_wait(threadStarted, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
    XCTAssertEqual(result, 0, @"Counter thread should start");

    // Verify thread is actually running by checking counter increments
    // Use a retry loop since thread scheduling on CI can be slow
    bool incrementing = false;
    for (int i = 0; i < 100 && !incrementing; i++) {
        incrementing = [self isCounterIncrementing];
    }
    XCTAssertTrue(incrementing, @"Counter thread should be incrementing");

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .shouldRecordAllThreads = true, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertTrue(ctx->requirements.asyncSafetyBecauseThreadsSuspended,
                  @"asyncSafetyBecauseThreadsSuspended should be set when shouldRecordThreads is true");
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertTrue(ctx->requirements.shouldRecordAllThreads);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);

    // Thread should be suspended - counter should not increment
    XCTAssertFalse([self isCounterIncrementing], @"Thread should be suspended during exception handling");

    dummyExceptionHandlerCallbacks.handle(ctx);

    // After handling, thread should resume - use a retry loop since resumption may take time
    bool resumed = false;
    for (int i = 0; i < 100 && !resumed; i++) {
        resumed = [self isCounterIncrementing];
    }
    XCTAssertTrue(resumed, @"Counter thread should resume after handling");

    [thread cancel];
}
#endif

- (void)testCrashDuringExceptionHandlingFatal
{
    // When a second exception occurs on a thread that's already handling an exception, it should:
    // - set crashedDuringExceptionHandling
    // - set requiresAsyncSafety
    // - set isFatal
    // - clear shouldRecordThreads

    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    KSCrash_MonitorContext *ctx = NULL;

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling,
                   @"The first exception shouldn't be detected as a recrash.");
    XCTAssertTrue(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) {
                                       .isFatal = true, .shouldRecordAllThreads = true, .shouldWriteReport = true });
    XCTAssertTrue(ctx->requirements.crashedDuringExceptionHandling,
                  @"The second exception should be detected as a recrash.");
    XCTAssertTrue(ctx->requirements.isFatal, @"A recrash should set isFatal");
    XCTAssertFalse(ctx->requirements.isCleanExit, @"A recrash should set isCleanExit to false");
    XCTAssertTrue(ctx->requirements.asyncSafety, @"A recrash should set requiresAsyncSafety");
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads, @"A recrash should clear shouldRecordThreads");
}

- (void)testANonFatalEventRaisedInsideAPassOnItsThreadIsRefused
{
    // Code running inside a report pass (a report call's completion, a section writer, the
    // app's report callbacks) raising an event of its own is not our handler crashing. Taking
    // it for one would store a fatal report for a crash that never happened and switch crash
    // detection off for the run.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *pass = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(pass->requirements.shouldExitImmediately);

    KSCrash_MonitorContext *nested = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) {
                                       .isFatal = false, .shouldRecordAllThreads = true, .shouldWriteReport = true });
    XCTAssertTrue(nested->requirements.shouldExitImmediately, @"refused through the bail-out its monitor reads");
    XCTAssertFalse(nested->requirements.crashedDuringExceptionHandling, @"not a recrash");

    KSCrash_MonitorContext *yielding = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) {
                                       .isFatal = false, .shouldWriteReport = true, .yieldsToReportInFlight = true });
    XCTAssertTrue(yielding->requirements.refusedReportInFlight, @"a yielding event is told it yielded");

    XCTAssertFalse(kscm_testcode_isHandlingFatalException(), @"nothing fatal happened");
    dummyExceptionHandlerCallbacks.handle(pass);
    XCTAssertTrue(g_dummyRunning, @"crash detection stays on");

    // Each refusal gave its slot back, so the next event on this thread is handled normally.
    KSCrash_MonitorContext *after = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(after->requirements.shouldExitImmediately);
    XCTAssertFalse(after->requirements.crashedDuringExceptionHandling);
    dummyExceptionHandlerCallbacks.handle(after);
}

- (void)testSimultaneousUnrelatedExceptionsNonFatalFirst
{
    // Unrelated exceptions after a non-fatal exception should process normally (not be delayed).

    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    __block KSCrash_MonitorContext *ctx = NULL;

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);

    // Test non-fatal thread after non-fatal - should complete quickly
    dispatch_group_t group1 =
        [self startThreads:1
                 withBlock:^{
                     ctx = dummyExceptionHandlerCallbacks.notify(
                         (thread_t)ksthread_self(),
                         (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
                 }];
    long result = [self waitForGroup:group1 timeout:0.5];
    XCTAssertEqual(result, 0, @"Non-fatal exception after non-fatal should not be delayed");
    XCTAssertFalse(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);

    // Test fatal thread after non-fatal - should also complete quickly
    dispatch_group_t group2 =
        [self startThreads:1
                 withBlock:^{
                     ctx = dummyExceptionHandlerCallbacks.notify(
                         (thread_t)ksthread_self(),
                         (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
                 }];
    result = [self waitForGroup:group2 timeout:0.5];
    XCTAssertEqual(result, 0, @"Fatal exception after non-fatal should not be delayed");
    XCTAssertTrue(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
}

- (void)testAnEventTheAppOrOSAskedForIsNeverDelayedByAReportInFlight
{
    // Nothing waits on a report in flight. A write suspends every thread and unwinds every
    // stack, so any spin short enough for a crash path would expire long before it finished
    // and the event would proceed anyway: waiting would cost delay and buy no exclusion.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *inFlight = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertFalse(inFlight->requirements.refusedReportInFlight);

    dispatch_group_t nonFatal =
        [self startThreads:1
                 withBlock:^{
                     dummyExceptionHandlerCallbacks.notify(
                         (thread_t)ksthread_self(),
                         (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
                 }];
    XCTAssertEqual([self waitForGroup:nonFatal timeout:0.5], 0,
                   @"A non-fatal event the app asked for must not be delayed");

    dispatch_group_t fatal =
        [self startThreads:1
                 withBlock:^{
                     dummyExceptionHandlerCallbacks.notify(
                         (thread_t)ksthread_self(),
                         (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
                 }];
    XCTAssertEqual([self waitForGroup:fatal timeout:0.5], 0, @"A fatal event must not be delayed");
}

/** Whether a yielding event raised from a fresh thread is refused. It must be a fresh
 * thread: raised from a thread that already holds a handler slot it is refused for being
 * raised inside a pass, which says nothing about the report-in-flight check. */
- (BOOL)yieldingEventFromAnotherThreadIsRefused
{
    __block BOOL refused = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSThread *worker = [[NSThread alloc] initWithBlock:^{
        KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
            MACH_PORT_NULL,
            (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true, .yieldsToReportInFlight = true });
        refused = ctx->requirements.refusedReportInFlight;
        if (!refused) {
            dummyExceptionHandlerCallbacks.handle(ctx);
        }
        dispatch_semaphore_signal(done);
    }];
    [worker start];
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    return refused;
}

- (void)testARefusedEventGivesItsHandlerSlotBack
{
    // A refusal is routine, so it must cost nothing that accumulates. The handler slot the
    // refused event took on the way in is handed straight back, unlike the meltdown bail
    // which keeps its slot deliberately. Proven by what happens after: the slot table only
    // resets its index once every slot is free, so a single leaked slot would keep the
    // index climbing and the run below would eventually be told to exit immediately.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *inFlight = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(inFlight->requirements.refusedReportInFlight);

    // More refusals than the slot table holds (MAX_SIMULTANEOUS_EXCEPTIONS is 200), all
    // while the first report stays open. A refusal that took a slot on its way in would
    // march the index up and these would end in the overload bail instead.
    for (int i = 0; i < 250; i++) {
        XCTAssertTrue([self yieldingEventFromAnotherThreadIsRefused], @"refusal %d", i);
    }
    XCTAssertTrue(g_dummyRunning, @"Refusals must not trip the overload bail and uninstall monitors");
    dummyExceptionHandlerCallbacks.handle(inFlight);

    // More events than the slot table holds. Each frees its slot, so the index resets every
    // time and none of them runs out of room.
    for (int i = 0; i < 300; i++) {
        KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
            (thread_t)ksthread_self(),
            (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
        XCTAssertFalse(ctx->requirements.shouldExitImmediately, @"Refusals must not have consumed slots");
        XCTAssertFalse(ctx->requirements.refusedReportInFlight);
        dummyExceptionHandlerCallbacks.handle(ctx);
    }
}

- (void)testARecrashNamesTheReportOfTheHandlerThatCrashed
{
    // Not simply the most recent report. With two handlers in flight, a single
    // process-wide record of the last report written names whichever finished most
    // recently, which can belong to a handler that is perfectly healthy, and a recrash
    // rewriting that file would destroy it.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *mine = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });
    strlcpy(mine->writtenReportPath, "/tmp/mine.json", sizeof(mine->writtenReportPath));

    // A second handler on another thread, whose report is written after ours.
    dispatch_semaphore_t wrote = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    NSThread *other = [[NSThread alloc] initWithBlock:^{
        KSCrash_MonitorContext *theirs = dummyExceptionHandlerCallbacks.notify(
            (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });
        strlcpy(theirs->writtenReportPath, "/tmp/theirs.json", sizeof(theirs->writtenReportPath));
        dispatch_semaphore_signal(wrote);
        dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        dummyExceptionHandlerCallbacks.handle(theirs);
        dispatch_semaphore_signal(finished);
    }];
    [other start];
    XCTAssertEqual(dispatch_semaphore_wait(wrote, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);

    // Our own handler crashes. Same thread, so this is a recrash of ours, not of theirs.
    KSCrash_MonitorContext *recrash = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(recrash->requirements.crashedDuringExceptionHandling);
    XCTAssertEqualObjects(@(recrash->writtenReportPath), @"/tmp/mine.json",
                          @"a recrash rewrites the report of the handler that crashed");

    dispatch_semaphore_signal(release);
    XCTAssertEqual(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    dummyExceptionHandlerCallbacks.handle(recrash);
    dummyExceptionHandlerCallbacks.handle(mine);
}

- (void)testARecrashOfAHandlerThatWroteNothingHasNothingToRewrite
{
    // The handler crashed before it got as far as a report, so there is no file to turn
    // into a recrash report and the event is written as a report of its own instead.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *mine = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });
    XCTAssertEqual(mine->writtenReportPath[0], '\0', @"nothing written yet");

    KSCrash_MonitorContext *recrash = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(recrash->requirements.crashedDuringExceptionHandling);
    XCTAssertEqual(recrash->writtenReportPath[0], '\0', @"no report to rewrite");

    dummyExceptionHandlerCallbacks.handle(recrash);
    dummyExceptionHandlerCallbacks.handle(mine);
}

- (void)testARecrashIsHandledEvenWhenTheEventWouldHaveYielded
{
    // Our own handler crashing is never optional. An event carrying the yield flag that
    // turns out to be a recrash is handled as a recrash rather than dropped, whatever a
    // report in flight would otherwise mean for it.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    KSCrash_MonitorContext *inFlight = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(inFlight->requirements.refusedReportInFlight);

    // Same thread, so it is already holding a handler slot: this is a recrash.
    KSCrash_MonitorContext *recrash = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) {
                                       .isFatal = true, .shouldWriteReport = true, .yieldsToReportInFlight = true });
    XCTAssertTrue(recrash->requirements.crashedDuringExceptionHandling, @"Should be seen as a recrash");
    XCTAssertFalse(recrash->requirements.refusedReportInFlight, @"A recrash must not be dropped");
    XCTAssertFalse(recrash->requirements.yieldsToReportInFlight, @"and must no longer claim it would yield");

    dummyExceptionHandlerCallbacks.handle(recrash);
    dummyExceptionHandlerCallbacks.handle(inFlight);
}

- (void)testAnEventNobodyAskedForIsRefusedWhileAReportIsInFlight
{
    // The whole point of the gate: a hang the watchdog noticed, or any other capture nobody
    // asked for, steps aside rather than being written beside a report already in flight.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();

    XCTAssertFalse([self yieldingEventFromAnotherThreadIsRefused],
                   @"With nothing in flight it should be written like any other event");

    KSCrash_MonitorContext *inFlight = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse(inFlight->requirements.refusedReportInFlight);

    XCTAssertTrue([self yieldingEventFromAnotherThreadIsRefused],
                  @"An event nobody asked for must step aside while a report is being written");

    // And it is taken again once that report is done.
    dummyExceptionHandlerCallbacks.handle(inFlight);
    XCTAssertFalse([self yieldingEventFromAnotherThreadIsRefused],
                   @"With the report finished the same event should be written");
}

// NOTE: testOverloadThreadHandlerNonFatal is intentionally disabled.
// This test validates that when 1000+ threads simultaneously trigger non-fatal exceptions,
// the handler correctly uninstalls itself and sets shouldExitImmediately. However, the test
// is inherently flaky because:
// 1. Thread scheduling is non-deterministic - the order and timing of 1000 threads varies
// 2. The `g_dummyRunning` check inside the thread block creates a race condition
// 3. The assertion on `ctx->requirements.shouldExitImmediately` depends on which thread
//    finishes last, which is unpredictable
// The behavior is tested by testOverloadThreadHandlerFatal which is more deterministic
// since fatal exceptions block other threads from proceeding.

- (void)testOverloadThreadHandlerFatal
{
    // If too many unrelated exceptions occur simultaneously, the handler should be uninstalled and the exceptions
    // ignored.

    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    KSCrash_MonitorContext *ctx = NULL;
    __block _Atomic(int) exitImmediatelyCount = 0;

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(ctx->requirements.isFatal);
    XCTAssertFalse(ctx->requirements.crashedDuringExceptionHandling);
    XCTAssertFalse(ctx->requirements.asyncSafety);
    XCTAssertFalse(ctx->requirements.shouldExitImmediately);
    XCTAssertFalse(ctx->requirements.shouldRecordAllThreads);

    // Each thread has to still be running while the overload builds. The handler tells
    // handlers apart by mach thread port, and these threads notify without ever handing
    // the event back, so their slots stay occupied; a thread that exited would have its
    // port recycled by a later one, that port would match its own stale slot, and the
    // event would read as a recrash. Two of those end the process, since the recrash flag
    // is sticky. Hold every thread until the assertions are done.
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    dispatch_group_t group =
        [self startThreads:1000
                 withBlock:^{
                     KSCrash_MonitorContext *threadCtx = dummyExceptionHandlerCallbacks.notify(
                         (thread_t)ksthread_self(),
                         (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
                     if (threadCtx != NULL && threadCtx->requirements.shouldExitImmediately) {
                         atomic_fetch_add(&exitImmediatelyCount, 1);
                     }
                     dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                 }];
    [self waitForGroup:group timeout:2.0];
    XCTAssertFalse(g_dummyRunning);
    // At least some threads should have been told to exit immediately due to overload detection.
    // We can't assert on a specific count because thread scheduling is non-deterministic.
    XCTAssertGreaterThan(exitImmediatelyCount, 0, @"At least some threads should be told to exit immediately");

    for (int i = 0; i < 1000; i++) {
        dispatch_semaphore_signal(release);
    }
}

- (void)testHandleExceptionAddsContextualInfoFatal
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertFalse([self cstringIsEqual:ctx->eventID to:g_eventID]);
    dummyExceptionHandlerCallbacks.handle(ctx);  // Handle the exception
    XCTAssertTrue([self cstringIsEqual:g_copiedEventID to:g_eventID],
                  @"The eventID should be set to 'TestEventID' by the dummy monitor when handling exception.");
}

- (void)testHandleExceptionAddsContextualInfoNonFatal
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;

    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    XCTAssertFalse([self cstringIsEqual:ctx->eventID to:g_eventID]);
    dummyExceptionHandlerCallbacks.handle(ctx);  // Handle the exception
    XCTAssertTrue([self cstringIsEqual:g_copiedEventID to:g_eventID],
                  @"The eventID should be set to 'TestEventID' by the dummy monitor when handling exception.");
}

- (void)testHandleExceptionRestoresOriginalHandlers
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after activation.");
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = false, .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(g_dummyRunning, @"The monitor should still be enabled before fatal exception handling logic.");
    dummyExceptionHandlerCallbacks.handle(ctx);
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after handling a fatal exception.");
}

- (void)testHandleExceptionReturnsResult
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    KSCrash_MonitorContext *ctx = NULL;
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .asyncSafety = true, .shouldWriteReport = true });

    KSCrash_ReportResult result = {};
    dummyExceptionHandlerCallbacks.handleWithResult(ctx, &result, false);
    XCTAssertEqual(strcmp(result.reportId, g_dummyResultReportId), 0);
}

- (void)testFinalizeCalledForNonFatalWithFinalizeTrue
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    kscm_setFinalizeReportCallback(myFinalizeCallback);
    g_finalizeCalled = NO;
    g_finalizedReportId[0] = '\0';

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    dummyExceptionHandlerCallbacks.handleWithResult(ctx, NULL, true);

    XCTAssertTrue(g_finalizeCalled);
    XCTAssertEqual(strcmp(g_finalizedReportId, g_dummyResultReportId), 0);
}

- (void)testFinalizeNotCalledForFatalWithFinalizeTrue
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    kscm_setFinalizeReportCallback(myFinalizeCallback);
    g_finalizeCalled = NO;

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    dummyExceptionHandlerCallbacks.handleWithResult(ctx, NULL, true);

    XCTAssertFalse(g_finalizeCalled);
}

- (void)testFinalizeNotCalledWithFinalizeFalse
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    kscm_setFinalizeReportCallback(myFinalizeCallback);
    g_finalizeCalled = NO;

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = false, .shouldWriteReport = true });
    dummyExceptionHandlerCallbacks.handleWithResult(ctx, NULL, false);

    XCTAssertFalse(g_finalizeCalled);
}

- (void)testFinalizeCalledForRemoteSubjectFatalWithFinalizeTrue
{
    // The gate exists because a locally fatal event is about to die and finalization does
    // ObjC/JSON/file I/O. A remote subject's death is not this process's: nothing was
    // suspended and the reporter is healthy, so finalization may run.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);
    kscm_setFinalizeReportCallback(myFinalizeCallback);
    g_finalizeCalled = NO;
    g_finalizedReportId[0] = '\0';

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)MACH_PORT_NULL, (KSCrash_ExceptionHandlingRequirements) {
                                      .isFatal = true, .shouldWriteReport = true, .isRemoteSubject = true });
    dummyExceptionHandlerCallbacks.handleWithResult(ctx, NULL, true);

    XCTAssertTrue(g_finalizeCalled);
    XCTAssertEqual(strcmp(g_finalizedReportId, g_dummyResultReportId), 0);
}

#pragma mark - Remote Subject Tests

// A remote subject means the event describes another task (a corpse); the reporting
// process is healthy, so none of the process-local effects may fire.

#if KSCRASH_HAS_THREADS_API
- (void)testRemoteSubjectDoesNotSuspendThreads
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);

    atomic_store(&g_counter, 0);
    dispatch_semaphore_t threadStarted = dispatch_semaphore_create(0);
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        dispatch_semaphore_signal(threadStarted);
        while (!NSThread.currentThread.isCancelled) {
            atomic_fetch_add(&g_counter, 1);
            usleep(100);
        }
    }];
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];
    long result = dispatch_semaphore_wait(threadStarted, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
    XCTAssertEqual(result, 0, @"Counter thread should start");
    bool incrementing = false;
    for (int i = 0; i < 100 && !incrementing; i++) {
        incrementing = [self isCounterIncrementing];
    }
    XCTAssertTrue(incrementing, @"Counter thread should be incrementing");

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldRecordAllThreads = true,
                                                                             .shouldWriteReport = true,
                                                                             .isRemoteSubject = true });

    // The subject's threads are frozen in its own task; ours must keep running.
    XCTAssertEqual(ctx->suspendedThreadsCount, 0, @"A remote subject must not suspend this process's threads");
    XCTAssertFalse(ctx->requirements.asyncSafetyBecauseThreadsSuspended);
    XCTAssertTrue(ctx->requirements.shouldRecordAllThreads,
                  @"shouldRecordAllThreads must survive as a writer directive");
    incrementing = false;
    for (int i = 0; i < 100 && !incrementing; i++) {
        incrementing = [self isCounterIncrementing];
    }
    XCTAssertTrue(incrementing, @"Counter thread should still be incrementing during remote-subject handling");

    dummyExceptionHandlerCallbacks.handle(ctx);
    [thread cancel];
}
#endif

- (void)testRemoteSubjectFatalDoesNotLatchFatalStateOrUninstallMonitors
{
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) {
                                       .isFatal = true, .shouldWriteReport = true, .isRemoteSubject = true });
    XCTAssertFalse(kscm_testcode_isHandlingFatalException(),
                   @"A remote subject's fatal event must not mark this process as dying");
    dummyExceptionHandlerCallbacks.handle(ctx);
    XCTAssertTrue(g_dummyRunning, @"A remote subject's fatal event must not uninstall this process's monitors");

    // Control: a local fatal event latches, exactly as before.
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    XCTAssertTrue(kscm_testcode_isHandlingFatalException(), @"A local fatal event must latch the handler state");
    dummyExceptionHandlerCallbacks.handle(ctx);
    XCTAssertFalse(g_dummyRunning, @"A local fatal event must still uninstall monitors");
}

- (void)testRemoteSubjectReachesTheReportPlan
{
    // The is-writing and did-write report callbacks receive only the plan, not the monitor
    // context, so the plan is the only place they can tell whose death `isFatal` means.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);

    KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
        MACH_PORT_NULL, (KSCrash_ExceptionHandlingRequirements) {
                            .isFatal = true, .shouldWriteReport = true, .isRemoteSubject = true });
    const KSCrash_ExceptionHandlingPlan remotePlan = ksexc_monitorContextToPlan(ctx);
    XCTAssertTrue(remotePlan.isRemoteSubject);
    XCTAssertTrue(remotePlan.isFatal, @"isFatal describes the subject, as it does on the requirements");
    dummyExceptionHandlerCallbacks.handle(ctx);

    // Control: a local fatal event's plan names this process as the subject.
    ctx = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(),
        (KSCrash_ExceptionHandlingRequirements) { .isFatal = true, .shouldWriteReport = true });
    const KSCrash_ExceptionHandlingPlan localPlan = ksexc_monitorContextToPlan(ctx);
    XCTAssertFalse(localPlan.isRemoteSubject);
    XCTAssertTrue(localPlan.isFatal);
    dummyExceptionHandlerCallbacks.handle(ctx);
}

/** Whether a notify raised from a fresh thread, naming `offendingThread`, is classed a
 * recrash. Each probe needs its own thread: a second notify from a thread that already
 * holds a handler slot matches on the handler thread alone, whatever the offending
 * thread says. */
- (BOOL)recrashSeenByWorkerNotifying:(thread_t)offendingThread fatal:(bool)isFatal
{
    __block BOOL isRecrash = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSThread *worker = [[NSThread alloc] initWithBlock:^{
        KSCrash_MonitorContext *ctx = dummyExceptionHandlerCallbacks.notify(
            offendingThread, (KSCrash_ExceptionHandlingRequirements) { .isFatal = isFatal, .shouldWriteReport = true });
        isRecrash = ctx->requirements.crashedDuringExceptionHandling;
        dummyExceptionHandlerCallbacks.handle(ctx);
        dispatch_semaphore_signal(done);
    }];
    [worker start];
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    return isRecrash;
}

- (void)testObservedSubjectThreadIsNotReadAsARecrash
{
    // The watchdog reports about the main thread without that thread having faulted: it
    // observes it. A hung main thread is very often hung because it is writing another
    // report, so if such an event named it as the offending thread, the recrash check
    // would match the live handler slot and the event would rewrite that report's file
    // in place, destroying it. An observed subject is passed as MACH_PORT_NULL, which
    // must not match a live slot. Naming the thread must not either while the event is
    // non-fatal, since healthy code raised it and no handler crashed. Only a fatal event
    // naming it is a real recrash: a fault delivered to a different handler thread.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);

    const thread_t subject = (thread_t)ksthread_self();
    KSCrash_MonitorContext *held = dummyExceptionHandlerCallbacks.notify(
        subject, (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });
    XCTAssertFalse(held->requirements.crashedDuringExceptionHandling);

    // Each probe needs its own thread: a second notify from a thread that already holds a
    // slot matches on the handler thread alone, whatever the offending thread says.
    // The semaphore is the happens-before edge for reading the result back; polling
    // isFinished would leave the read racing the worker's write.
    XCTAssertFalse([self recrashSeenByWorkerNotifying:MACH_PORT_NULL fatal:NO],
                   @"An observed subject must not be read as a recrash");
    XCTAssertFalse([self recrashSeenByWorkerNotifying:subject fatal:NO],
                   @"A non-fatal event is no recrash, whichever thread it names");
    // Last: a recrash latches, and a second one would end the process.
    XCTAssertTrue([self recrashSeenByWorkerNotifying:subject fatal:YES],
                  @"A thread that faulted while handling is still a recrash");

    dummyExceptionHandlerCallbacks.handle(held);
}

- (void)testNullOffendingThreadDoesNotMatchFreedHandlerSlots
{
    // A freed handler slot reads as 0. MACH_PORT_NULL (also 0) as the offending thread must
    // not match it and fabricate a recrash. Construct the hole: slot 0 freed while slot 1
    // is still active, so the next notify gets slot 2 with a zeroed slot below it.
    kscm_addBuiltInMonitor(&g_dummyMonitor);
    kscm_installMonitors();
    kscm_setEventCallbackWithResult(myEventCallback);

    KSCrash_MonitorContext *ctx1 = dummyExceptionHandlerCallbacks.notify(
        (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });

    dispatch_semaphore_t workerNotified = dispatch_semaphore_create(0);
    dispatch_semaphore_t releaseWorker = dispatch_semaphore_create(0);
    NSThread *worker = [[NSThread alloc] initWithBlock:^{
        KSCrash_MonitorContext *ctx2 = dummyExceptionHandlerCallbacks.notify(
            (thread_t)ksthread_self(), (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true });
        dispatch_semaphore_signal(workerNotified);
        dispatch_semaphore_wait(releaseWorker, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        dummyExceptionHandlerCallbacks.handle(ctx2);
        dispatch_semaphore_signal(workerNotified);
    }];
    [worker start];
    XCTAssertEqual(dispatch_semaphore_wait(workerNotified, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);

    // Free slot 0 while the worker still holds slot 1.
    dummyExceptionHandlerCallbacks.handle(ctx1);

    KSCrash_MonitorContext *ctx3 = dummyExceptionHandlerCallbacks.notify(
        MACH_PORT_NULL, (KSCrash_ExceptionHandlingRequirements) { .shouldWriteReport = true, .isRemoteSubject = true });
    XCTAssertFalse(ctx3->requirements.crashedDuringExceptionHandling,
                   @"MACH_PORT_NULL must not match a freed (zeroed) handler slot");
    XCTAssertFalse(ctx3->requirements.asyncSafety);
    XCTAssertFalse(ctx3->requirements.isFatal, @"Recrash handling must not have stomped the requirements");

    dummyExceptionHandlerCallbacks.handle(ctx3);
    dispatch_semaphore_signal(releaseWorker);
    XCTAssertEqual(dispatch_semaphore_wait(workerNotified, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
}

@end
