//
//  KSCrashMonitor_NSException_Tests.m
//
//  Created by Karl Stenerud on 2013-01-26.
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

#import "KSCrashC.h"
#import "KSCrashMonitor.h"
#import "KSCrashMonitorContext.h"
#import "KSCrashMonitor_NSException.h"
#import "MonitorTestControl.h"

@interface KSCrashMonitor_NSException_Tests : XCTestCase
@end

struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;

@implementation KSCrashMonitor_NSException_Tests

- (void)setUp
{
    [super setUp];
    g_savedMonitorState = kscm_testcode_saveState();
}

- (void)tearDown
{
    monitortest_disableAll();
    kscm_testcode_restoreState(g_savedMonitorState);
    [super tearDown];
}

- (void)testInstallAndRemove
{
    KSCrashMonitorAPI *api = kscm_nsexception_getAPI();
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    [NSThread sleepForTimeInterval:0.1];
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

- (void)testDoubleInstallAndRemove
{
    KSCrashMonitorAPI *api = kscm_nsexception_getAPI();

    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));

    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

// The handler callbacks an install would provide: a context to fill and a
// result to return, nothing written.
static KSCrash_MonitorContext g_stubContext;

static KSCrash_MonitorContext *stubNotify(__unused thread_t thread,
                                          __unused KSCrash_ExceptionHandlingRequirements requirements)
{
    memset(&g_stubContext, 0, sizeof(g_stubContext));
    return &g_stubContext;
}

static void stubHandle(__unused KSCrash_MonitorContext *context, KSCrash_ReportResult *result, __unused bool finalize)
{
    strlcpy(result->reportId, "4C1B2F3E-0000-4000-8000-000000000001", sizeof(result->reportId));
    result->path[0] = '\0';
}

static void stubHandle_deprecated(KSCrash_MonitorContext *context)
{
    KSCrash_ReportResult ignored = { 0 };
    stubHandle(context, &ignored, false);
}

/** Enabling the monitor hands kscrash_reportNSException its reporter, as an install would. */
- (void)enableNSExceptionMonitor
{
    KSCrashMonitorAPI *api = kscm_nsexception_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .notify = stubNotify,
                                                    .handle = stubHandle_deprecated,
                                                    .handleWithResult = stubHandle };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);
}

- (void)testReportUserNSException
{
    [self enableNSExceptionMonitor];

    // Create an exception with a real call stack by throwing and catching
    NSException *exception = nil;
    @try {
        @throw [NSException exceptionWithName:@"TestException" reason:@"Testing exception handling" userInfo:nil];
    } @catch (NSException *e) {
        exception = e;
    }

    XCTAssertNotNil(exception);
    XCTAssertNotNil(exception.callStackReturnAddresses);
    XCTAssertGreaterThan(exception.callStackReturnAddresses.count, 0);

    // Report the exception - this exercises handleException and initStackCursor
    kscrash_reportNSException(exception, false, 0);
}

- (void)testReportUserNSExceptionWithEmptyCallStack
{
    [self enableNSExceptionMonitor];

    // Create an exception without throwing (no call stack)
    NSException *exception = [NSException exceptionWithName:@"TestException"
                                                     reason:@"Testing exception without callstack"
                                                   userInfo:nil];

    XCTAssertNotNil(exception);
    XCTAssertEqual(exception.callStackReturnAddresses.count, 0);

    // Report the exception - this exercises the else branch in initStackCursor
    kscrash_reportNSException(exception, false, 0);
}

@end
