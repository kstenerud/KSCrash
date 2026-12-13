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
static bool g_dummyEnabledState = false;
static bool g_dummyPostMonitorsEnabled = false;
static bool g_dummyPostSystemEnabled = false;
static const char *const g_eventID = "TestEventID";
static const char *g_copiedEventID = NULL;

static KSCrash_ExceptionHandlerCallbacks dummyExceptionHandlerCallbacks;
static void dummyInit(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    dummyExceptionHandlerCallbacks = *callbacks;
}

static int g_dummyMonitorIdCalls = 0;
static const char *dummyMonitorId(__unused void *context)
{
    g_dummyMonitorIdCalls++;
    return "Dummy Monitor";
}
static const char *newMonitorId(__unused void *context) { return "New Monitor"; }

// How often the registry asked the first monitor anything, to show what a crash handler skips.
static int g_dummyIsEnabledCalls = 0;
static int g_dummyMonitorFlagsCalls = 0;

static KSCrashMonitorFlag dummyMonitorFlags(__unused void *context)
{
    g_dummyMonitorFlagsCalls++;
    return KSCrashMonitorFlagAsyncSafe;
}

static int g_dummySetEnabledCalls = 0;
static void dummySetEnabled(bool isEnabled, __unused void *context)
{
    g_dummySetEnabledCalls++;
    g_dummyEnabledState = isEnabled;
}
static bool dummyIsEnabled(__unused void *context)
{
    g_dummyIsEnabledCalls++;
    return g_dummyEnabledState;
}
static void dummyAddContextualInfoToEvent(struct KSCrash_MonitorContext *eventContext, __unused void *context)
{
    if (eventContext != NULL) {
        strncpy(eventContext->eventID, g_eventID, sizeof(eventContext->eventID));
    }
}

static void dummyNotifyPostMonitorsEnabled(__unused void *context) { g_dummyPostMonitorsEnabled = true; }
static void dummyNotifyPostSystemEnable(__unused void *context) { g_dummyPostSystemEnabled = true; }

// Second monitor
static KSCrash_ExceptionHandlerCallbacks secondDummyExceptionHandlerCallbacks;
static void secondDummyInit(KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context)
{
    secondDummyExceptionHandlerCallbacks = *callbacks;
}

static const char *secondDummyMonitorId(__unused void *context) { return "Second Dummy Monitor"; }

static bool g_secondDummyEnabledState = false;
// static const char *const g_secondEventID = "SecondEventID";

static void secondDummySetEnabled(bool isEnabled, __unused void *context) { g_secondDummyEnabledState = isEnabled; }
static int g_secondDummyIsEnabledCalls = 0;
static bool secondDummyIsEnabled(__unused void *context)
{
    g_secondDummyIsEnabledCalls++;
    return g_secondDummyEnabledState;
}

// Uses only AsyncSafe (no DebuggerUnsafe) so the test works under a debugger too.
static KSCrashMonitorFlag combinedMonitorFlags(__unused void *context)
{
    return KSCrashMonitorFlagAsyncSafe | KSCrashMonitorFlagPlugin;
}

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
    kscma_initAPI(&g_dummyMonitor);
    g_dummyMonitor.init = dummyInit;
    g_dummyMonitor.monitorId = dummyMonitorId;
    g_dummyMonitor.monitorFlags = dummyMonitorFlags;
    g_dummyMonitor.setEnabled = dummySetEnabled;
    g_dummyMonitor.isEnabled = dummyIsEnabled;
    g_dummyMonitor.addContextualInfoToEvent = dummyAddContextualInfoToEvent;
    g_dummyMonitor.notifyPostMonitorsEnabled = dummyNotifyPostMonitorsEnabled;
    g_dummyMonitor.notifyPostSystemEnable = dummyNotifyPostSystemEnable;
    g_dummyEnabledState = false;
    g_dummyIsEnabledCalls = 0;
    g_dummyMonitorFlagsCalls = 0;
    g_dummyMonitorIdCalls = 0;
    g_dummySetEnabledCalls = 0;
    g_dummyPostMonitorsEnabled = false;
    g_dummyPostSystemEnabled = false;
    // Second monitor
    memset(&g_secondDummyMonitor, 0, sizeof(g_secondDummyMonitor));
    kscma_initAPI(&g_secondDummyMonitor);
    g_secondDummyMonitor.init = secondDummyInit;
    g_secondDummyMonitor.monitorId = secondDummyMonitorId;
    g_secondDummyMonitor.setEnabled = secondDummySetEnabled;
    g_secondDummyMonitor.isEnabled = secondDummyIsEnabled;
    g_secondDummyEnabledState = false;
    g_secondDummyIsEnabledCalls = 0;
}

#pragma mark - Monitor Activation Tests

- (void)testAddingAndActivatingMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The monitor should be enabled after activation.");
}

- (void)testNotifyPostSystemEnableFiresCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertFalse(g_dummyPostSystemEnabled, @"Post-system-enable should not have fired yet.");
    kscmr_notifyPostSystemEnable(&list);
    XCTAssertTrue(g_dummyPostSystemEnabled, @"Post-system-enable callback should have fired.");
}

- (void)testNotifyPostSystemEnableSkipsDisabledMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    // Don't enable — monitor stays disabled
    XCTAssertFalse(g_dummyEnabledState);
    kscmr_notifyPostSystemEnable(&list);
    XCTAssertFalse(g_dummyPostSystemEnabled, @"Disabled monitors should not receive post-system-enable.");
}

- (void)testNotifyPostMonitorsEnabledFiresCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertFalse(g_dummyPostMonitorsEnabled, @"Post-monitors-enabled should not have fired yet.");
    kscmr_notifyPostMonitorsEnabled(&list);
    XCTAssertTrue(g_dummyPostMonitorsEnabled, @"Post-monitors-enabled callback should have fired.");
}

- (void)testNotifyPostMonitorsEnabledSkipsDisabledMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    // Don't enable — monitor stays disabled
    XCTAssertFalse(g_dummyEnabledState);
    kscmr_notifyPostMonitorsEnabled(&list);
    XCTAssertFalse(g_dummyPostMonitorsEnabled, @"Disabled monitors should not receive post-monitors-enabled.");
}

- (void)testNotifyPostMonitorsEnabledSkipsNullCallback
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_dummyMonitor.notifyPostMonitorsEnabled = NULL;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    // Should not crash
    kscmr_notifyPostMonitorsEnabled(&list);
}

- (void)testDisablingAllMonitors
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The monitor should be enabled before disabling.");
    kscmr_disableAllMonitors(&list);  // Disable all monitors
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL), @"The monitor should be disabled after calling disable all.");
}

- (void)testEnableMonitorsReturnsTrue
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    XCTAssertTrue(kscmr_enableMonitors(&list),
                  @"enableMonitors should return true when at least one monitor is enabled.");
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The monitor should be enabled.");
}

- (void)testEnableMonitorsReturnsFalseWhenNoMonitorsActive
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Don't add any monitors
    XCTAssertFalse(kscmr_enableMonitors(&list), @"enableMonitors should return false when no monitors are active.");
}

- (void)testEnableMonitorsReturnsFalseWhenAllMonitorsDisabled
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI alwaysDisabledMonitor = g_dummyMonitor;
    alwaysDisabledMonitor.setEnabled =
        (void (*)(bool, void *))(void *)imp_implementationWithBlock(^(__unused bool isEnabled, __unused void *ctx) {
            // pass
        });
    alwaysDisabledMonitor.isEnabled = (bool (*)(void *))(void *)imp_implementationWithBlock(^(__unused void *ctx) {
        return false;
    });

    // Only a built-in can fail to turn on; the system holds a plugin's state.
    XCTAssertTrue(kscmr_addBuiltInMonitor(&list, &alwaysDisabledMonitor), @"Monitor should be successfully added.");
    XCTAssertFalse(kscmr_enableMonitors(&list), @"enableMonitors should return false when all monitors are disabled.");
}

#pragma mark - Monitor API Null Checks

- (void)testAddMonitorWithNullAPI
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertFalse(kscmr_addPluginMonitor(&list, NULL), @"Adding a NULL monitor should return false.");
    kscmr_enableMonitors(&list);
    // No assertion needed, just verifying no crash occurred
}

#pragma mark - Monitor Removal Tests

- (void)testRemovingMonitor
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Add the dummy monitor first
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The monitor should be enabled after adding.");

    // Remove the dummy monitor
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL), @"The monitor should be disabled after removal.");
    XCTAssertEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
}

- (void)testRemoveMonitorNotAdded
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI newMonitor = g_dummyMonitor;
    newMonitor.monitorId = newMonitorId;  // Set monitorId as a function pointer

    kscmr_removeMonitor(&list, "New Monitor");  // Remove without adding
    kscmr_enableMonitors(&list);

    // Verify that no crash occurred and the state remains unchanged
    XCTAssertFalse(newMonitor.isEnabled ? newMonitor.isEnabled(NULL) : NO,
                   @"The new monitor should not be enabled, as it was never added.");
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL), @"The dummy monitor should still be disabled as it's not related.");
}

- (void)testRemoveMonitorTwice
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Add and then remove the dummy monitor
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The monitor should be enabled after adding.");

    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL), @"The monitor should be disabled after the first removal.");

    // Try to remove the dummy monitor again
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL),
                   @"The monitor should remain disabled after a second removal attempt.");
}

- (void)testNoMonitorIsAddedOnceTheEnablePassHasRun
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");
    kscmr_enableMonitors(&list);
    kscmr_removeMonitor(&list, "Dummy Monitor");

    // The monitors are fixed for the run, so neither a new monitor nor the removed one goes
    // in. The refusal asserts in debug builds; the seam turns that off here.
    kscmr_testcode_setMisuseAsserts(false);
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    XCTAssertFalse(kscmr_addBuiltInMonitor(&list, &g_secondDummyMonitor));
    XCTAssertFalse(kscmr_enableMonitors(&list), @"and the pass does not run again");
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
    XCTAssertEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL));
}

static KSCrashMonitorAPIList *g_listToAddToWhenEnabled = NULL;
static bool g_addedFromEnableCallback = false;

static void addsAnotherMonitorWhenEnabled(bool isEnabled, __unused void *context)
{
    if (isEnabled) {
        g_addedFromEnableCallback = kscmr_addPluginMonitor(g_listToAddToWhenEnabled, &g_secondDummyMonitor);
    }
}

- (void)testAnAddFromAMonitorsOwnEnableCallbackIsRefused
{
    // The pass may already have gone by the entry such an add would land in, so nothing would
    // ever enable it. The monitors are fixed before the first monitor is told.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listToAddToWhenEnabled = &list;
    g_addedFromEnableCallback = false;
    g_dummyMonitor.setEnabled = addsAnotherMonitorWhenEnabled;
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor));

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_enableMonitors(&list);
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertFalse(g_addedFromEnableCallback);
    XCTAssertEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    g_listToAddToWhenEnabled = NULL;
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
    kscmr_enableMonitors(&list);

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_removeAllMonitors(&list);
    kscmr_testcode_setMisuseAsserts(true);

    XCTAssertNotEqual(kscmr_getMonitor(&list, "Dummy Monitor"), NULL);
    XCTAssertNotEqual(kscmr_getMonitor(&list, "Second Dummy Monitor"), NULL);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL));
    kscmr_disableAllMonitors(&list);
}

- (void)testAddingAndRemovingMonitorsWithUniqueIds
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"First monitor should be successfully added.");
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_secondDummyMonitor),
                  @"Second monitor should be successfully added.");

    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyMonitor.isEnabled(NULL), @"The dummy monitor should be enabled.");
    XCTAssertTrue(g_secondDummyMonitor.isEnabled(NULL), @"The second dummy monitor should be enabled.");

    kscmr_removeMonitor(&list, "Dummy Monitor");

    XCTAssertFalse(g_dummyMonitor.isEnabled(NULL), @"The dummy monitor should be disabled after removal.");
    XCTAssertTrue(g_secondDummyMonitor.isEnabled(NULL), @"The second dummy monitor should remain enabled.");
}

#pragma mark - Monitor Lookup Tests

- (void)testGetMonitorById
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *result = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(result != NULL && result->monitorId == g_dummyMonitor.monitorId,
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

    XCTAssertTrue(result1 != NULL && result1->monitorId == g_dummyMonitor.monitorId,
                  @"Should return the first monitor.");
    XCTAssertTrue(result2 != NULL && result2->monitorId == g_secondDummyMonitor.monitorId,
                  @"Should return the second monitor.");
}

- (void)testGetMonitorByIdAfterRemoval
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertTrue(kscmr_addPluginMonitor(&list, &g_dummyMonitor), @"Monitor should be successfully added.");

    const KSCrashMonitorAPI *resultBefore = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(resultBefore != NULL && resultBefore->monitorId == g_dummyMonitor.monitorId,
                  @"Should find monitor before removal.");

    kscmr_removeMonitor(&list, "Dummy Monitor");

    const KSCrashMonitorAPI *resultAfter = kscmr_getMonitor(&list, "Dummy Monitor");
    XCTAssertTrue(resultAfter == NULL, @"Should return NULL after monitor is removed.");
}

#pragma mark - Disable Async-Safe Monitors Tests

- (void)testDisableAsyncSafeMonitorsDisablesAsyncSafeMonitor
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState, @"Async-safe monitor should be enabled after activation.");

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyEnabledState, @"Async-safe monitor should be disabled.");
}

- (void)testDisableAsyncSafeMonitorsLeavesNonAsyncSafeEnabled
{
    // g_secondDummyMonitor uses default monitorFlags (KSCrashMonitorFlagNone)
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_secondDummyEnabledState, @"Non-async-safe monitor should be enabled after activation.");

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertTrue(g_secondDummyEnabledState, @"Non-async-safe monitor should remain enabled.");
}

- (void)testDisableAsyncSafeMonitorsSelectiveFiltering
{
    // g_dummyMonitor has KSCrashMonitorFlagAsyncSafe
    // g_secondDummyMonitor has KSCrashMonitorFlagNone (default)
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState, @"Async-safe monitor should be enabled after activation.");
    XCTAssertTrue(g_secondDummyEnabledState, @"Non-async-safe monitor should be enabled after activation.");

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyEnabledState, @"Async-safe monitor should be disabled.");
    XCTAssertTrue(g_secondDummyEnabledState, @"Non-async-safe monitor should remain enabled.");
}

- (void)testDisableAsyncSafeMonitorsOnEmptyList
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    // Should not crash on empty list
    kscmr_disableAsyncSafeMonitors(&list);
}

- (void)testDisableAsyncSafeMonitorsWithCombinedFlags
{
    // A monitor with multiple flags including AsyncSafe should still be disabled
    KSCrashMonitorAPI combinedMonitor = g_dummyMonitor;
    combinedMonitor.monitorFlags = combinedMonitorFlags;

    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &combinedMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState, @"Combined-flags monitor should be enabled after activation.");

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyEnabledState, @"Monitor with AsyncSafe flag should be disabled regardless of other flags.");
}

- (void)testDisableAsyncSafeMonitorsSkipsPluginsWithoutAskingThem
{
    // A plugin declaring AsyncSafe is still a plugin: inside a crash handler its flags are not
    // read, because reading them runs its code.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState);
    g_dummyMonitorFlagsCalls = 0;

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState, @"A plugin is never disabled from inside a crash handler.");
    XCTAssertEqual(g_dummyMonitorFlagsCalls, 0, @"A plugin's flags are never read inside a crash handler.");
}

- (void)testDisableAsyncSafeMonitorsIdempotent
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_addPluginMonitor(&list, &g_secondDummyMonitor);
    kscmr_enableMonitors(&list);

    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyEnabledState);
    XCTAssertTrue(g_secondDummyEnabledState);

    // Calling again should not change anything
    kscmr_disableAsyncSafeMonitors(&list);
    XCTAssertFalse(g_dummyEnabledState, @"Async-safe monitor should still be disabled after second call.");
    XCTAssertTrue(g_secondDummyEnabledState, @"Non-async-safe monitor should still be enabled after second call.");
}

#pragma mark - What the System Knows About a Monitor

static void addContextualInfo(KSCrashMonitorAPIList *list, KSCrash_ExceptionHandlingRequirements requirements)
{
    static KSCrash_MonitorContext context;
    memset(&context, 0, sizeof(context));
    context.requirements = requirements;
    kscmr_addContextualInfoToEvent(list, &context);
    free((void *)g_copiedEventID);
    g_copiedEventID = strdup(context.eventID);
}

- (void)testIdAndFlagsAreAskedOnceWhenAdded
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    XCTAssertEqual(g_dummyMonitorIdCalls, 1);
    XCTAssertEqual(g_dummyMonitorFlagsCalls, 1);

    kscmr_enableMonitors(&list);
    XCTAssertTrue(kscmr_getMonitor(&list, "Dummy Monitor") != NULL);
    kscmr_setMonitorEnabled(&list, "Dummy Monitor", true);
    kscmr_disableAsyncSafeMonitors(&list);
    kscmr_disableAllMonitors(&list);
    XCTAssertEqual(g_dummyMonitorIdCalls, 1, @"The id is never asked again.");
    XCTAssertEqual(g_dummyMonitorFlagsCalls, 1, @"The flags are never asked again.");
}

- (void)testTheSystemHoldsAPluginsEnabledState
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    XCTAssertFalse(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));

    kscmr_enableMonitors(&list);
    XCTAssertTrue(g_dummyEnabledState, @"The plugin is told.");
    XCTAssertTrue(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));
    // What the plugin itself says no longer matters.
    g_dummyEnabledState = false;
    XCTAssertTrue(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));

    kscmr_setMonitorEnabled(&list, "Dummy Monitor", false);
    XCTAssertFalse(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));
    XCTAssertEqual(g_dummyIsEnabledCalls, 0, @"A plugin is never asked whether it is enabled.");
}

- (void)testAPluginHearsOnlyChanges
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    kscmr_setMonitorEnabled(&list, "Dummy Monitor", true);
    XCTAssertEqual(g_dummySetEnabledCalls, 1);

    kscmr_disableAllMonitors(&list);
    kscmr_setMonitorEnabled(&list, "Dummy Monitor", false);
    kscmr_removeMonitor(&list, "Dummy Monitor");
    XCTAssertEqual(g_dummySetEnabledCalls, 2, @"Disabling an already disabled plugin tells it nothing.");
}

- (void)testABuiltInIsAskedWhetherItIsEnabled
{
    // A built-in can fail to install its handler, so its own answer counts.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addBuiltInMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);
    XCTAssertTrue(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));
    g_dummyEnabledState = false;
    XCTAssertFalse(kscmr_isMonitorEnabled(&list, "Dummy Monitor"));
}

- (void)testAPluginsHookRunsOnAnAsyncSafeEventWithoutAskingIt
{
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);

    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strlen(g_copiedEventID), 0u, @"A disabled plugin's hook does not run.");

    kscmr_enableMonitors(&list);
    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strcmp(g_copiedEventID, g_eventID), 0, @"An enabled plugin's hook runs.");
    XCTAssertEqual(g_dummyIsEnabledCalls, 0);
}

static KSCrashMonitorAPIList *g_listUnderChange = NULL;
static int g_hookRunsDuringChanges = 0;

/** Raises an event while the plugin is starting or stopping, the way a crash on another thread
 *  could, and counts whether the plugin's hook ran for it.
 */
static void setEnabledRaisingAnEvent(bool isEnabled, __unused void *context)
{
    g_dummyEnabledState = isEnabled;
    addContextualInfo(g_listUnderChange, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    if (strcmp(g_copiedEventID, g_eventID) == 0) {
        g_hookRunsDuringChanges++;
    }
}

- (void)testAPluginsHookDoesNotRunWhileItIsStartingOrStopping
{
    g_dummyMonitor.setEnabled = setEnabledRaisingAnEvent;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listUnderChange = &list;
    g_hookRunsDuringChanges = 0;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);

    kscmr_setMonitorEnabled(&list, "Dummy Monitor", true);
    XCTAssertTrue(g_dummyEnabledState);
    addContextualInfo(&list, (KSCrash_ExceptionHandlingRequirements) { .asyncSafety = true });
    XCTAssertEqual(strcmp(g_copiedEventID, g_eventID), 0, @"Once started, the hook runs.");

    kscmr_setMonitorEnabled(&list, "Dummy Monitor", false);
    XCTAssertFalse(g_dummyEnabledState);
    XCTAssertEqual(g_hookRunsDuringChanges, 0);
    g_listUnderChange = NULL;
}

static bool g_addFromDisableResult = true;

static void setEnabledAddingAMonitor(bool isEnabled, __unused void *context)
{
    g_dummyEnabledState = isEnabled;
    if (!isEnabled) {
        g_addFromDisableResult = kscmr_addPluginMonitor(g_listUnderChange, &g_secondDummyMonitor);
    }
}

- (void)testAnAddFromADisableCallbackDuringARemovalIsRefused
{
    g_dummyMonitor.setEnabled = setEnabledAddingAMonitor;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    g_listUnderChange = &list;
    g_addFromDisableResult = true;
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);

    kscmr_testcode_setMisuseAsserts(false);
    kscmr_removeMonitor(&list, "Dummy Monitor");
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertFalse(g_addFromDisableResult);
    XCTAssertFalse(g_dummyEnabledState, @"The removal still finished.");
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

static const char *tooLongMonitorId(__unused void *context)
{
    return "A-monitor-id-that-runs-past-the-sixty-four-bytes-the-registry-keeps";
}

- (void)testAnIdTooLongToKeepWholeIsRefused
{
    g_dummyMonitor.monitorId = tooLongMonitorId;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    XCTAssertTrue(kscmr_getMonitor(&list, tooLongMonitorId(NULL)) == NULL);
}

static const char *nullMonitorId(__unused void *context) { return NULL; }
static const char *emptyMonitorId(__unused void *context) { return ""; }

- (void)testAMonitorWithoutAnIdIsRefused
{
    // Every call after the add names the monitor by its id, so one without an id could never
    // be enabled, asked about or removed.
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    KSCrashMonitorAPI unset = {};
    kscma_initAPI(&unset);
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &unset), @"The default placeholder is not an id.");
    g_dummyMonitor.monitorId = nullMonitorId;
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    g_dummyMonitor.monitorId = emptyMonitorId;
    XCTAssertFalse(kscmr_addPluginMonitor(&list, &g_dummyMonitor));
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        XCTAssertEqual(list.entries[i].state, KSCrashMonitorEntryFree);
    }
}

- (void)testAMonitorWithoutAHookIsSkipped
{
    g_dummyMonitor.addContextualInfoToEvent = NULL;
    KSCrashMonitorAPIList list;
    memset(&list, 0, sizeof(list));
    kscmr_addPluginMonitor(&list, &g_dummyMonitor);
    kscmr_enableMonitors(&list);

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
                      list.entries[0].api.isEnabled == g_secondDummyMonitor.isEnabled,
                  @"The plugin took the built-in's entry.");

    g_secondDummyEnabledState = true;
    XCTAssertFalse(kscmr_isMonitorEnabled(&list, "Second Dummy Monitor"), @"The system has not enabled it.");
    XCTAssertEqual(g_secondDummyIsEnabledCalls, 0, @"It is not asked.");
}

@end
