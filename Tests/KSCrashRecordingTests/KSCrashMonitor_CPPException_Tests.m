//
//  KSCrashMonitor_CPPException_Tests.m
//
//  Created by Alexander Cohen on 2026-02-09.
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

#import "KSCrashMonitor.h"
#import "KSCrashMonitorContext.h"
#import "KSCrashMonitorFlag.h"
#import "KSCrashMonitor_CPPException.h"
#import "MonitorTestControl.h"

@interface KSCrashMonitor_CPPException_Tests : XCTestCase
@end

struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;

@implementation KSCrashMonitor_CPPException_Tests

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
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

- (void)testDoubleInstallAndRemove
{
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();

    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));

    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

- (void)testMonitorId
{
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();
    const char *monitorId = api->monitorId(NULL);
    XCTAssertTrue(strcmp(monitorId, "CPPException") == 0, @"Expected monitorId 'CPPException', got '%s'", monitorId);
}

- (void)testEnableSwapCxaThrow
{
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();
    api->setEnabled(true, NULL);

    // Should not crash when called
    kscm_enableSwapCxaThrow();

    // Calling again should be idempotent
    kscm_enableSwapCxaThrow();

    api->setEnabled(false, NULL);
}

- (void)testMonitorFlags
{
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();
    KSCrashMonitorFlag flags = api->monitorFlags(NULL);
    // CPPException is NOT async-safe (uses ObjC runtime internals)
    XCTAssertEqual(flags & KSCrashMonitorFlagAsyncSafe, 0);
}

- (void)testAddContextualInfoToEvent
{
    KSCrashMonitorAPI *api = kscm_cppexception_getAPI();
    api->setEnabled(true, NULL);

    // Should not crash when called with a zeroed context
    KSCrash_MonitorContext context = { 0 };
    api->addContextualInfoToEvent(&context, NULL);

    api->setEnabled(false, NULL);
}

@end
