//
//  KSCrashMonitorRegistry_Tests.m
//
//  Created by Karl Stenerud on 2025-08-09.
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
#import <string.h>

#import "KSCrashMonitorRegistry.h"

extern void kscmr_testcode_setMisuseAsserts(bool asserts);

@interface KSCrashMonitorRegistry_Tests : XCTestCase
@end

@implementation KSCrashMonitorRegistry_Tests

#pragma mark - Dummy monitors -

// First monitor
static bool g_dummyRunning = false;
static bool g_dummyAllMonitorsInstalled = false;
static bool g_dummyRunContextReady = false;
static const char *const g_eventID = "TestEventID";
static const char *g_copiedEventID = NULL;

static KSCrash_ExceptionHandlerCallbacks dummyExceptionHandlerCallbacks;
static void dummyInit(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    dummyExceptionHandlerCallbacks = *callbacks;
}

static int g_dummyInstallCalls = 0;
static int g_dummyUninstallCalls = 0;
static bool dummyOnInstall(__unused void *context)
{
    g_dummyInstallCalls++;
    g_dummyRunning = true;
    return true;
}
static void dummyOnUninstall(__unused void *context)
{
    g_dummyUninstallCalls++;
    g_dummyRunning = false;
}
static bool dummyCannotStart(__unused void *context)
{
    g_dummyInstallCalls++;
    return false;
}
static void dummyWillHandleEvent(struct KSCrash_MonitorContext *eventContext, __unused void *context)
{
    if (eventContext != NULL) {
        strncpy(eventContext->eventID, g_eventID, sizeof(eventContext->eventID));
    }
}

static void dummyNotifyAllMonitorsInstalled(__unused void *context) { g_dummyAllMonitorsInstalled = true; }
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

// Uses only AsyncSafe (no DebuggerUnsafe) so the test works under a debugger too.

static KSCrashMonitorAPI g_dummyMonitor = {};
static KSCrashMonitorAPI g_secondDummyMonitor = {};

#pragma mark - Tests -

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
    g_dummyMonitor.willHandleEvent = dummyWillHandleEvent;
    g_dummyMonitor.notifyAllMonitorsInstalled = dummyNotifyAllMonitorsInstalled;
    g_dummyMonitor.notifyRunContextReady = dummyNotifyRunContextReady;
    g_dummyRunning = false;
    g_dummyInstallCalls = 0;
    g_dummyUninstallCalls = 0;
    g_dummyAllMonitorsInstalled = false;
    g_dummyRunContextReady = false;
    // Second monitor
    memset(&g_secondDummyMonitor, 0, sizeof(g_secondDummyMonitor));
    g_secondDummyMonitor.init = secondDummyInit;
    g_secondDummyMonitor.monitorId = "Second Dummy Monitor";
    g_secondDummyMonitor.onInstall = secondDummyOnInstall;
    g_secondDummyMonitor.onUninstall = secondDummyOnUninstall;
    g_secondDummyRunning = false;
}

#pragma mark - Stitchable Monitor Tests

static CFDictionaryRef dummyEditReport(CFDictionaryRef report, __unused const char *sidecarPath,
                                       __unused KSCrashSidecarScope scope, __unused void *context)
{
    return CFRetain(report);
}

- (void)testAStitchableMonitorCopyCarriesHowItWasAdded
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_dummyMonitor.createEditedReport = dummyEditReport;
    g_secondDummyMonitor.createEditedReport = dummyEditReport;
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &g_dummyMonitor));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor));

    KSCrashStitchableMonitor one;
    XCTAssertTrue(kscmr_copyStitchableMonitor(&list, "Dummy Monitor", &one));
    XCTAssertTrue(one.isBuiltIn);
    XCTAssertTrue(kscmr_copyStitchableMonitor(&list, "Second Dummy Monitor", &one));
    XCTAssertFalse(one.isBuiltIn);

    KSCrashStitchableMonitor all[4];
    XCTAssertEqual(kscmr_copyStitchableMonitors(&list, all, 4), 2u);
    for (size_t i = 0; i < 2; i++) {
        bool isDummy = strncmp(all[i].monitorId, "Dummy Monitor", sizeof(all[i].monitorId)) == 0;
        XCTAssertEqual(all[i].isBuiltIn, isDummy, @"%s", all[i].monitorId);
    }
}

- (void)testAMonitorThatDoesNotStitchIsNotCopied
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor));

    KSCrashStitchableMonitor one;
    XCTAssertFalse(kscmr_copyStitchableMonitor(&list, "Dummy Monitor", &one));
    XCTAssertFalse(kscmr_copyStitchableMonitor(&list, "Nobody", &one));
}

#pragma mark - Monitor Activation Tests

- (void)testAddingAndActivatingMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after activation.");
}

- (void)testNotifyRunContextReadyFiresCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertFalse(g_dummyRunContextReady, @"Post-system-enable should not have fired yet.");
    kscmr_notifyRunContextReady(&list);
    XCTAssertTrue(g_dummyRunContextReady, @"Post-system-enable callback should have fired.");
}

- (void)testNotifyRunContextReadySkipsMonitorsThatAreNotRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    // Don't enable — monitor stays disabled
    XCTAssertFalse(g_dummyRunning);
    kscmr_notifyRunContextReady(&list);
    XCTAssertFalse(g_dummyRunContextReady, @"Disabled monitors should not receive post-system-enable.");
}

- (void)testNotifyAllMonitorsInstalledFiresCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertFalse(g_dummyAllMonitorsInstalled, @"Post-monitors-enabled should not have fired yet.");
    kscmr_notifyAllMonitorsInstalled(&list);
    XCTAssertTrue(g_dummyAllMonitorsInstalled, @"Post-monitors-enabled callback should have fired.");
}

- (void)testNotifyAllMonitorsInstalledSkipsMonitorsThatAreNotRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    // Don't enable — monitor stays disabled
    XCTAssertFalse(g_dummyRunning);
    kscmr_notifyAllMonitorsInstalled(&list);
    XCTAssertFalse(g_dummyAllMonitorsInstalled, @"Disabled monitors should not receive post-monitors-enabled.");
}

- (void)testNotifyAllMonitorsInstalledSkipsNullCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_dummyMonitor.notifyAllMonitorsInstalled = NULL;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    // Should not crash
    kscmr_notifyAllMonitorsInstalled(&list);
}

- (void)testDisablingAllMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running before the uninstall.");
    kscmr_uninstallAllMonitors(&list);  // Uninstall all monitors
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after uninstalling all.");
}

- (void)testInstallMonitorsReturnsTrue
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    XCTAssertTrue(kscmr_installMonitors(&list),
                  @"enableMonitors should return true when at least one monitor is enabled.");
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running.");
}

- (void)testInstallMonitorsReturnsFalseWhenNoMonitorsActive
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Don't add any monitors
    XCTAssertFalse(kscmr_installMonitors(&list), @"enableMonitors should return false when no monitors are active.");
}

- (void)testInstallMonitorsReturnsFalseWhenNoMonitorStarts
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI neverStartingMonitor = g_dummyMonitor;
    neverStartingMonitor.onInstall = dummyCannotStart;

    // A built-in, because a plugin does not count toward the result.
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &neverStartingMonitor), @"Monitor should be successfully added.");
    XCTAssertFalse(kscmr_installMonitors(&list), @"installMonitors should return false when no monitor started.");
}

- (void)testAMonitorThatCouldNotStartIsNotRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_dummyMonitor.onInstall = dummyCannotStart;
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor));

    kscmr_installMonitors(&list);
    XCTAssertEqual(g_dummyInstallCalls, 1);
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "Dummy Monitor"));

    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strlen(g_copiedEventID), 0u, @"Its hook does not run.");
    kscmr_notifyAllMonitorsInstalled(&list);
    kscmr_notifyRunContextReady(&list);
    XCTAssertFalse(g_dummyAllMonitorsInstalled);
    XCTAssertFalse(g_dummyRunContextReady);

    kscmr_uninstallAllMonitors(&list);
    XCTAssertEqual(g_dummyUninstallCalls, 0, @"It left itself stopped, so it is not told to stop.");
}

- (void)testAMonitorWithNothingToStartIsRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_dummyMonitor.onInstall = NULL;
    g_dummyMonitor.onUninstall = NULL;
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &g_dummyMonitor));

    XCTAssertTrue(kscmr_installMonitors(&list));
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
    kscmr_uninstallAllMonitors(&list);
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
}

#pragma mark - Monitor API Null Checks

- (void)testAddMonitorWithNullAPI
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertFalse(kscmr_addPluginMonitor(&list, NULL), @"Adding a NULL monitor should return false.");
    kscmr_installMonitors(&list);
    // No assertion needed, just verifying no crash occurred
}

#pragma mark - Monitor Removal Tests

- (void)testRemovingMonitor
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Add the dummy monitor first
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after adding.");

    // Remove the dummy monitor
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after removal.");
    XCTAssertEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
}

- (void)testRemoveMonitorNotAdded
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI newMonitor = g_dummyMonitor;
    newMonitor.monitorId = "New Monitor";  // Set monitorId as a function pointer

    kscmr_removeMonitor(&list, "New Monitor");  // Remove without adding
    kscmr_installMonitors(&list);

    // Verify that no crash occurred and the state remains unchanged
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "New Monitor"),
                   @"The new monitor should not be running, as it was never added.");
    XCTAssertFalse(g_dummyRunning, @"The dummy monitor should still not be running as it's not related.");
}

- (void)testRemoveMonitorTwice
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Add and then remove the dummy monitor
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The monitor should be running after adding.");

    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyRunning, @"The monitor should not be running after the first removal.");

    // Try to remove the dummy monitor again
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyRunning, @"The monitor should remain disabled after a second removal attempt.");
}

- (void)testNoMonitorIsAddedOnceTheMonitorsHaveBeenInstalled
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_installMonitors(&list);
    kscmr_removeMonitor(&list, "Dummy Monitor");

    // The monitors are fixed for the run, so neither a new monitor nor the removed one goes
    // in. The refusal asserts in debug builds; the seam turns that off here.
    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    XCTAssertFalse(kscmr_addBuiltInMonitor(&list, &g_secondDummyMonitor));
    XCTAssertFalse(kscmr_installMonitors(&list), @"and the pass does not run again");
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
    XCTAssertEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    XCTAssertFalse(g_dummyRunning);
}

static KSCrashMonitorAPIList *g_listToAddToOnInstall = NULL;
static bool g_addedFromOnInstall = false;

static bool addsAnotherMonitorOnInstall(__unused void *context)
{
    g_addedFromOnInstall = kscmr_addPluginMonitor(g_listToAddToOnInstall, &g_secondDummyMonitor);
    return true;
}

- (void)testAnAddFromAMonitorsOwnOnInstallIsRefused
{
    // The pass may already have gone by the entry such an add would land in, so nothing would
    // ever install it. The monitors are fixed before the first monitor is told.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listToAddToOnInstall = &list;
    g_addedFromOnInstall = false;
    g_dummyMonitor.onInstall = addsAnotherMonitorOnInstall;
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor));

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_installMonitors(&list);
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertFalse(g_addedFromOnInstall);
    XCTAssertEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    g_listToAddToOnInstall = NULL;
}

- (void)testEveryMonitorIsRemovedWhileNoneIsRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &g_dummyMonitor));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor));

    kscmr_removeAllMonitors(&list);

    XCTAssertEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
    XCTAssertEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
}

- (void)testRunningMonitorsAreNotRemoved
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &g_dummyMonitor));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor));
    kscmr_installMonitors(&list);

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_removeAllMonitors(&list);
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertNotEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
    XCTAssertNotEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    XCTAssertTrue(g_dummyRunning);
    kscmr_uninstallAllMonitors(&list);
}

- (void)testAddingAndRemovingMonitorsWithUniqueIds
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"First monitor should be successfully added.");
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor),
                  @"Second monitor should be successfully added.");

    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The dummy monitor should be running.");
    XCTAssertTrue(g_secondDummyRunning, @"The second dummy monitor should be running.");

    kscmr_removeMonitor(&list, "Dummy Monitor");

    XCTAssertFalse(g_dummyRunning, @"The dummy monitor should not be running after removal.");
    XCTAssertTrue(g_secondDummyRunning, @"The second dummy monitor should still be running.");
}

#pragma mark - Monitor Lookup Tests

- (void)testGetMonitorById
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *result = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(result != NULL && strcmp(result->monitorId, g_dummyMonitor.monitorId) == 0,
                  @"Should return the correct monitor.");
}

- (void)testGetMonitorByIdNotFound
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *result = kscmr_getMonitor(&list, "Nonexistent Monitor");
    XCTAssertTrue(result == NULL, @"Should return NULL for nonexistent monitor.");
}

- (void)testGetMonitorByIdFromEmptyList
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));

    const KSCrashMonitorAPI *result = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(result == NULL, @"Should return NULL when list is empty.");
}

- (void)testGetMonitorByIdWithNullId
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *result = kscmr_getMonitor(&list, NULL);
    XCTAssertTrue(result == NULL, @"Should return NULL when searching for NULL id.");
}

- (void)testGetMonitorByIdWithMultipleMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"First monitor should be successfully added.");
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor),
                  @"Second monitor should be successfully added.");

    const KSCrashMonitorAPI *result1 = kscmr_getMonitor(&list, "Dummy Monitor");
    const KSCrashMonitorAPI *result2 = kscmr_getMonitor(&list, "Second Dummy Monitor");

    XCTAssertTrue(result1 != NULL && strcmp(result1->monitorId, g_dummyMonitor.monitorId) == 0,
                  @"Should return the first monitor.");
    XCTAssertTrue(result2 != NULL && strcmp(result2->monitorId, g_secondDummyMonitor.monitorId) == 0,
                  @"Should return the second monitor.");
}

- (void)testGetMonitorByIdAfterRemoval
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *resultBefore = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(resultBefore != NULL && strcmp(resultBefore->monitorId, g_dummyMonitor.monitorId) == 0,
                  @"Should find monitor before removal.");

    kscmr_removeMonitor(&list, "Dummy Monitor");

    const KSCrashMonitorAPI *resultAfter = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(resultAfter == NULL, @"Should return NULL after monitor is removed.");
}

#pragma mark - Disable Async-Safe Monitors Tests

- (void)testUninstallAsyncSafeMonitorsUninstallsAsyncSafeMonitor
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"Async-safe monitor should be running after activation.");

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyRunning, @"Async-safe monitor should not be running.");
}

- (void)testUninstallAsyncSafeMonitorsLeavesNonAsyncSafeRunning
{
    // g_secondDummyMonitor uses default monitorFlags (KSCrashMonitorFlagNone)
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_secondDummyRunning, @"Non-async-safe monitor should be running after activation.");

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertTrue(g_secondDummyRunning, @"Non-async-safe monitor should still be running.");
}

- (void)testUninstallAsyncSafeMonitorsSelectiveFiltering
{
    // g_dummyMonitor has KSCrashMonitorFlagAsyncSafe
    // g_secondDummyMonitor has KSCrashMonitorFlagNone (default)
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"Async-safe monitor should be running after activation.");
    XCTAssertTrue(g_secondDummyRunning, @"Non-async-safe monitor should be running after activation.");

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyRunning, @"Async-safe monitor should not be running.");
    XCTAssertTrue(g_secondDummyRunning, @"Non-async-safe monitor should still be running.");
}

- (void)testUninstallAsyncSafeMonitorsOnEmptyList
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Should not crash on empty list
    kscmr_uninstallAsyncSafeMonitors(&list);
}

- (void)testUninstallAsyncSafeMonitorsWithCombinedFlags
{
    // A monitor with multiple flags including AsyncSafe should still not be running
    KSCrashMonitorAPI combinedMonitor = g_dummyMonitor;
    combinedMonitor.flags = KSCrashMonitorFlagAsyncSafe | KSCrashMonitorFlagPlugin;

    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &combinedMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"Combined-flags monitor should be running after activation.");

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyRunning, @"Monitor with AsyncSafe flag should not be running regardless of other flags.");
}

- (void)testUninstallAsyncSafeMonitorsSkipsPluginsWithoutAskingThem
{
    // A plugin declaring AsyncSafe is still a plugin: a crash handler stops only built-ins.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning);

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"A plugin is never uninstalled from inside a crash handler.");
}

- (void)testUninstallAsyncSafeMonitorsIdempotent
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_installMonitors(&list);

    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyRunning);
    XCTAssertTrue(g_secondDummyRunning);

    // Calling again should not change anything
    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyRunning, @"Async-safe monitor should still not be running after second call.");
    XCTAssertTrue(g_secondDummyRunning, @"Non-async-safe monitor should still be enabled after second call.");
}

#pragma mark - What the System Knows About a Monitor

static void addContextualInfo(KSCrashMonitorAPIList *list, KSCrash_ExceptionHandlingRequirements requirements)
{
    static KSCrash_MonitorContext context;
    memset(&context, 0, sizeof(context));
    context.requirements = requirements;
    kscmr_willHandleEvent(list, &context);
    free((void *)g_copiedEventID);
    g_copiedEventID = strdup(context.eventID);
}

- (void)testIdAndFlagsAreCopiedWhenAdded
{
    // The system works from its own copy, so what the monitor does to its table afterwards
    // changes nothing, and the id need not outlive the add.
    char idStorage[] = "Dummy Monitor";
    g_dummyMonitor.monitorId = idStorage;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);

    memset(idStorage, 'x', sizeof(idStorage) - 1);
    g_dummyMonitor.monitorId = "Renamed";
    g_dummyMonitor.flags = KSCrashMonitorFlagNone;

    const KSCrashMonitorAPI *registered = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(registered != NULL);
    XCTAssertEqual(strcmp(registered->monitorId, "Dummy Monitor"), 0);
    XCTAssertTrue(registered->monitorId == list.entries[0].monitorId, @"The copy names itself by its own storage.");
    XCTAssertTrue(kscmr_getMonitor(&list, "Renamed") == NULL);

    // Still async-safe to the system: a crash handler stops it.
    kscmr_installMonitors(&list);
    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
}

- (void)testTheSystemHoldsWhetherAPluginIsRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "Dummy Monitor"));

    kscmr_installMonitors(&list);
    XCTAssertTrue(g_dummyRunning, @"The plugin is told.");
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
    // What the plugin itself holds does not matter.
    g_dummyRunning = false;
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Dummy Monitor"));

    kscmr_uninstallMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
}

- (void)testAMonitorHearsOnlyChanges
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    kscmr_installMonitor(&list, "Dummy Monitor");
    XCTAssertEqual(g_dummyInstallCalls, 1, @"Installing a monitor that is running tells it nothing.");

    kscmr_uninstallAllMonitors(&list);
    kscmr_uninstallMonitor(&list, "Dummy Monitor");
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertEqual(g_dummyUninstallCalls, 1, @"Uninstalling a monitor that is not running tells it nothing.");
}

- (void)testTheSystemHoldsWhetherABuiltInIsRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
    // What the built-in itself holds does not matter either.
    g_dummyRunning = false;
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Dummy Monitor"));
}

- (void)testAPluginsHookRunsOnAnAsyncSafeEventOnlyWhileItIsRunning
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);

    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strlen(g_copiedEventID), 0u, @"The hook of a plugin that is not running does not run.");

    kscmr_installMonitors(&list);
    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strcmp(g_copiedEventID, g_eventID), 0, @"A running plugin's hook runs.");
}

static KSCrashMonitorAPIList *g_listUnderChange = NULL;
static int g_hookRunsDuringChanges = 0;

/** Raises an event while the plugin is starting or stopping, the way a crash on another thread
 *  could, and counts whether the plugin's hook ran for it.
 */
static void raiseAnEventDuringAChange(void)
{
    addContextualInfo(g_listUnderChange, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    if (strcmp(g_copiedEventID, g_eventID) == 0) {
        g_hookRunsDuringChanges++;
    }
}

static bool onInstallRaisingAnEvent(__unused void *context)
{
    g_dummyRunning = true;
    raiseAnEventDuringAChange();
    return true;
}

static void onUninstallRaisingAnEvent(__unused void *context)
{
    g_dummyRunning = false;
    raiseAnEventDuringAChange();
}

- (void)testAPluginsHookDoesNotRunWhileItIsStartingOrStopping
{
    g_dummyMonitor.onInstall = onInstallRaisingAnEvent;
    g_dummyMonitor.onUninstall = onUninstallRaisingAnEvent;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listUnderChange = &list;
    g_hookRunsDuringChanges = 0;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);

    kscmr_installMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(g_dummyRunning);
    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strcmp(g_copiedEventID, g_eventID), 0, @"Once started, the hook runs.");

    kscmr_uninstallMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyRunning);
    XCTAssertEqual(g_hookRunsDuringChanges, 0);
    g_listUnderChange = NULL;
}

static bool g_addFromOnUninstallResult = true;

static void onUninstallAddingAMonitor(__unused void *context)
{
    g_dummyRunning = false;
    g_addFromOnUninstallResult = kscmr_addPluginMonitor(g_listUnderChange, &g_secondDummyMonitor);
}

- (void)testAnAddFromAnOnUninstallDuringARemovalIsRefused
{
    g_dummyMonitor.onUninstall = onUninstallAddingAMonitor;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listUnderChange = &list;
    g_addFromOnUninstallResult = true;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_removeMonitor(&list, "Dummy Monitor");
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertFalse(g_addFromOnUninstallResult);
    XCTAssertFalse(g_dummyRunning, @"The removal still finished.");
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        XCTAssertEqual(list.entries[i].state, KSCrashMonitorEntryFree);
    }
    g_listUnderChange = NULL;
}

- (void)testAChangeThatOverlapsAnotherIsRefused
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    atomic_store(&list.isChanging, true);  // Another thread's add or removal is under way.

    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor));
    kscmr_removeMonitor(&list, "Dummy Monitor");
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertTrue(kscmr_getMonitor(&list, "Dummy Monitor") != NULL, @"The overlapping removal was not made.");
    XCTAssertTrue(kscmr_getMonitor(&list, "Second Dummy Monitor") == NULL, @"The overlapping add was not made.");

    atomic_store(&list.isChanging, false);
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor), @"Once it ends, changes go through.");
}

static const char *const kTooLongMonitorId = "A-monitor-id-that-runs-past-the-sixty-four-bytes-the-registry-keeps";

- (void)testAnIdTooLongToKeepWholeIsRefused
{
    g_dummyMonitor.monitorId = kTooLongMonitorId;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    XCTAssertTrue(kscmr_getMonitor(&list, kTooLongMonitorId) == NULL);
}

- (void)testAMonitorWithoutAnIdIsRefused
{
    // Every call after the add names the monitor by its id, so one without an id could never
    // be installed, asked about or removed.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI unset = {};
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &unset), @"A table that sets nothing has no id.");
    g_dummyMonitor.monitorId = NULL;
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    g_dummyMonitor.monitorId = "";
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        XCTAssertEqual(list.entries[i].state, KSCrashMonitorEntryFree);
    }
}

- (void)testAMonitorWithoutAHookIsSkipped
{
    g_dummyMonitor.willHandleEvent = NULL;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_installMonitors(&list);

    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strlen(g_copiedEventID), 0u);
}

- (void)testAPluginInABuiltInsFreedSlotIsStillAPlugin
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_removeMonitor(&list, "Dummy Monitor");
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    XCTAssertTrue(list.entries[0].state == KSCrashMonitorEntryLive &&
                      list.entries[0].api.onInstall == g_secondDummyMonitor.onInstall,
                  @"The plugin took the built-in's entry.");
    XCTAssertEqual(list.entries[0].kind, KSCrashMonitorKindPlugin);

    // A crash handler stops only built-ins, so it leaves this one alone.
    kscmr_installMonitors(&list);
    kscmr_uninstallAsyncSafeMonitors(&list);
    XCTAssertTrue(kscmr_isMonitorRunning(&list, "Second Dummy Monitor"));
}

@end
