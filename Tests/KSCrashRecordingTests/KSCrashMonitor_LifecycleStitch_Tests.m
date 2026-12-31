//
//  KSCrashMonitor_LifecycleStitch_Tests.m
//
//  Created by Alexander Cohen on 2026-02-28.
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

#import "KSCrashAppTransitionState.h"
#import "KSCrashMonitorContext.h"
#import "KSCrashMonitor_Lifecycle.h"
#import "KSCrashReportFields.h"
#import "KSSessionStore.h"

#include <mach/task_policy.h>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#pragma mark - Helpers

static NSString *createTempDir(void)
{
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *writeLifecycleSidecar(NSString *dir, KSCrash_LifecycleData lc)
{
    NSString *path = [dir stringByAppendingPathComponent:@"lifecycle.ksscr"];
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    NSCAssert(fd >= 0, @"Failed to open sidecar for writing: %s", path.UTF8String);
    ssize_t written = write(fd, &lc, sizeof(lc));
    NSCAssert(written == (ssize_t)sizeof(lc), @"Short write to sidecar");
    close(fd);
    return path;
}

static KSCrash_LifecycleData makeValidLifecycleData(void)
{
    KSCrash_LifecycleData lc = {};
    lc.header.magic = KSLIFECYCLE_MAGIC;
    lc.header.version = KSCrash_Lifecycle_CurrentVersion;
    lc.applicationIsActive = 1;
    lc.applicationIsInForeground = 1;
    lc.launchesSinceLastCrash = 5;
    lc.sessionsSinceLastCrash = 10;
    lc.sessionsSinceLaunch = 3;
    lc.activeDurationSinceLaunchNs = 60000000000ULL;         // 60 seconds
    lc.backgroundDurationSinceLaunchNs = 30000000000ULL;     // 30 seconds
    lc.activeDurationSinceLastCrashNs = 120000000000ULL;     // 120 seconds
    lc.backgroundDurationSinceLastCrashNs = 45000000000ULL;  // 45 seconds
    lc.transitionState = (uint8_t)KSCrashAppTransitionStateActive;
    lc.userPerceptible = 1;
    return lc;
}

// Resolves <g_sessionsDir>/<runID>.<ext>, where the tests write the `.sessions` file.
static char g_sessionsDir[1024];
static bool stitchTestSummaryPath(const char *runID, const char *ext, char *buf, size_t len)
{
    return snprintf(buf, len, "%s/%s.%s", g_sessionsDir, runID, ext) < (int)len;
}

/** Point the summary-sidecar provider at `dir` for the current test. */
static void installSummaryProvider(NSString *dir)
{
    snprintf(g_sessionsDir, sizeof(g_sessionsDir), "%s", dir.fileSystemRepresentation);
    KSCrash_ExceptionHandlerCallbacks callbacks = { 0 };
    callbacks.getSummarySidecarPath = stitchTestSummaryPath;
    KSCrashMonitorAPI *api = kscm_lifecycle_getAPI();
    api->init(&callbacks, api->context);
}

#pragma mark - Tests

@interface KSCrashMonitor_LifecycleStitch_Tests : XCTestCase
@property(nonatomic, strong) NSString *tempDir;
@end

@implementation KSCrashMonitor_LifecycleStitch_Tests

- (void)setUp
{
    [super setUp];
    self.tempDir = createTempDir();
}

- (void)tearDown
{
    [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];
    [super tearDown];
}

#pragma mark - NULL / Invalid Input

- (void)testNullReportReturnsNull
{
    XCTAssertTrue(kscm_lifecycle_createEditedReport(NULL, "/tmp/fake", KSCrashSidecarScopeRun, NULL) == NULL);
}

- (void)testNullSidecarPathReturnsNull
{
    XCTAssertTrue(
        kscm_lifecycle_createEditedReport((__bridge CFDictionaryRef) @{}, NULL, KSCrashSidecarScopeRun, NULL) == NULL);
}

#pragma mark - Wrong Scope

- (void)testReportScopeReturnsInputUnchanged
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    // Report scope returns the input unchanged.
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeReport, NULL);
    XCTAssertNotNil(result);
    XCTAssertEqualObjects(result, report);
}

#pragma mark - Invalid Sidecar

// A corrupt sidecar must not cost the report anything but application_stats:
// it is not session_id's data source.
- (void)testBadMagicSkipsAppStatsOnly
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.header.magic = (int32_t)0xDEADBEEF;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
}

- (void)testVersionZeroSkipsAppStatsOnly
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.header.version = 0;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
}

- (void)testFutureVersionSkipsAppStatsOnly
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.header.version = KSCrash_Lifecycle_CurrentVersion + 1;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
}

- (void)testTruncatedSidecarSkipsAppStatsOnly
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"truncated.ksscr"];
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    uint8_t partial[] = { 0x63, 0x6C, 0x73, 0x6B };  // just magic bytes, incomplete
    write(fd, partial, sizeof(partial));
    close(fd);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
}

// A read the environment failed may succeed later, so the stitch asks to be
// retried rather than delivering without application_stats for good.
- (void)testUnreadableSidecarAsksForARetry
{
    if (geteuid() == 0) {
        XCTSkip(@"Root reads a file with no permissions, so there is no failure to observe");
    }
    NSString *path = writeLifecycleSidecar(self.tempDir, makeValidLifecycleData());
    XCTAssertEqual(chmod(path.fileSystemRepresentation, 0), 0);
    NSDictionary *report = @{};

    CFDictionaryRef result = kscm_lifecycle_createEditedReport((__bridge CFDictionaryRef)report, path.UTF8String,
                                                               KSCrashSidecarScopeRun, NULL);
    chmod(path.fileSystemRepresentation, 0644);
    XCTAssertTrue(result == NULL);
    if (result != NULL) {
        CFRelease(result);
    }
}

// A corrupt Lifecycle sidecar must not prevent the final pass from adding the session id.
- (void)testCorruptSidecarStillStitchesSessionID
{
    installSummaryProvider(self.tempDir);
    NSString *runID = [[NSUUID UUID] UUIDString];
    NSString *sessionsPath =
        [self.tempDir stringByAppendingPathComponent:[runID stringByAppendingPathExtension:@"sessions"]];
    KSSessionWriter *writer = kssw_open(sessionsPath.fileSystemRepresentation);
    NSString *expected = @(kssw_update(writer, true, "alice"));
    kssw_close(writer);

    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.header.magic = (int32_t)0xDEADBEEF;
    NSString *lcPath = writeLifecycleSidecar(self.tempDir, lc);
    NSDictionary *report = @{ KSCrashField_Report : @ { KSCrashField_RunID : runID } };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, lcPath.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
    XCTAssertNil(result[KSCrashField_Report][KSCrashField_SessionID]);

    result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport((__bridge CFDictionaryRef)result, NULL,
                                                                                 KSCrashSidecarScopeFinal, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
    XCTAssertEqualObjects(result[KSCrashField_Report][KSCrashField_SessionID], expected);
}

// The walk lists the run's directory before the stitcher opens a file, so a
// sidecar it found can be gone by then.
- (void)testASidecarGoneBeforeItIsOpenedStillStitchesSessionID
{
    installSummaryProvider(self.tempDir);
    NSString *runID = [[NSUUID UUID] UUIDString];
    NSString *sessionsPath =
        [self.tempDir stringByAppendingPathComponent:[runID stringByAppendingPathExtension:@"sessions"]];
    KSSessionWriter *writer = kssw_open(sessionsPath.fileSystemRepresentation);
    NSString *expected = @(kssw_update(writer, true, "alice"));
    kssw_close(writer);

    NSString *missingPath = [self.tempDir stringByAppendingPathComponent:@"missing.ksscr"];
    NSDictionary *report = @{ KSCrashField_Report : @ { KSCrashField_RunID : runID } };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, missingPath.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[@"system"][@"application_stats"]);
    XCTAssertNil(result[KSCrashField_Report][KSCrashField_SessionID]);

    result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport((__bridge CFDictionaryRef)result, NULL,
                                                                                 KSCrashSidecarScopeFinal, NULL);
    XCTAssertNotNil(result);
    XCTAssertEqualObjects(result[KSCrashField_Report][KSCrashField_SessionID], expected);
}

#pragma mark - Valid Stitch - All Stats

- (void)testAllStatsPopulated
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *stats = result[KSCrashField_System][KSCrashField_AppStats];
    XCTAssertNotNil(stats);
    XCTAssertEqualObjects(stats[KSCrashField_AppActive], @YES);
    XCTAssertEqualObjects(stats[KSCrashField_AppInFG], @YES);
    XCTAssertEqualObjects(stats[KSCrashField_LaunchesSinceCrash], @(5));
    XCTAssertEqualObjects(stats[KSCrashField_SessionsSinceCrash], @(10));
    XCTAssertEqualObjects(stats[KSCrashField_SessionsSinceLaunch], @(3));
    XCTAssertEqualObjects(stats[KSCrashField_AppTransitionState], @"active");
    XCTAssertEqualObjects(stats[KSCrashField_UserPerceptible], @YES);
}

#pragma mark - Valid Stitch - Durations

- (void)testDurationsConvertedToSeconds
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.activeDurationSinceLaunchNs = 60000000000ULL;         // 60s
    lc.backgroundDurationSinceLaunchNs = 30000000000ULL;     // 30s
    lc.activeDurationSinceLastCrashNs = 120000000000ULL;     // 120s
    lc.backgroundDurationSinceLastCrashNs = 45000000000ULL;  // 45s
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *stats = result[KSCrashField_System][KSCrashField_AppStats];
    XCTAssertEqualWithAccuracy([stats[KSCrashField_ActiveTimeSinceLaunch] doubleValue], 60.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_BGTimeSinceLaunch] doubleValue], 30.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_ActiveTimeSinceCrash] doubleValue], 120.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_BGTimeSinceCrash] doubleValue], 45.0, 0.001);
}

- (void)testZeroDurationsAreZeroSeconds
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.activeDurationSinceLaunchNs = 0;
    lc.backgroundDurationSinceLaunchNs = 0;
    lc.activeDurationSinceLastCrashNs = 0;
    lc.backgroundDurationSinceLastCrashNs = 0;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *stats = result[KSCrashField_System][KSCrashField_AppStats];
    XCTAssertEqualWithAccuracy([stats[KSCrashField_ActiveTimeSinceLaunch] doubleValue], 0.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_BGTimeSinceLaunch] doubleValue], 0.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_ActiveTimeSinceCrash] doubleValue], 0.0, 0.001);
    XCTAssertEqualWithAccuracy([stats[KSCrashField_BGTimeSinceCrash] doubleValue], 0.0, 0.001);
}

#pragma mark - Stats Placed in Correct Path

- (void)testStatsPlacedUnderSystemAppStats
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    // Must be at report.system.application_stats
    XCTAssertNotNil(result[KSCrashField_System]);
    XCTAssertNotNil(result[KSCrashField_System][KSCrashField_AppStats]);
    XCTAssertTrue([result[KSCrashField_System][KSCrashField_AppStats] isKindOfClass:[NSDictionary class]]);
}

#pragma mark - Existing System Dict Preserved

- (void)testExistingSystemFieldsPreserved
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{
        KSCrashField_System : @ {
            @"custom_field" : @"custom_value",
            KSCrashField_SystemName : @"iOS",
        }
    };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[@"custom_field"], @"custom_value");
    XCTAssertEqualObjects(system[KSCrashField_SystemName], @"iOS");
    // Also verify stats were added
    XCTAssertNotNil(system[KSCrashField_AppStats]);
}

#pragma mark - Task Role Stitch

- (void)testTaskRoleStitched
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.taskRole = TASK_FOREGROUND_APPLICATION;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *stats = result[KSCrashField_System][KSCrashField_AppStats];
    XCTAssertEqualObjects(stats[KSCrashField_TaskRole], @"FOREGROUND_APPLICATION");
}

- (void)testTaskRoleUnspecifiedStitched
{
    KSCrash_LifecycleData lc = makeValidLifecycleData();
    lc.taskRole = TASK_UNSPECIFIED;
    NSString *path = writeLifecycleSidecar(self.tempDir, lc);

    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *stats = result[KSCrashField_System][KSCrashField_AppStats];
    XCTAssertEqualObjects(stats[KSCrashField_TaskRole], @"UNSPECIFIED");
}

#pragma mark - Session ID

- (void)testSessionIDStitchedFromSessionsFile
{
    installSummaryProvider(self.tempDir);

    NSString *runID = [[NSUUID UUID] UUIDString];
    NSString *sessionsPath =
        [self.tempDir stringByAppendingPathComponent:[runID stringByAppendingPathExtension:@"sessions"]];
    KSSessionWriter *writer = kssw_open(sessionsPath.fileSystemRepresentation);
    NSString *expected = @(kssw_update(writer, true, "alice"));  // copy the id before close
    kssw_close(writer);

    NSDictionary *reportSection = @{ KSCrashField_RunID : runID };
    NSDictionary *report = @{ KSCrashField_Report : reportSection };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, NULL, KSCrashSidecarScopeFinal, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[KSCrashField_System][KSCrashField_AppStats]);
    XCTAssertEqualObjects(result[KSCrashField_Report][KSCrashField_SessionID], expected,
                          @"session_id is the last entry of the run's .sessions file");
    XCTAssertEqualObjects(result[KSCrashField_Report][KSCrashField_RunID], runID, @"run_id preserved");
}

- (void)testSessionIDAbsentWhenRunHasNoSessionsFile
{
    installSummaryProvider(self.tempDir);  // provider set, but no .sessions file written

    NSDictionary *reportSection = @{ KSCrashField_RunID : [[NSUUID UUID] UUIDString] };
    NSDictionary *report = @{ KSCrashField_Report : reportSection };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
        (__bridge CFDictionaryRef)report, NULL, KSCrashSidecarScopeFinal, NULL);
    XCTAssertNotNil(result);
    XCTAssertNil(result[KSCrashField_Report][KSCrashField_SessionID],
                 @"session_id is omitted when the run recorded no session");
    XCTAssertEqualObjects(result, report);
    XCTAssertEqual([[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.tempDir error:nil].count, 0u);
}

// The final pass also reaches reports that never had a usable run id.
- (void)testFinalPassWithoutValidRunIDLeavesReportUnchanged
{
    installSummaryProvider(self.tempDir);
    NSArray<NSDictionary *> *reportsArr = @[
        @{},
        @{ KSCrashField_Report : @"invalid" },
        @{ KSCrashField_Report : @ {} },
        @{ KSCrashField_Report : @ { KSCrashField_RunID : @42 } },
    ];
    for (NSDictionary *reportDict in reportsArr) {
        NSDictionary *resultDict = (__bridge_transfer NSDictionary *)kscm_lifecycle_createEditedReport(
            (__bridge CFDictionaryRef)reportDict, NULL, KSCrashSidecarScopeFinal, NULL);
        XCTAssertEqualObjects(resultDict, reportDict);
    }
}

@end
