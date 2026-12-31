//
//  KSCrashReportFinalizer_Tests.m
//
//  Created by Alexander Cohen on 2026-03-21.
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

#import "FileBasedTestCase.h"

#import "KSCrashC.h"
#import "KSCrashMonitor.h"
#import "KSCrashReportFields.h"
#import "KSCrashReportStoreC+Private.h"
#import "KSCrashReportStoreC.h"
#import "KSJSONCodecObjC.h"
#import "MonitorTestControl.h"

#include <inttypes.h>

#pragma mark - Test monitor stitch callback

static CFDictionaryRef finalizerTestStitchReport(CFDictionaryRef reportDict, const char *sidecarPath,
                                                 KSCrashSidecarScope scope, __unused void *context)
{
    @autoreleasepool {
        if (scope == KSCrashSidecarScopeFinal) {
            // The final pass has no sidecar file; nothing to add.
            CFRetain(reportDict);
            return reportDict;
        }
        NSDictionary *decoded = (__bridge NSDictionary *)reportDict;
        if (![decoded isKindOfClass:[NSDictionary class]]) {
            return NULL;
        }
        NSString *sidecarContent = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:sidecarPath]
                                                             encoding:NSUTF8StringEncoding
                                                                error:nil];
        if (sidecarContent == nil) {
            return NULL;
        }
        NSMutableDictionary *dict = [decoded mutableCopy];
        dict[@"finalizer_test_stitch"] = sidecarContent;
        return (__bridge_retained CFDictionaryRef)dict;
    }
}

// A stitch callback that always fails (returns NULL), simulating
// a monitor that can't parse the report during finalization.

static CFDictionaryRef failingStitchReport(__unused CFDictionaryRef reportDict, __unused const char *sidecarPath,
                                           __unused KSCrashSidecarScope scope, __unused void *context)
{
    return NULL;
}

// A stitch callback that has nothing to change (returns the input).

static CFDictionaryRef noopStitchReport(CFDictionaryRef reportDict, __unused const char *sidecarPath,
                                        __unused KSCrashSidecarScope scope, __unused void *context)
{
    CFRetain(reportDict);
    return reportDict;
}

#pragma mark - Tests

/** Removes a monitor a test registered. A test that never set it up leaves the table zeroed. */
static void removeMonitorIfSet(const KSCrashMonitorAPI *api)
{
    if (api->monitorId != NULL) {
        monitortest_remove(api->monitorId);
    }
}

@interface KSCrashReportFinalizer_Tests : FileBasedTestCase
@end

@implementation KSCrashReportFinalizer_Tests {
    KSCrashReportStoreCConfiguration _storeConfig;
    KSCrashMonitorAPI _testMonitorAPI;
    KSCrashMonitorAPI _failingMonitorAPI;
    KSCrashMonitorAPI _noopMonitorAPI;
}

- (void)setUp
{
    [super setUp];
    memset(&_storeConfig, 0, sizeof(_storeConfig));
    memset(&_testMonitorAPI, 0, sizeof(_testMonitorAPI));
    memset(&_failingMonitorAPI, 0, sizeof(_failingMonitorAPI));
    memset(&_noopMonitorAPI, 0, sizeof(_noopMonitorAPI));
}

- (void)tearDown
{
    // Put back what the fixture clobbered: a live install keeps its stitch config, a bare
    // process goes back to none. Clearing it for an install that came before this suite
    // leaves every report that install writes afterwards unfinalized.
    kscrs_setStitchConfig(kscrash_isInstalled() ? kscrash_getReportStoreConfiguration() : NULL);
    removeMonitorIfSet(&_testMonitorAPI);
    removeMonitorIfSet(&_failingMonitorAPI);
    removeMonitorIfSet(&_noopMonitorAPI);
    [super tearDown];
}

- (void)prepareStore:(NSString *)name
{
    NSString *reportsPath = [self.tempPath stringByAppendingPathComponent:name];
    NSString *sidecarsPath = [self.tempPath stringByAppendingPathComponent:@"Sidecars"];
    NSString *runSidecarsPath = [self.tempPath stringByAppendingPathComponent:@"RunSidecars"];
    _storeConfig.reportsPath = reportsPath.UTF8String;
    _storeConfig.reportSidecarsPath = sidecarsPath.UTF8String;
    _storeConfig.runSidecarsPath = runSidecarsPath.UTF8String;
    _storeConfig.maxReportCount = 10;
    _storeConfig.maxStitchAttempts = 3;
    kscrs_initialize(&_storeConfig);
    kscrs_setStitchConfig(&_storeConfig);
}

- (NSString *)writeReportWithRunId:(NSString *)runId
{
    NSString *json = [NSString stringWithFormat:@"{\"report\":{\"run_id\":\"%@\",\"id\":\"evt1\"}}", runId];
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    char reportID[KSID_SIZE];
    XCTAssertTrue(kscrs_addUserReport(data.bytes, (int)data.length, &_storeConfig, reportID));
    return @(reportID);
}

- (void)writeRunSidecar:(NSString *)monitorId runId:(NSString *)runId contents:(NSString *)contents
{
    NSString *runDir =
        [[NSString stringWithUTF8String:_storeConfig.runSidecarsPath] stringByAppendingPathComponent:runId];
    [[NSFileManager defaultManager] createDirectoryAtPath:runDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *path = [runDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.ksscr", monitorId]];
    [contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)writeReportSidecar:(NSString *)monitorId reportID:(NSString *)reportID contents:(NSString *)contents
{
    NSString *monDir =
        [[NSString stringWithUTF8String:_storeConfig.reportSidecarsPath] stringByAppendingPathComponent:monitorId];
    [[NSFileManager defaultManager] createDirectoryAtPath:monDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *path = [monDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.ksscr", reportID]];
    [contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (NSString *)reportPathForID:(NSString *)reportID
{
    NSString *dir = [NSString stringWithUTF8String:_storeConfig.reportsPath];
    NSString *suffix = [NSString stringWithFormat:@"-%@.json", reportID];
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name hasSuffix:suffix]) {
            return [dir stringByAppendingPathComponent:name];
        }
    }
    return nil;
}

- (NSDictionary *)readReportJSON:(NSString *)path
{
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    return [KSJSONCodec decode:data options:KSJSONDecodeOptionNone error:nil];
}

- (void)registerTestMonitor
{
    _testMonitorAPI.monitorId = "FinalizerTestMonitor";
    _testMonitorAPI.createEditedReport = finalizerTestStitchReport;
    monitortest_addPlugin(&_testMonitorAPI);
}

#pragma mark - Null / Invalid Input

- (void)testFinalizeNullPathReturnsFalse
{
    XCTAssertFalse(kscrs_finalizeReport(NULL, "4C1B2F3E-0000-4000-8000-000000000001"));
}

- (void)testFinalizeEmptyPathReturnsFalse
{
    XCTAssertFalse(kscrs_finalizeReport("", "4C1B2F3E-0000-4000-8000-000000000001"));
}

- (void)testFinalizeInvalidReportIDReturnsFalse
{
    XCTAssertFalse(kscrs_finalizeReport("/tmp/fake.json", "evt1"));
}

- (void)testFinalizeNonexistentReportReturnsFalse
{
    [self prepareStore:@"testNonexistent"];
    XCTAssertFalse(kscrs_finalizeReport("/tmp/nonexistent.json", "4C1B2F3E-0000-4000-8000-000000000001"));
}

#pragma mark - Basic Finalization

- (void)testFinalizeAddsFinalizedFlag
{
    [self prepareStore:@"testFinalizeFlag"];
    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    NSString *path = [self reportPathForID:reportID];

    bool result = kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);
    XCTAssertTrue(result);

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertNotNil(report);
    XCTAssertEqualObjects(report[@"report"][@"finalized"], @YES);
}

- (void)testFinalizePreservesReportContent
{
    [self prepareStore:@"testPreserveContent"];
    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    NSString *path = [self reportPathForID:reportID];

    kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"report"][@"run_id"], runId);
    XCTAssertEqualObjects(report[@"report"][@"id"], reportID, @"the store minted an id for the non-UUID one");
}

- (void)testFinalizeDropsNullsFromAnOlderReport
{
    [self prepareStore:@"testFinalizeDropsNulls"];
    NSString *runId = [[NSUUID UUID] UUIDString];
    // A report written before the no-nulls contract, or by a foreign writer.
    NSString *json =
        [NSString stringWithFormat:@"{\"report\":{\"run_id\":\"%@\",\"id\":\"evt1\"},"
                                   @"\"crash\":{\"missing\":null,\"present\":\"kept\",\"list\":[\"a\",null,\"b\"]}}",
                                   runId];
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    char reportIDBuffer[KSID_SIZE];
    XCTAssertTrue(kscrs_addUserReport(data.bytes, (int)data.length, &_storeConfig, reportIDBuffer));
    NSString *reportID = @(reportIDBuffer);
    NSString *path = [self reportPathForID:reportID];

    XCTAssertTrue(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));

    // The rewritten file itself: finalization decodes, stitches and writes back,
    // so a null surviving here lands on disk for every later reader.
    NSDictionary *report = [self readReportJSON:path];
    NSDictionary *crash = report[@"crash"];
    XCTAssertEqualObjects(crash[@"present"], @"kept");
    XCTAssertFalse([crash.allKeys containsObject:@"missing"], @"a null member reads as absence");
    XCTAssertEqualObjects(crash[@"list"], (@[ @"a", @"b" ]), @"a null element reads as absence");
}

#pragma mark - Stitching Integration

- (void)testFinalizeStitchesRunSidecars
{
    [self prepareStore:@"testStitchRunSidecars"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"stitched_run_data"];
    NSString *path = [self reportPathForID:reportID];

    bool result = kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);
    XCTAssertTrue(result);

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"finalizer_test_stitch"], @"stitched_run_data");
    XCTAssertEqualObjects(report[@"report"][@"finalized"], @YES);
}

- (void)testFinalizeStitchesReportSidecars
{
    [self prepareStore:@"testStitchReportSidecars"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeReportSidecar:@"FinalizerTestMonitor" reportID:reportID contents:@"stitched_report_data"];
    NSString *path = [self reportPathForID:reportID];

    bool result = kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);
    XCTAssertTrue(result);

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"finalizer_test_stitch"], @"stitched_report_data");
}

#pragma mark - Sidecar Cleanup

- (void)testFinalizeDeletesPerReportSidecars
{
    // Sidecars are intentionally preserved after finalization to avoid
    // I/O during recovery and to allow re-stitching if needed. They are
    // cleaned up later when the report itself is deleted after consumption.
    [self prepareStore:@"testDeleteSidecars"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeReportSidecar:@"FinalizerTestMonitor" reportID:reportID contents:@"data"];
    NSString *path = [self reportPathForID:reportID];

    NSString *sidecarPath =
        [NSString stringWithFormat:@"%s/FinalizerTestMonitor/%@.ksscr", _storeConfig.reportSidecarsPath, reportID];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:sidecarPath]);

    kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);

    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:sidecarPath]);
}

- (void)testFinalizeKeepsRunSidecars
{
    [self prepareStore:@"testKeepsRunSidecars"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"run data"];
    NSString *path = [self reportPathForID:reportID];

    kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);

    NSString *runDir =
        [[NSString stringWithUTF8String:_storeConfig.runSidecarsPath] stringByAppendingPathComponent:runId];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:runDir]);
}

#pragma mark - Skip Stitching on Read

- (void)testFinalizedReportSkipsStitchingOnRead
{
    [self prepareStore:@"testSkipStitching"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"original_data"];
    NSString *path = [self reportPathForID:reportID];

    // Finalize — stitches "original_data"
    kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);

    // Write a new sidecar with different data
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"new_data"];

    // Read via the normal path — should see "original_data" (skip re-stitching)
    char *rawReport = kscrs_readReport(reportID.UTF8String, &_storeConfig, NULL);
    XCTAssertTrue(rawReport != NULL);

    NSData *data = [NSData dataWithBytesNoCopy:rawReport length:strlen(rawReport) freeWhenDone:YES];
    NSDictionary *decoded = [KSJSONCodec decode:data options:KSJSONDecodeOptionNone error:nil];
    XCTAssertEqualObjects(decoded[@"finalizer_test_stitch"], @"original_data");
}

#pragma mark - Pre-Finalized Reports

- (void)testPreFinalizedUserReportSkipsStitchingOnRead
{
    [self prepareStore:@"testPreFinalized"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];

    // Write a report that is already finalized in the JSON body,
    // as MetricKit does to prevent stitch contamination.
    NSString *json = [NSString stringWithFormat:@"{\"report\":{\"run_id\":\"%@\",\"id\":\"mk1\",\"finalized\":true},"
                                                @"\"system\":{\"os_version\":\"original\"}}",
                                                runId];
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    char reportIDBuffer[KSID_SIZE];
    XCTAssertTrue(kscrs_addUserReport(data.bytes, (int)data.length, &_storeConfig, reportIDBuffer));
    NSString *reportID = @(reportIDBuffer);

    // Plant a run sidecar that would overwrite system.os_version if stitching ran
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"contaminated"];

    // Read via normal path — must return the report as-is
    char *rawReport = kscrs_readReport(reportID.UTF8String, &_storeConfig, NULL);
    XCTAssertTrue(rawReport != NULL);

    NSData *readData = [NSData dataWithBytesNoCopy:rawReport length:strlen(rawReport) freeWhenDone:YES];
    NSDictionary *decoded = [KSJSONCodec decode:readData options:KSJSONDecodeOptionNone error:nil];

    // Stitch data must NOT be present
    XCTAssertNil(decoded[@"finalizer_test_stitch"]);
    // Original data must be preserved
    XCTAssertEqualObjects(decoded[@"system"][@"os_version"], @"original");
}

- (void)testNonFinalizedUserReportIsStitchedOnRead
{
    [self prepareStore:@"testNonFinalized"];
    [self registerTestMonitor];

    NSString *runId = [[NSUUID UUID] UUIDString];

    // Write a report WITHOUT the finalized flag
    NSString *json = [NSString
        stringWithFormat:@"{\"report\":{\"run_id\":\"%@\",\"id\":\"mk2\"},\"system\":{\"os_version\":\"original\"}}",
                         runId];
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    char reportIDBuffer[KSID_SIZE];
    XCTAssertTrue(kscrs_addUserReport(data.bytes, (int)data.length, &_storeConfig, reportIDBuffer));
    NSString *reportID = @(reportIDBuffer);

    // Plant a run sidecar
    [self writeRunSidecar:@"FinalizerTestMonitor" runId:runId contents:@"hydrated"];

    // Read via normal path — stitch must run
    char *rawReport = kscrs_readReport(reportID.UTF8String, &_storeConfig, NULL);
    XCTAssertTrue(rawReport != NULL);

    NSData *readData = [NSData dataWithBytesNoCopy:rawReport length:strlen(rawReport) freeWhenDone:YES];
    NSDictionary *decoded = [KSJSONCodec decode:readData options:KSJSONDecodeOptionNone error:nil];

    // Stitch data must be present
    XCTAssertEqualObjects(decoded[@"finalizer_test_stitch"], @"hydrated");
}

#pragma mark - Idempotency

- (void)testFinalizeAlreadyFinalizedReport
{
    [self prepareStore:@"testDoubleFinalize"];
    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    NSString *path = [self reportPathForID:reportID];

    XCTAssertTrue(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));
    // Second finalization should still succeed
    XCTAssertTrue(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"report"][@"finalized"], @YES);
}

#pragma mark - Stitch Failure

- (void)testFinalizeSkippedWhenStitchFails
{
    [self prepareStore:@"testStitchFailure"];

    // Register a monitor whose stitch callback always returns NULL
    _failingMonitorAPI.monitorId = "FailingTestMonitor";
    _failingMonitorAPI.createEditedReport = failingStitchReport;
    monitortest_addPlugin(&_failingMonitorAPI);

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeReportSidecar:@"FailingTestMonitor" reportID:reportID contents:@"data"];
    NSString *path = [self reportPathForID:reportID];

    // Finalization should fail because the stitch callback returned NULL
    bool result = kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);
    XCTAssertFalse(result);

    // The report on disk should NOT have a finalized flag
    NSDictionary *report2 = [self readReportJSON:path];
    XCTAssertNil(report2[@"report"][@"finalized"]);
}

- (void)testFinalizeSucceedsWhenAMonitorReturnsNullInTheFinalPass
{
    [self prepareStore:@"testFinalPassNull"];

    // The failing monitor returns NULL in every scope. With no sidecar of its
    // own, the only pass that reaches it is the final one, which has no
    // sidecar to reread on a retry: a NULL there is "nothing to add", and
    // finalization must not be held back by it (a plugin written to the old
    // always-a-path contract returns NULL exactly there).
    _failingMonitorAPI.monitorId = "FailingTestMonitor";
    _failingMonitorAPI.createEditedReport = failingStitchReport;
    monitortest_addPlugin(&_failingMonitorAPI);

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    NSString *path = [self reportPathForID:reportID];

    XCTAssertTrue(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));
    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"report"][@"finalized"], @YES);
}

- (void)testFinalizeSucceedsWithNoopSidecar
{
    [self prepareStore:@"testNoopSidecar"];

    // Register a monitor whose stitch callback returns the report unchanged
    _noopMonitorAPI.monitorId = "NoopTestMonitor";
    _noopMonitorAPI.createEditedReport = noopStitchReport;
    monitortest_addPlugin(&_noopMonitorAPI);

    NSString *runId = [[NSUUID UUID] UUIDString];
    NSString *reportID = [self writeReportWithRunId:runId];
    [self writeReportSidecar:@"NoopTestMonitor" reportID:reportID contents:@"data"];
    NSString *path = [self reportPathForID:reportID];

    // Finalization should succeed — the no-op callback returned a copy, not NULL
    bool result = kscrs_finalizeReport(path.UTF8String, reportID.UTF8String);
    XCTAssertTrue(result);

    NSDictionary *report = [self readReportJSON:path];
    XCTAssertEqualObjects(report[@"report"][@"finalized"], @YES);
}

#pragma mark - Read Stitch Failure

- (void)testReadKeepsAReportWhoseStitchFailsUntilTheStitchSucceeds
{
    [self prepareStore:@"testReadStitchFailure"];
    _failingMonitorAPI.monitorId = "FailingTestMonitor";
    _failingMonitorAPI.createEditedReport = failingStitchReport;
    monitortest_addPlugin(&_failingMonitorAPI);

    NSString *reportID = [self writeReportWithRunId:[[NSUUID UUID] UUIDString]];
    [self writeReportSidecar:@"FailingTestMonitor" reportID:reportID contents:@"data"];
    NSString *path = [self reportPathForID:reportID];
    NSData *before = [NSData dataWithContentsOfFile:path];

    // The stitch fails for a reason a later read can get past: the report is not
    // handed out, and the file is left exactly as it was.
    KSCrashReportReadStatus status = KSCrashReportReadStatusOK;
    char *raw = kscrs_readReport(reportID.UTF8String, &_storeConfig, &status);
    XCTAssertTrue(raw == NULL);
    free(raw);
    XCTAssertEqual(status, KSCrashReportReadStatusStitchFailed);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], before);

    // Once the stitch succeeds, the same report reads.
    monitortest_remove("FailingTestMonitor");
    _noopMonitorAPI.monitorId = "FailingTestMonitor";
    _noopMonitorAPI.createEditedReport = noopStitchReport;
    monitortest_addPlugin(&_noopMonitorAPI);
    status = KSCrashReportReadStatusStitchFailed;
    raw = kscrs_readReport(reportID.UTF8String, &_storeConfig, &status);
    XCTAssertTrue(raw != NULL);
    free(raw);
    XCTAssertEqual(status, KSCrashReportReadStatusOK);
}

- (NSString *)storeIndexPath
{
    return [@(_storeConfig.reportsPath) stringByAppendingPathComponent:@"store-index.json"];
}

- (NSDictionary *)storeIndex
{
    NSData *data = [NSData dataWithContentsOfFile:[self storeIndexPath]];
    return data == nil ? nil : [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

- (NSString *)addFailingMonitorAndAReportForIt
{
    _failingMonitorAPI.monitorId = "FailingTestMonitor";
    _failingMonitorAPI.createEditedReport = failingStitchReport;
    monitortest_addPlugin(&_failingMonitorAPI);
    NSString *reportID = [self writeReportWithRunId:[[NSUUID UUID] UUIDString]];
    [self writeReportSidecar:@"FailingTestMonitor" reportID:reportID contents:@"data"];
    return reportID;
}

- (KSCrashReportReadStatus)readStatusOfReport:(NSString *)reportID
{
    KSCrashReportReadStatus status = KSCrashReportReadStatusUnreadable;
    char *raw = kscrs_readReport(reportID.UTF8String, &_storeConfig, &status);
    XCTAssertEqual(raw != NULL, status == KSCrashReportReadStatusOK);
    free(raw);
    return status;
}

- (void)testAReportWhoseStitchKeepsFailingIsSentOnItsLastTry
{
    [self prepareStore:@"testStitchAttemptsRunOut"];
    NSString *reportID = [self addFailingMonitorAndAReportForIt];

    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @1);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @2);

    // The third read is the last try: the report is handed out without the failing
    // monitor's data.
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @3);

    // A send that keeps the report anyway (offline, say) does not give it its tries back:
    // every later read hands it out at once.
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @3);
}

- (void)testOneAllowedAttemptSendsTheReportOnTheFirstFailure
{
    [self prepareStore:@"testOneStitchAttempt"];
    _storeConfig.maxStitchAttempts = 1;
    NSString *reportID = [self addFailingMonitorAndAReportForIt];
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
}

- (void)testACountOutOfRangeInTheIndexIsClamped
{
    [self prepareStore:@"testStitchAttemptsClamped"];
    NSString *reportID = [self addFailingMonitorAndAReportForIt];

    // A count only another writer could store: counting one more must not wrap to a negative
    // number and hand the report its tries again.
    NSString *index = [NSString stringWithFormat:@"{\"stitch_attempts\":{\"%@\":2147483647}}", reportID];
    XCTAssertTrue([index writeToFile:[self storeIndexPath] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @3);

    index = [NSString stringWithFormat:@"{\"stitch_attempts\":{\"%@\":-5}}", reportID];
    XCTAssertTrue([index writeToFile:[self storeIndexPath] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @1);
}

- (void)testAReportThatStitchesIsForgottenByTheIndex
{
    [self prepareStore:@"testStitchAttemptsForgotten"];
    NSString *reportID = [self addFailingMonitorAndAReportForIt];
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertNotNil([self storeIndex][@"stitch_attempts"][reportID]);

    monitortest_remove("FailingTestMonitor");
    _noopMonitorAPI.monitorId = "FailingTestMonitor";
    _noopMonitorAPI.createEditedReport = noopStitchReport;
    monitortest_addPlugin(&_noopMonitorAPI);
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusOK);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[self storeIndexPath]]);
}

- (void)testTheSweepDropsTheIndexEntryOfAReportThatIsGone
{
    [self prepareStore:@"testStitchAttemptsSwept"];
    NSString *reportID = [self addFailingMonitorAndAReportForIt];
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertTrue(kscrs_deleteReportWithID(reportID.UTF8String, &_storeConfig));
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self storeIndexPath]]);

    kscrs_reclaimAbandonedFiles(&_storeConfig);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[self storeIndexPath]]);
}

- (void)testTheIndexIsNotAReport
{
    [self prepareStore:@"testStoreIndexIsNotAReport"];
    NSString *reportID = [self addFailingMonitorAndAReportForIt];
    XCTAssertEqual([self readStatusOfReport:reportID], KSCrashReportReadStatusStitchFailed);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[self storeIndexPath]]);
    XCTAssertEqual(kscrs_getReportCount(&_storeConfig), 1);

    // The sweeps leave it alone while the report it counts is still there.
    kscrs_reclaimAbandonedFiles(&_storeConfig);
    XCTAssertEqualObjects([self storeIndex][@"stitch_attempts"][reportID], @1);
}

- (void)testReadDeliversWhenAMonitorReturnsNullInTheFinalPass
{
    // With no sidecar of its own, the failing monitor is reached only by the
    // final pass, where NULL is nothing to add: the report reads.
    [self prepareStore:@"testReadFinalPassNull"];
    _failingMonitorAPI.monitorId = "FailingTestMonitor";
    _failingMonitorAPI.createEditedReport = failingStitchReport;
    monitortest_addPlugin(&_failingMonitorAPI);

    NSString *reportID = [self writeReportWithRunId:[[NSUUID UUID] UUIDString]];
    KSCrashReportReadStatus status = KSCrashReportReadStatusStitchFailed;
    char *raw = kscrs_readReport(reportID.UTF8String, &_storeConfig, &status);
    XCTAssertTrue(raw != NULL);
    free(raw);
    XCTAssertEqual(status, KSCrashReportReadStatusOK);
}

@end
