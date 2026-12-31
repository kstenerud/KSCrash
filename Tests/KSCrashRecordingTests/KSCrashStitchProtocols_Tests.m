//
//  KSCrashStitchProtocols_Tests.m
//
//  Created by Alexander Cohen on 2026-12-12.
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
#import "KSCrashReportStoreC+Private.h"
#import "KSCrashReportStoreC.h"
#import "KSJSONCodecObjC.h"
#import "MonitorTestControl.h"

#include <stdlib.h>
#include <string.h>

static NSString *const kMonitorID = @"StitchProtocolsTestMonitor";

// What the test monitor hands back, per scope. nil hands back nothing.
static NSString *g_runPayload;
static NSString *g_finalPayload;
static bool g_stitchDataResult;
// What the test monitor's edit does to the report section, in the final pass.
static NSDictionary *g_editReportSection;
static bool g_editCopiesOwnData;

static bool testStitchData(__unused CFDictionaryRef report, __unused const char *sidecarPath, KSCrashSidecarScope scope,
                           KSCrashStitchPayload *out, __unused void *context)
{
    NSString *payload = scope == KSCrashSidecarScopeFinal ? g_finalPayload : g_runPayload;
    if (payload != nil) {
        NSData *bytes = [payload dataUsingEncoding:NSUTF8StringEncoding];
        out->json = malloc(bytes.length);
        memcpy(out->json, bytes.bytes, bytes.length);
        out->length = bytes.length;
    }
    return g_stitchDataResult;
}

static CFDictionaryRef testEditReport(CFDictionaryRef reportDict, __unused const char *sidecarPath,
                                      KSCrashSidecarScope scope, __unused void *context)
{
    NSDictionary *report = (__bridge NSDictionary *)reportDict;
    if (scope != KSCrashSidecarScopeFinal) {
        return CFRetain(reportDict);
    }
    NSMutableDictionary *edited = [report mutableCopy];
    edited[@"edited"] = @YES;
    if (g_editCopiesOwnData) {
        edited[@"seen"] = report[@"monitor_data"][kMonitorID] ?: @"nothing";
    }
    if (g_editReportSection != nil) {
        NSMutableDictionary *section = [report[@"report"] mutableCopy];
        [section addEntriesFromDictionary:g_editReportSection];
        edited[@"report"] = section;
    }
    return (__bridge_retained CFDictionaryRef)edited;
}

@interface KSCrashStitchProtocols_Tests : FileBasedTestCase
@end

@implementation KSCrashStitchProtocols_Tests {
    KSCrashReportStoreCConfiguration _storeConfig;
    KSCrashMonitorAPI _api;
}

- (void)setUp
{
    [super setUp];
    g_runPayload = nil;
    g_finalPayload = nil;
    g_stitchDataResult = true;
    g_editReportSection = nil;
    g_editCopiesOwnData = false;
    memset(&_api, 0, sizeof(_api));
    memset(&_storeConfig, 0, sizeof(_storeConfig));
    _storeConfig.reportsPath = [self.tempPath stringByAppendingPathComponent:@"Reports"].UTF8String;
    _storeConfig.reportSidecarsPath = [self.tempPath stringByAppendingPathComponent:@"Sidecars"].UTF8String;
    _storeConfig.runSidecarsPath = [self.tempPath stringByAppendingPathComponent:@"RunSidecars"].UTF8String;
    _storeConfig.maxReportCount = 10;
    _storeConfig.maxStitchAttempts = 3;
    kscrs_initialize(&_storeConfig);
    kscrs_setStitchConfig(&_storeConfig);
}

- (void)tearDown
{
    kscrs_setStitchConfig(kscrash_isInstalled() ? kscrash_getReportStoreConfiguration() : NULL);
    if (_api.monitorId != NULL) {
        monitortest_remove(_api.monitorId);
    }
    [super tearDown];
}

- (void)registerWithStitchData:(BOOL)stitchData edit:(BOOL)edit
{
    _api.monitorId = kMonitorID.UTF8String;
    _api.stitchData = stitchData ? testStitchData : NULL;
    _api.createEditedReport = edit ? testEditReport : NULL;
    monitortest_addPlugin(&_api);
}

- (NSString *)addReport:(NSDictionary *)report
{
    NSData *data = [KSJSONCodec encode:report options:KSJSONEncodeOptionNone error:nil];
    char reportID[KSID_SIZE];
    XCTAssertTrue(kscrs_addUserReport(data.bytes, (int)data.length, &_storeConfig, reportID));
    return @(reportID);
}

- (NSDictionary *)read:(NSString *)reportID status:(KSCrashReportReadStatus *)status
{
    char *raw = kscrs_readReport(reportID.UTF8String, &_storeConfig, status);
    if (raw == NULL) {
        return nil;
    }
    NSData *data = [NSData dataWithBytesNoCopy:raw length:strlen(raw) freeWhenDone:YES];
    return [KSJSONCodec decode:data options:KSJSONDecodeOptionNone error:nil];
}

- (NSDictionary *)read:(NSString *)reportID
{
    KSCrashReportReadStatus status;
    NSDictionary *report = [self read:reportID status:&status];
    XCTAssertEqual(status, KSCrashReportReadStatusOK);
    return report;
}

- (NSString *)pathOfReport:(NSString *)reportID
{
    NSString *dir = @(_storeConfig.reportsPath);
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name containsString:reportID]) {
            return [dir stringByAppendingPathComponent:name];
        }
    }
    return nil;
}

- (void)writeRunSidecarFor:(NSString *)runID
{
    NSString *dir = [@(_storeConfig.runSidecarsPath) stringByAppendingPathComponent:runID];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:[kMonitorID stringByAppendingString:@".ksscr"]];
    [@"x" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

#pragma mark - Placement

- (void)testDataIsPlacedUnderTheMonitorsOwnSection
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"count\":3,\"name\":\"a\"}";
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    NSDictionary *report = [self read:reportID];
    XCTAssertEqualObjects(report[@"monitor_data"][kMonitorID], (@{ @"count" : @3, @"name" : @"a" }));
}

- (void)testDataIsMergedOverWhatIsThereAndNestedValuesAreReplacedWhole
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"nested\":{\"y\":2},\"added\":3}";
    NSString *reportID = [self addReport:@{
        @"report" : @ {},
        @"monitor_data" : @ { kMonitorID : @ { @"kept" : @1, @"nested" : @ { @"x" : @1 } } },
    }];

    NSDictionary *section = [self read:reportID][@"monitor_data"][kMonitorID];
    XCTAssertEqualObjects(section, (@{ @"kept" : @1, @"nested" : @ { @"y" : @2 }, @"added" : @3 }));
}

- (void)testALaterPassIsSetOverAnEarlierOne
{
    [self registerWithStitchData:YES edit:NO];
    NSString *runID = [[NSUUID UUID].UUIDString lowercaseString];
    [self writeRunSidecarFor:runID];
    g_runPayload = @"{\"pass\":\"run\",\"run_only\":1}";
    g_finalPayload = @"{\"pass\":\"final\"}";
    NSString *reportID = [self addReport:@{ @"report" : @ { @"run_id" : runID } }];

    NSDictionary *section = [self read:reportID][@"monitor_data"][kMonitorID];
    XCTAssertEqualObjects(section, (@{ @"pass" : @"final", @"run_only" : @1 }));
}

- (void)testAnEmptyObjectWritesAnEmptySection
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{}";
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    XCTAssertEqualObjects([self read:reportID][@"monitor_data"][kMonitorID], @{});
}

- (void)testNoPayloadAddsNothing
{
    [self registerWithStitchData:YES edit:NO];
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    XCTAssertNil([self read:reportID][@"monitor_data"]);
}

- (void)testAMonitorDataThatIsNotAnObjectIsReplaced
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"a\":1}";
    NSString *reportID = [self addReport:@{ @"report" : @ {}, @"monitor_data" : @5 }];

    XCTAssertEqualObjects([self read:reportID][@"monitor_data"], (@{ kMonitorID : @ { @"a" : @1 } }));
}

- (void)testNullsInThePayloadAreDropped
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"gone\":null,\"list\":[1,null,2],\"kept\":1}";
    NSString *reportID = [self addReport:@{
        @"report" : @ {},
        @"monitor_data" : @ { kMonitorID : @ { @"gone" : @"stays" } },
    }];

    NSDictionary *section = [self read:reportID][@"monitor_data"][kMonitorID];
    XCTAssertEqualObjects(section, (@{ @"gone" : @"stays", @"list" : @[ @1, @2 ], @"kept" : @1 }));
}

- (void)assertPayloadIsRefused:(NSString *)payload
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = payload;
    NSString *reportID = [self addReport:@{ @"report" : @ {}, @"other" : @1 }];

    NSDictionary *report = [self read:reportID];
    XCTAssertNil(report[@"monitor_data"], @"%@", payload);
    XCTAssertEqualObjects(report[@"other"], @1);
}

- (void)testAPayloadThatIsNotAnObjectAddsNothing
{
    [self assertPayloadIsRefused:@"[1,2]"];
}

- (void)testAPayloadThatDoesNotDecodeAddsNothing
{
    [self assertPayloadIsRefused:@"{\"a\":"];
}

- (void)testAPayloadWithAnEscapedNULAddsNothing
{
    [self assertPayloadIsRefused:@"{\"a\":\"x\\u0000y\"}"];
}

- (void)testAPayloadWithANonFiniteNumberAddsNothing
{
    [self assertPayloadIsRefused:@"{\"a\":1e999}"];
}

static NSString *nestedPayload(int levels)
{
    NSMutableString *payload = [NSMutableString string];
    for (int i = 0; i < levels; i++) {
        [payload appendString:@"{\"a\":"];
    }
    [payload appendString:@"1"];
    for (int i = 0; i < levels; i++) {
        [payload appendString:@"}"];
    }
    return payload;
}

// Depth is judged from where the value lands, with the report root and monitor_data above it:
// the deepest payload accepted there is two levels shallower than one decoded on its own.
- (void)testAPayloadAsDeepAsTheReportCanCarryIsPlaced
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = nestedPayload(197);
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    XCTAssertNotNil([self read:reportID][@"monitor_data"][kMonitorID]);
}

- (void)testAPayloadOneLevelTooDeepForWhereItLandsAddsNothing
{
    [self assertPayloadIsRefused:nestedPayload(198)];
}

- (void)testAPayloadWithAnUnrepresentableStringAddsNothing
{
    [self assertPayloadIsRefused:@"{\"a\":\"\\ud800\"}"];
}

- (void)testAMonitorSectionThatIsNotAnObjectIsReplaced
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"a\":1}";
    NSString *reportID = [self addReport:@{ @"report" : @ {}, @"monitor_data" : @ { kMonitorID : @"text" } }];

    XCTAssertEqualObjects([self read:reportID][@"monitor_data"][kMonitorID], @{ @"a" : @1 });
}

- (void)testAFailedStitchDataAbandonsFinalize
{
    [self registerWithStitchData:YES edit:NO];
    NSString *runID = [[NSUUID UUID].UUIDString lowercaseString];
    [self writeRunSidecarFor:runID];
    g_stitchDataResult = false;
    NSString *reportID = [self addReport:@{ @"report" : @ { @"run_id" : runID } }];
    NSString *path = [self pathOfReport:reportID];

    XCTAssertFalse(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));
    NSDictionary *onDisk = [KSJSONCodec decode:[NSData dataWithContentsOfFile:path]
                                       options:KSJSONDecodeOptionNone
                                         error:nil];
    XCTAssertNil(onDisk[@"report"][@"finalized"]);
}

- (void)testAFailureInASidecarPassKeepsTheReport
{
    [self registerWithStitchData:YES edit:NO];
    NSString *runID = [[NSUUID UUID].UUIDString lowercaseString];
    [self writeRunSidecarFor:runID];
    g_stitchDataResult = false;
    NSString *reportID = [self addReport:@{ @"report" : @ { @"run_id" : runID } }];

    KSCrashReportReadStatus status;
    XCTAssertNil([self read:reportID status:&status]);
    XCTAssertEqual(status, KSCrashReportReadStatusStitchFailed);
}

- (void)testAFailureInTheFinalPassIsNothingToAdd
{
    [self registerWithStitchData:YES edit:NO];
    g_stitchDataResult = false;
    g_finalPayload = @"{\"a\":1}";
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    XCTAssertNil([self read:reportID][@"monitor_data"]);
}

- (void)testFinalizeWritesThePlacedData
{
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"a\":1}";
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];
    NSString *path = [self pathOfReport:reportID];
    XCTAssertTrue(kscrs_finalizeReport(path.UTF8String, reportID.UTF8String));

    NSDictionary *onDisk = [KSJSONCodec decode:[NSData dataWithContentsOfFile:path]
                                       options:KSJSONDecodeOptionNone
                                         error:nil];
    XCTAssertEqualObjects(onDisk[@"monitor_data"][kMonitorID], @{ @"a" : @1 });
    XCTAssertEqualObjects(onDisk[@"report"][@"finalized"], @YES);
}

#pragma mark - Identity

- (void)assertEditIsRefused:(NSDictionary *)change
{
    [self registerWithStitchData:NO edit:YES];
    g_editReportSection = change;
    NSString *reportID = [self addReport:@{ @"report" : @ { @"run_id" : @"r1", @"monitor_id" : @"m1" } }];

    NSDictionary *report = [self read:reportID];
    XCTAssertNil(report[@"edited"], @"%@", change);
    XCTAssertEqualObjects(report[@"report"][@"id"], reportID);
    XCTAssertEqualObjects(report[@"report"][@"run_id"], @"r1");
    XCTAssertEqualObjects(report[@"report"][@"monitor_id"], @"m1");
}

- (void)testAnEditThatChangesTheIDIsRefused
{
    [self assertEditIsRefused:@{ @"id" : @"00000000-0000-4000-8000-000000000000" }];
}

- (void)testAnEditThatChangesTheRunIDIsRefused
{
    [self assertEditIsRefused:@{ @"run_id" : @"r2" }];
}

- (void)testAnEditThatChangesTheMonitorIDIsRefused
{
    [self assertEditIsRefused:@{ @"monitor_id" : @"m2" }];
}

- (void)testAnEditThatKeepsTheIdentityIsKept
{
    [self registerWithStitchData:NO edit:YES];
    g_editReportSection = @{ @"process_name" : @"edited" };
    NSString *reportID = [self addReport:@{ @"report" : @ { @"run_id" : @"r1" } }];

    NSDictionary *report = [self read:reportID];
    XCTAssertEqualObjects(report[@"edited"], @YES);
    XCTAssertEqualObjects(report[@"report"][@"process_name"], @"edited");
}

- (void)testAnEditThatAddsARunIDIsRefused
{
    [self registerWithStitchData:NO edit:YES];
    g_editReportSection = @{ @"run_id" : @"r1" };
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    NSDictionary *report = [self read:reportID];
    XCTAssertNil(report[@"edited"]);
    XCTAssertNil(report[@"report"][@"run_id"]);
}

#pragma mark - Order

static KSCrashStitchableMonitor stitchable(const char *monitorId, bool isBuiltIn)
{
    KSCrashStitchableMonitor monitor = {};
    strlcpy(monitor.monitorId, monitorId, sizeof(monitor.monitorId));
    monitor.isBuiltIn = isBuiltIn;
    return monitor;
}

- (void)testBuiltInsStitchFirstInTheirFixedOrderThenPluginsInIDOrder
{
    KSCrashStitchableMonitor monitors[] = {
        stitchable("Zebra", false),    stitchable("Watchdog", true),  stitchable("UserInfo", true),
        stitchable("Watchdog", false), stitchable("Alpha", false),    stitchable("System", true),
        stitchable("Resource", true),  stitchable("Lifecycle", true), stitchable("Termination", true),
    };
    const size_t count = sizeof(monitors) / sizeof(monitors[0]);
    kscrs_sortForStitching(monitors, count);

    // Watchdog is the last built-in: its stitch can rewrite the report's type and must see every
    // other built-in's data, including one missing from the list. A plugin under a built-in's id
    // is still a plugin.
    NSArray *expected = @[
        @"Lifecycle/built-in", @"Resource/built-in", @"System/built-in", @"UserInfo/built-in", @"Termination/built-in",
        @"Watchdog/built-in", @"Alpha/plugin", @"Watchdog/plugin", @"Zebra/plugin"
    ];
    NSMutableArray *sorted = [NSMutableArray array];
    for (size_t i = 0; i < count; i++) {
        [sorted addObject:[NSString stringWithFormat:@"%s/%@", monitors[i].monitorId,
                                                     monitors[i].isBuiltIn ? @"built-in" : @"plugin"]];
    }
    XCTAssertEqualObjects(sorted, expected);
}

- (void)testEveryPluginsDataIsInBeforeAnyPluginEdits
{
    // The editor's id sorts before the data monitor's, and it still sees the data.
    [self registerWithStitchData:YES edit:NO];
    g_finalPayload = @"{\"a\":1}";
    g_editCopiesOwnData = true;
    KSCrashMonitorAPI editor = {};
    editor.monitorId = "AAAStitchProtocolsEditor";
    editor.createEditedReport = testEditReport;
    monitortest_addPlugin(&editor);
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    NSDictionary *report = [self read:reportID];
    monitortest_remove(editor.monitorId);
    XCTAssertEqualObjects(report[@"seen"], @{ @"a" : @1 });
}

#pragma mark - Both hooks

- (void)testTheEditSeesTheMonitorsPlacedData
{
    [self registerWithStitchData:YES edit:YES];
    g_finalPayload = @"{\"a\":1}";
    g_editCopiesOwnData = true;
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    NSDictionary *report = [self read:reportID];
    XCTAssertEqualObjects(report[@"seen"], @{ @"a" : @1 });
    XCTAssertEqualObjects(report[@"monitor_data"][kMonitorID], @{ @"a" : @1 });
}

- (void)testAFailedStitchDataStillRunsTheEdit
{
    [self registerWithStitchData:YES edit:YES];
    g_stitchDataResult = false;
    NSString *reportID = [self addReport:@{ @"report" : @ {} }];

    XCTAssertEqualObjects([self read:reportID][@"edited"], @YES);
}

@end
