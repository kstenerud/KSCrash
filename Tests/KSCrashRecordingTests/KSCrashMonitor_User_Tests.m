//
//  KSCrashMonitor_User_Tests.m
//
//  Created by Siarhei Belanovich on 02.11.2024.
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
#import "KSCrashMonitor_User.h"

struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);

extern void kscm_user_testcode_setExitFunction(void (*exitFunction)(int code, bool requiresAsyncSafety));

@interface KSCrashMonitor_User_Tests : XCTestCase {
    struct KSCrashMonitorSavedState *_savedMonitorState;
    /** A context that outlives its event, as the handler's async-safe and bail-out contexts do. */
    KSCrash_MonitorContext _staticContext;
}

/** The context the next notify hands out, prepared by the test the way the handler would. */
@property(nonatomic) KSCrash_MonitorContext *nextContext;
@property(nonatomic) int handledCount;
@property(nonatomic) int exitCount;
@property(nonatomic) int exitCode;
@property(nonatomic) BOOL exitRequiredAsyncSafety;

@end

/** The monitor's callbacks take no context of their own, and it calls them on the thread that
 *  raised the report. So the running test reaches them through that thread's dictionary, and
 *  nothing they touch is shared with another test or another thread.
 */
static NSString *const kRunningTestKey = @"KSCrashMonitor_User_Tests.runningTest";

static KSCrashMonitor_User_Tests *runningTest(void) { return NSThread.currentThread.threadDictionary[kRunningTestKey]; }

static KSCrash_MonitorContext *stubNotify(__unused thread_t thread,
                                          __unused KSCrash_ExceptionHandlingRequirements requirements)
{
    KSCrashMonitor_User_Tests *test = runningTest();
    // Handed out once: the handler frees a heap context, so a second event must not get it.
    KSCrash_MonitorContext *context = test.nextContext;
    test.nextContext = NULL;
    return context;
}

/** Ends an event as the handler does, which frees a context that came from the heap. */
static void stubHandle(KSCrash_MonitorContext *context, __unused KSCrash_ReportResult *result, __unused bool finalize)
{
    runningTest().handledCount++;
    if (context->isHeapAllocated) {
        free(context);
    }
}

static void recordExit(int code, bool requiresAsyncSafety)
{
    KSCrashMonitor_User_Tests *test = runningTest();
    test.exitCount++;
    test.exitCode = code;
    test.exitRequiredAsyncSafety = requiresAsyncSafety;
}

/** A context as the handler allocates one for an event that needs no async safety. */
static KSCrash_MonitorContext *heapContext(void)
{
    KSCrash_MonitorContext *context = calloc(1, sizeof(*context));
    context->isHeapAllocated = true;
    return context;
}

@implementation KSCrashMonitor_User_Tests

- (void)setUp
{
    [super setUp];
    _savedMonitorState = kscm_testcode_saveState();
    NSThread.currentThread.threadDictionary[kRunningTestKey] = self;
}

- (void)tearDown
{
    kscm_user_testcode_setExitFunction(NULL);
    // Off before the restore, which gives a monitor its real callbacks back only when it
    // finds it disabled.
    kscm_user_getAPI()->setEnabled(false, NULL);
    kscm_testcode_restoreState(_savedMonitorState);
    [NSThread.currentThread.threadDictionary removeObjectForKey:kRunningTestKey];
    [super tearDown];
}

/** Gives the monitor the stub handler and records the exit a terminating report asks for. */
- (void)enableUserMonitorRecordingExits
{
    KSCrashMonitorAPI *api = kscm_user_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .notify = stubNotify, .handleWithResult = stubHandle };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);
    kscm_user_testcode_setExitFunction(recordExit);
}

- (void)testInstallAndRemove
{
    KSCrashMonitorAPI *api = kscm_user_getAPI();
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

/** The handler frees the event's context, so the exit is decided without reading it again. A
 *  sanitizer run is what catches a read of it.
 */
- (void)testTerminatingReportExitsWithoutReadingItsHandledContext
{
    [self enableUserMonitorRecordingExits];
    self.nextContext = heapContext();

    kscm_reportUserException("name", "reason", "language", "line", "stack", false, true);

    XCTAssertEqual(self.handledCount, 1);
    XCTAssertEqual(self.exitCount, 1);
    XCTAssertEqual(self.exitCode, 1);
    XCTAssertFalse(self.exitRequiredAsyncSafety, @"A report from healthy code ends through exit()");
}

/** Threads suspended to record them all are running again once the event is handled, so that
 *  suspension is no reason for the async-safe exit.
 */
- (void)testTerminatingReportOfAllThreadsExitsThroughExit
{
    [self enableUserMonitorRecordingExits];
    self.nextContext = heapContext();
    self.nextContext->requirements.shouldRecordAllThreads = true;
    self.nextContext->requirements.asyncSafetyBecauseThreadsSuspended = true;

    kscm_reportUserException("name", "reason", "language", "line", "stack", true, true);

    XCTAssertEqual(self.handledCount, 1);
    XCTAssertEqual(self.exitCount, 1);
    XCTAssertFalse(self.exitRequiredAsyncSafety);
}

/** A report raised from inside a handler is a recrash, which the handler marks async-safe. */
- (void)testTerminatingReportFromACrashedHandlerExitsAsyncSafely
{
    [self enableUserMonitorRecordingExits];
    _staticContext.requirements.crashedDuringExceptionHandling = true;
    _staticContext.requirements.asyncSafety = true;
    self.nextContext = &_staticContext;

    kscm_reportUserException("name", "reason", "language", "line", "stack", false, true);

    XCTAssertEqual(self.handledCount, 1);
    XCTAssertEqual(self.exitCount, 1);
    XCTAssertEqual(self.exitCode, 1);
    XCTAssertTrue(self.exitRequiredAsyncSafety);
}

- (void)testRefusedTerminatingReportExitsWithoutBeingHandled
{
    [self enableUserMonitorRecordingExits];
    _staticContext.requirements.shouldExitImmediately = true;
    self.nextContext = &_staticContext;

    kscm_reportUserException("name", "reason", "language", "line", "stack", false, true);

    XCTAssertEqual(self.handledCount, 0);
    XCTAssertEqual(self.exitCount, 1);
    XCTAssertEqual(self.exitCode, 1);
    XCTAssertFalse(self.exitRequiredAsyncSafety);
}

- (void)testNonTerminatingReportDoesNotExit
{
    [self enableUserMonitorRecordingExits];
    self.nextContext = heapContext();

    kscm_reportUserException("name", "reason", "language", "line", "stack", false, false);

    XCTAssertEqual(self.handledCount, 1);
    XCTAssertEqual(self.exitCount, 0);
}

@end
