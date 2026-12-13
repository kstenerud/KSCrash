//
//  KSCrashMonitorSelection_Tests.m
//
//  Created by Mischan Toosarani-Hausberger on 2026-07-09.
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
#import "KSSystemCapabilities.h"

#import "KSCrashC.h"
#import "KSCrashCConfiguration.h"
#import "KSCrashMonitor.h"
#import "KSCrashMonitorAPI.h"
#import "KSCrashMonitorType.h"
#import "MonitorTestControl.h"

extern void kscm_testcode_resetState(void);
struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;
extern void kscrash_testcode_setMonitors(KSCrashMonitorType monitorTypes);
extern bool kscrash_testcode_setPluginMonitors(KSCrashMonitorAPI *apis, int count);
extern void kscmr_testcode_setMisuseAsserts(bool asserts);
extern KSCrashInstallErrorCode kscrash_testcode_exchangeInstallState(bool installed, KSCrashInstallErrorCode failure,
                                                                     bool *wasInstalled);

static const char *pluginMonitorId(__unused void *context) { return "TestPlugin"; }
static KSCrashMonitorFlag pluginMonitorFlags(__unused void *context) { return KSCrashMonitorFlagPlugin; }
static bool g_pluginRunning = false;
static bool pluginOnInstall(__unused void *context)
{
    g_pluginRunning = true;
    return true;
}
static void pluginOnUninstall(__unused void *context) { g_pluginRunning = false; }

@interface KSCrashMonitorSelection_Tests : XCTestCase
@end

@implementation KSCrashMonitorSelection_Tests

- (void)setUp
{
    [super setUp];
    g_savedMonitorState = kscm_testcode_saveState();
    kscm_testcode_resetState();
}

- (void)tearDown
{
    kscm_testcode_restoreState(g_savedMonitorState);
    [super tearDown];
}

- (void)testCustomMonitorMaskRegistersRequiredInfrastructureMonitors
{
    kscrash_testcode_setMonitors(KSCrashMonitorTypeUserReported);

    XCTAssertNotEqual(kscm_getMonitor("UserReported"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("System"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("Lifecycle"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("UserInfo"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("Resource"), NULL);

    XCTAssertEqual(kscm_getMonitor("Signal"), NULL);
    XCTAssertEqual(kscm_getMonitor("MachException"), NULL);
    XCTAssertEqual(kscm_getMonitor("NSException"), NULL);
    XCTAssertEqual(kscm_getMonitor("Zombie"), NULL);
}

- (void)testUserReportedIsAlwaysRegistered
{
    kscrash_testcode_setMonitors(KSCrashMonitorTypeNone);
    XCTAssertNotEqual(kscm_getMonitor("UserReported"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("System"), NULL);
    XCTAssertEqual(kscm_getMonitor("Signal"), NULL);
}

- (void)testAFailedInstallIsFinal
{
    // Stands in a process whose install failed. A later call of either kind gets that failure
    // back without running, so it creates nothing and registers nothing.
    bool wasInstalled = false;
    KSCrashInstallErrorCode previousFailure =
        kscrash_testcode_exchangeInstallState(false, KSCrashInstallErrorCouldNotCreatePath, &wasInstalled);
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    KSCrashCConfiguration config = KSCrashCConfiguration_Default();

    KSCrashInstallFailure failure = { 0 };
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    XCTAssertEqual(failure.callCount, 1, @"only the call that failed has got the failure");

    XCTAssertEqual(kscrash_install(root.fileSystemRepresentation, &config), KSCrashInstallErrorCouldNotCreatePath);
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    XCTAssertEqual(failure.code, KSCrashInstallErrorCouldNotCreatePath);
    XCTAssertEqual(failure.callCount, 2, @"the count says this call did not try");

    XCTAssertEqual(kscrash_installForCorpseReporting(root.fileSystemRepresentation, NULL, 0),
                   KSCrashInstallErrorCouldNotCreatePath);
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    XCTAssertEqual(failure.callCount, 3);
    XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:root]);
    XCTAssertFalse(kscrash_isInstalled());

    bool ignored = false;
    kscrash_testcode_exchangeInstallState(wasInstalled, previousFailure, &ignored);
    if (previousFailure == KSCrashInstallErrorNone) {
        XCTAssertFalse(kscrash_getInstallFailure(&failure), @"no install has failed, so there is no failure to read");
    }
}

- (void)testDefaultSetIsEveryDetectorButZombie
{
    kscrash_testcode_setMonitors(KSCrashMonitorTypeDefault);
    // Only the detectors this platform compiles in can register.
    NSMutableArray<NSString *> *expected =
        [@[ @"CPPException", @"NSException", @"Termination", @"Watchdog" ] mutableCopy];
#if KSCRASH_HAS_MACH
    [expected addObject:@"MachException"];
#endif
#if KSCRASH_HAS_SIGNAL
    [expected addObject:@"Signal"];
#endif
    for (NSString *monitor in expected) {
        XCTAssertNotEqual(kscm_getMonitor(monitor.UTF8String), NULL, @"%@", monitor);
    }
    XCTAssertEqual(kscm_getMonitor("Zombie"), NULL);
    // An install selects once; a second selection starts from an empty registry the same way.
    kscm_testcode_resetState();
    kscrash_testcode_setMonitors(KSCrashMonitorTypeAll);
    XCTAssertNotEqual(kscm_getMonitor("Zombie"), NULL);
}

- (void)testARefusedPluginFailsTheCorpseInstall
{
    // A reporter-only process exists to run its plugins, so one it cannot register leaves
    // nothing worth installing.
    if (kscrash_isInstalled()) {
        XCTSkip(@"Another suite installed this process first, so a corpse install is refused as "
                @"already installed before it reaches its plugins.");
    }
    KSCrashMonitorAPI apis[KSC_MAX_PLUGINS + 1];
    for (size_t i = 0; i < sizeof(apis) / sizeof(apis[0]); i++) {
        memset(&apis[i], 0, sizeof(apis[i]));
        kscma_initAPI(&apis[i]);
        apis[i].monitorId = pluginMonitorId;
    }
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];

    XCTAssertEqual(kscrash_installForCorpseReporting(root.fileSystemRepresentation, apis, KSC_MAX_PLUGINS + 1),
                   KSCrashInstallErrorCouldNotRegisterPlugin);
    XCTAssertFalse(kscrash_isInstalled());
    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);
    [NSFileManager.defaultManager removeItemAtPath:root error:nil];
    KSCrashInstallFailure failure = { 0 };
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    XCTAssertEqual(failure.code, KSCrashInstallErrorCouldNotRegisterPlugin);
    XCTAssertEqual(failure.monitorID, NULL, @"too many plugins is about no one plugin");
    XCTAssertEqual(failure.callCount, 1);

    // A failed install is final, so without this every later install in the process would fail.
    bool ignored = false;
    kscrash_testcode_exchangeInstallState(false, KSCrashInstallErrorNone, &ignored);
}

- (void)testTheInstallFailureNamesThePluginTheRegistryRefused
{
    if (kscrash_isInstalled()) {
        XCTSkip(@"Another suite installed this process first, so a corpse install is refused as "
                @"already installed before it reaches its plugins.");
    }
    // Two plugins under one id: the registry takes the first and refuses the second.
    KSCrashMonitorAPI apis[2];
    for (size_t i = 0; i < sizeof(apis) / sizeof(apis[0]); i++) {
        memset(&apis[i], 0, sizeof(apis[i]));
        kscma_initAPI(&apis[i]);
        apis[i].monitorId = pluginMonitorId;
    }
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];

    // A duplicate id asserts in a debug build; this test is about what the install says of it.
    kscmr_testcode_setMisuseAsserts(false);
    KSCrashInstallErrorCode result = kscrash_installForCorpseReporting(root.fileSystemRepresentation, apis, 2);
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertEqual(result, KSCrashInstallErrorCouldNotRegisterPlugin);
    [NSFileManager.defaultManager removeItemAtPath:root error:nil];
    KSCrashInstallFailure failure = { 0 };
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    if (failure.monitorID != NULL) {
        XCTAssertEqualObjects(@(failure.monitorID), @"TestPlugin");
    } else {
        XCTFail(@"the failure names no plugin");
    }
    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);

    bool ignored = false;
    kscrash_testcode_exchangeInstallState(false, KSCrashInstallErrorNone, &ignored);
}

- (void)testTheInstallFailureSaysWhichFolderCouldNotBeCreatedAndWhy
{
    if (kscrash_isInstalled()) {
        XCTSkip(@"Another suite installed this process first, so a corpse install is refused as "
                @"already installed before it creates anything.");
    }
    // A file where the install's folder would go, so nothing can be created below it.
    NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSData.data writeToFile:file atomically:YES]);
    NSString *root = [file stringByAppendingPathComponent:@"KSCrash"];

    XCTAssertEqual(kscrash_installForCorpseReporting(root.fileSystemRepresentation, NULL, 0),
                   KSCrashInstallErrorCouldNotCreatePath);
    KSCrashInstallFailure failure = { 0 };
    XCTAssertTrue(kscrash_getInstallFailure(&failure));
    if (failure.path != NULL) {
        XCTAssertEqual(failure.code, KSCrashInstallErrorCouldNotCreatePath);
        XCTAssertTrue([@(failure.path) hasPrefix:root], @"%s", failure.path);
        XCTAssertEqual(failure.systemError, ENOTDIR);
    } else {
        XCTFail(@"the failure names no path");
    }
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];

    bool ignored = false;
    kscrash_testcode_exchangeInstallState(false, KSCrashInstallErrorNone, &ignored);
}

- (void)testAFailedInstallLeavesNoMonitorRegistered
{
    // A failed install releases the plugin objects the registry's context pointers refer to,
    // so no entry may outlive the install attempt, and the built-ins go with them.
    kscrash_testcode_setMonitors(KSCrashMonitorTypeNone);
    KSCrashMonitorAPI api = { 0 };
    kscma_initAPI(&api);
    api.monitorId = pluginMonitorId;
    api.monitorFlags = pluginMonitorFlags;
    api.onInstall = pluginOnInstall;
    api.onUninstall = pluginOnUninstall;
    XCTAssertTrue(kscrash_testcode_setPluginMonitors(&api, 1));
    XCTAssertNotEqual(kscm_getMonitor("TestPlugin"), NULL);
    XCTAssertNotEqual(kscm_getMonitor("UserReported"), NULL);

    kscm_removeAllMonitors();

    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);
    XCTAssertEqual(kscm_getMonitor("UserReported"), NULL);
    XCTAssertFalse(g_pluginRunning);
}

- (void)testAnInstallThatFailsOnItsPluginsTakesEveryMonitorBackOut
{
    if (kscrash_isInstalled()) {
        XCTSkip(@"Another suite installed this process first, so the install is refused as already "
                @"installed before it reaches its plugins.");
    }
    // Two plugins under one id: the registry takes the first and refuses the second, after the
    // built-ins are in.
    KSCrashMonitorAPI apis[2];
    for (size_t i = 0; i < sizeof(apis) / sizeof(apis[0]); i++) {
        memset(&apis[i], 0, sizeof(apis[i]));
        kscma_initAPI(&apis[i]);
        apis[i].monitorId = pluginMonitorId;
        apis[i].monitorFlags = pluginMonitorFlags;
    }
    static char secondContext;
    apis[1].context = &secondContext;
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    KSCrashCConfiguration config = KSCrashCConfiguration_Default();
    config.monitors = KSCrashMonitorTypeNone;
    config.plugins.apis = apis;
    config.plugins.length = 2;

    kscmr_testcode_setMisuseAsserts(false);
    KSCrashInstallErrorCode result = kscrash_install(root.fileSystemRepresentation, &config);
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertEqual(result, KSCrashInstallErrorCouldNotRegisterPlugin);
    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);
    XCTAssertEqual(kscm_getMonitor("UserReported"), NULL);
    XCTAssertFalse(kscrash_isInstalled());
    [NSFileManager.defaultManager removeItemAtPath:root error:nil];

    // A failed install is final, so without this every later install in the process would fail.
    bool ignored = false;
    kscrash_testcode_exchangeInstallState(false, KSCrashInstallErrorNone, &ignored);
}

- (void)testARefusedPluginFailsTheInstallInsteadOfSilentlyDroppingIt
{
    // Two plugins of one configuration under the same id. The registry takes the first and
    // refuses the second, and the install must report that rather than succeed without the
    // coverage it was configured with. The refusal asserts in debug builds; the seam turns
    // that off for this one test.
    KSCrashMonitorAPI apis[2];
    for (size_t i = 0; i < sizeof(apis) / sizeof(apis[0]); i++) {
        memset(&apis[i], 0, sizeof(apis[i]));
        kscma_initAPI(&apis[i]);
        apis[i].monitorId = pluginMonitorId;
        apis[i].monitorFlags = pluginMonitorFlags;
        apis[i].onInstall = pluginOnInstall;
        apis[i].onUninstall = pluginOnUninstall;
    }
    // A context of its own is what makes the second a different monitor from the first.
    static char secondContext;
    apis[1].context = &secondContext;

    kscmr_testcode_setMisuseAsserts(false);
    bool installed = kscrash_testcode_setPluginMonitors(apis, 2);
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertFalse(installed);

    // The install that failed then takes out what it did register.
    kscm_removeAllMonitors();
    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);
}

@end
