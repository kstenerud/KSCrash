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

extern void kscm_testcode_resetState(void);
struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;
extern void kscrash_testcode_setMonitors(KSCrashMonitorType monitorTypes);
extern bool kscrash_testcode_setPluginMonitors(KSCrashMonitorAPI *apis, int count);
extern void kscmr_testcode_setMisuseAsserts(bool asserts);
extern void kscrash_testcode_uninstallPluginMonitors(void);
extern void *kscrash_testcode_savePluginMonitors(void);
extern KSCrashInstallErrorCode kscrash_testcode_exchangeInstallState(bool installed, KSCrashInstallErrorCode failure,
                                                                     bool *wasInstalled);
extern void kscrash_testcode_restorePluginMonitors(void *saved);

static const char *pluginMonitorId(__unused void *context) { return "TestPlugin"; }
static KSCrashMonitorFlag pluginMonitorFlags(__unused void *context) { return KSCrashMonitorFlagPlugin; }
static bool g_pluginEnabled = false;
static void pluginSetEnabled(bool enabled, __unused void *context) { g_pluginEnabled = enabled; }
static bool pluginIsEnabled(__unused void *context) { return g_pluginEnabled; }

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

- (void)testClearingPluginMonitorsUnregistersAndDisablesThem
{
    // A failed install releases the plugin objects the registry's context
    // pointers refer to, so the entries must not outlive the install attempt.
    void *savedPlugins = kscrash_testcode_savePluginMonitors();
    KSCrashMonitorAPI api = { 0 };
    kscma_initAPI(&api);
    api.monitorId = pluginMonitorId;
    api.monitorFlags = pluginMonitorFlags;
    api.setEnabled = pluginSetEnabled;
    api.isEnabled = pluginIsEnabled;
    XCTAssertTrue(kscrash_testcode_setPluginMonitors(&api, 1));
    XCTAssertNotEqual(kscm_getMonitor("TestPlugin"), NULL);
    kscm_setMonitorEnabled("TestPlugin", true);
    XCTAssertTrue(g_pluginEnabled);

    kscrash_testcode_uninstallPluginMonitors();

    XCTAssertEqual(kscm_getMonitor("TestPlugin"), NULL);
    // enableMonitors has already switched the plugins on by the time install
    // can fail, so removal has to turn them back off.
    XCTAssertFalse(g_pluginEnabled);
    kscrash_testcode_restorePluginMonitors(savedPlugins);
}

- (void)testARefusedPluginFailsTheInstallInsteadOfSilentlyDroppingIt
{
    // Something registered ahead of the install already owns the id (a monitor that
    // self-registers on first use, say). The registry refuses the plugin, and the install
    // must report that rather than succeed without the coverage it was configured with.
    // The refusal asserts in debug builds; the seam turns that off for this one test.
    void *savedPlugins = kscrash_testcode_savePluginMonitors();
    KSCrashMonitorAPI earlier = { 0 };
    kscma_initAPI(&earlier);
    earlier.monitorId = pluginMonitorId;
    earlier.monitorFlags = pluginMonitorFlags;
    earlier.setEnabled = pluginSetEnabled;
    earlier.isEnabled = pluginIsEnabled;
    XCTAssertTrue(kscm_addPluginMonitor(&earlier));

    // A different monitor under the same id: its own context is what makes it different.
    static char pluginContext;
    KSCrashMonitorAPI plugin = earlier;
    plugin.context = &pluginContext;
    kscmr_testcode_setMisuseAsserts(false);
    bool installed = kscrash_testcode_setPluginMonitors(&plugin, 1);
    kscmr_testcode_setMisuseAsserts(true);
    XCTAssertFalse(installed);
    // The earlier registration is untouched and nothing of the plugin's stayed behind.
    const KSCrashMonitorAPI *registered = kscm_getMonitor("TestPlugin");
    XCTAssertTrue(registered != NULL && registered->context == earlier.context);

    kscm_removeMonitor(earlier.monitorId(earlier.context));
    kscrash_testcode_restorePluginMonitors(savedPlugins);
}

@end
