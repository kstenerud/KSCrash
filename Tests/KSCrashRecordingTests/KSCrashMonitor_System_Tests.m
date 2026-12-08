//
//  KSCrashMonitor_System_Tests.m
//
//  Created by Alexander Cohen on 2026-02-16.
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

#import "KSBinaryImageCache.h"
#import "KSCrashC.h"
#import "KSCrashMonitorContext.h"
#import "KSCrashMonitor_System.h"
#import "KSCrashReportFields.h"
#import "KSCrashSystem.h"
#import "KSDynamicLinker.h"
#import "KSFileUtils.h"
#import "KSID.h"
#import "KSJSONCodecObjC.h"
#import "KSSysCtl.h"
#import "KSSystemCapabilities.h"

#include <errno.h>
#include <fcntl.h>

// Only to compare the recorded system name and version with UIKit's own.
#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
#define KSCRASH_TEST_HAS_UIDEVICE 1
#import <UIKit/UIKit.h>
#endif

extern bool kscrash_testcode_readOrCreateDeviceID(const char *path, char outDeviceID[KSID_SIZE]);
extern bool kscrash_testcode_readOrCreateDeviceIDInFile(int fd, const char *path, char outDeviceID[KSID_SIZE]);
extern const char *kscrash_testcode_exchangeDeviceID(const char *deviceID);

static char g_sidecarPath[512];

static bool stubRunSidecarPath(const char *monitorId, char *pathBuffer, size_t pathBufferLength)
{
    if (g_sidecarPath[0] == '\0') {
        return false;
    }
    snprintf(pathBuffer, pathBufferLength, "%s/%s.ksscr", g_sidecarPath, monitorId);
    return true;
}

@interface KSCrashMonitor_System_Tests : XCTestCase
@property(nonatomic, strong) NSString *tempDir;
@end

struct KSCrashMonitorSavedState;
extern struct KSCrashMonitorSavedState *kscm_testcode_saveState(void);
extern void kscm_testcode_restoreState(struct KSCrashMonitorSavedState *saved);
static struct KSCrashMonitorSavedState *g_savedMonitorState;

@implementation KSCrashMonitor_System_Tests

- (void)setUp
{
    [super setUp];
    g_savedMonitorState = kscm_testcode_saveState();
    self.tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.tempDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    strlcpy(g_sidecarPath, self.tempDir.fileSystemRepresentation, sizeof(g_sidecarPath));
    ksdl_init();
}

- (void)tearDown
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    api->setEnabled(false, NULL);

    [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];
    g_sidecarPath[0] = '\0';
    ksdl_init();
    kscm_testcode_restoreState(g_savedMonitorState);
    [super tearDown];
}

- (void)testInstallAndRemove
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);
    XCTAssertTrue(api->isEnabled(NULL));
    api->setEnabled(false, NULL);
    XCTAssertFalse(api->isEnabled(NULL));
}

- (void)testMmapStructPopulatedAtInit
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // Read the sidecar file back
    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:sidecarFile]);

    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1, @"Failed to open sidecar: %s", strerror(errno));
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    XCTAssertEqual(sc.header.magic, KSSYS_MAGIC);
    XCTAssertEqual(sc.header.version, KSCrash_System_CurrentVersion);
    XCTAssertTrue(sc.processName[0] != '\0', @"processName should be populated");
    XCTAssertGreaterThan(sc.memorySize, 0ULL, @"memorySize should be non-zero");
    XCTAssertTrue(sc.cpuArchitecture[0] != '\0', @"cpuArchitecture should be populated");
    XCTAssertGreaterThan(sc.processID, 0, @"processID should be non-zero");

    api->setEnabled(false, NULL);
}

- (void)testSidecarCarriesThePublishedDeviceID
{
    static const char *const deviceID = "0e5b6f3a-8c1d-4f2e-9a7b-3c4d5e6f7a8b";
    const char *previous = kscrash_testcode_exchangeDeviceID(deviceID);

    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1, @"Failed to open sidecar: %s", strerror(errno));
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    // The run's sidecar, and so the run summary's device_id, holds what the getter hands out.
    XCTAssertEqualObjects(@(sc.deviceAppHash), @(deviceID));
    XCTAssertEqual(kscrash_getDeviceID(), deviceID);

    api->setEnabled(false, NULL);
    kscrash_testcode_exchangeDeviceID(previous);
}

- (void)testDeviceIDIsEmptyUntilPublished
{
    const char *previous = kscrash_testcode_exchangeDeviceID(NULL);
    XCTAssertEqualObjects(@(kscrash_getDeviceID()), @"");
    kscrash_testcode_exchangeDeviceID(previous);
}

- (void)testSetBootTimeLandsInTheSidecarForClassification
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // The boot monitor plugin feeds this before RunContext reads the struct;
    // reboot classification compares it across runs.
    kscm_system_setBootTime(1234567);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1, @"Failed to open sidecar: %s", strerror(errno));
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);
    XCTAssertEqual(sc.bootTimestamp, 1234567);

    api->setEnabled(false, NULL);
}

- (void)testSetDiscSpaceWritesSidecar
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // The disk monitor plugin feeds this at enable and on each poll.
    kscm_system_setDiscSpace(1000, 400);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1, @"Failed to open sidecar: %s", strerror(errno));
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);
    XCTAssertEqual(sc.storageSize, 1000);
    XCTAssertEqual(sc.freeStorageSize, 400);

    api->setEnabled(false, NULL);
}

- (void)testRefreshFreeStorageAtEventOverwritesTheLastPoll
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    kscm_system_setDiscSpace(1000, 1);
    kscm_system_refreshFreeStorageAtEvent(NULL, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1, @"Failed to open sidecar: %s", strerror(errno));
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);
    XCTAssertEqual(sc.storageSize, 1000, @"total is the poller's value");
    XCTAssertGreaterThan(sc.freeStorageSize, 1ULL, @"the event refresh re-samples free storage");

    api->setEnabled(false, NULL);
}

- (void)testBinaryCPUMetadataUsesBinaryImageCacheHeader
{
    const struct mach_header *header = ksbic_getAppHeader();
    XCTAssertNotEqual(header, NULL, @"App header should be available from the binary image cache");

    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    XCTAssertEqual(sc.binaryCPUType, header->cputype);
    XCTAssertEqual(sc.binaryCPUSubType, header->cpusubtype);
    XCTAssertTrue(sc.binaryArchitecture[0] != '\0', @"binaryArchitecture should be populated");

    api->setEnabled(false, NULL);
}

- (void)testBinaryCPUMetadataMissingWhenBinaryImageCacheUnavailable
{
    ksdl_resetCache();
    XCTAssertEqual(ksbic_getAppHeader(), NULL,
                   @"App header should be unavailable before the binary image cache is initialized");

    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    XCTAssertEqual(sc.binaryCPUType, 0);
    XCTAssertEqual(sc.binaryCPUSubType, 0);
    XCTAssertEqual(sc.binaryArchitecture[0], '\0');

    api->setEnabled(false, NULL);
}

- (void)testOSVersionMatchesPlatform
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // Read the sidecar
    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    XCTAssertTrue(sc.osVersion[0] != '\0', @"osVersion should be populated");

#if TARGET_OS_SIMULATOR
    NSString *expected = [NSProcessInfo processInfo].environment[@"SIMULATOR_RUNTIME_BUILD_VERSION"];
    if (expected != nil) {
        XCTAssertEqualObjects(@(sc.osVersion), expected,
                              @"Simulator osVersion should match SIMULATOR_RUNTIME_BUILD_VERSION");
    }

    char kernBuild[256] = { 0 };
    int len = kssysctl_stringForName("kern.osversion", kernBuild, sizeof(kernBuild));
    if (len > 0 && expected != nil) {
        XCTAssertNotEqualObjects(@(sc.osVersion), @(kernBuild),
                                 @"Simulator osVersion should not be the host macOS build");
    }
#else
    char kernBuild[256] = { 0 };
    int len = kssysctl_stringForName("kern.osversion", kernBuild, sizeof(kernBuild));
    XCTAssertGreaterThan(len, 0);
    XCTAssertEqualObjects(@(sc.osVersion), @(kernBuild), @"osVersion should match kern.osversion on non-simulator");
#endif

    api->setEnabled(false, NULL);
}

- (void)testSystemNameMatchesUIKit
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

#if KSCRASH_TEST_HAS_UIDEVICE
    XCTAssertEqualObjects(@(sc.systemName), UIDevice.currentDevice.systemName);
#elif TARGET_OS_OSX
    XCTAssertEqualObjects(@(sc.systemName), @"macOS");
#endif

    api->setEnabled(false, NULL);
}

#if KSCRASH_TEST_HAS_UIDEVICE
// On Mac Catalyst UIKit gives the iOS version the Mac's release corresponds to, which is not the
// macOS version wherever the two numberings differ (macOS 15 is iOS 18).
- (void)testSystemVersionMatchesUIKit
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    XCTAssertEqualObjects(@(sc.systemVersion), UIDevice.currentDevice.systemVersion);

    api->setEnabled(false, NULL);
}
#endif

- (void)testDeviceIDFileIsCreatedThenKept
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"device_id"];
    char first[KSID_SIZE];
    XCTAssertTrue(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, first));
    XCTAssertTrue(ksid_isValid(first));

    NSString *stored = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    XCTAssertEqualObjects(stored, @(first));

    char second[KSID_SIZE];
    XCTAssertTrue(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, second));
    XCTAssertEqualObjects(@(second), @(first));
}

- (void)testCreatedDeviceIDFileIsExcludedFromBackup
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"device_id"];
    char deviceID[KSID_SIZE];
    XCTAssertTrue(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, deviceID));

    NSNumber *isExcluded = nil;
    XCTAssertTrue([[NSURL fileURLWithPath:path] getResourceValue:&isExcluded
                                                          forKey:NSURLIsExcludedFromBackupKey
                                                           error:nil]);
    XCTAssertEqualObjects(isExcluded, @YES);
}

- (void)testMalformedDeviceIDFileIsReplaced
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"device_id"];
    [@"not-a-uuid-not-a-uuid-not-a-uuid-xxxx" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];

    char deviceID[KSID_SIZE];
    XCTAssertTrue(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, deviceID));
    XCTAssertTrue(ksid_isValid(deviceID));

    NSString *stored = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    XCTAssertEqualObjects(stored, @(deviceID));
}

// A file that cannot be read may still hold a good ID, so it keeps it. A descriptor open only for
// writing makes the read fail where a write would still succeed.
- (void)testUnreadableDeviceIDFileIsKept
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"device_id"];
    char stored[KSID_SIZE];
    XCTAssertTrue(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, stored));

    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CLOEXEC);
    XCTAssertGreaterThanOrEqual(fd, 0);
    char deviceID[KSID_SIZE];
    XCTAssertFalse(kscrash_testcode_readOrCreateDeviceIDInFile(fd, path.fileSystemRepresentation, deviceID));
    close(fd);
    XCTAssertTrue(ksid_isValid(deviceID));
    XCTAssertNotEqualObjects(@(deviceID), @(stored));

    NSString *contents = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    XCTAssertEqualObjects(contents, @(stored));
}

- (void)testUnwritableDeviceIDPathStillGivesThisRunAnID
{
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"missing-folder/device_id"];
    char deviceID[KSID_SIZE];
    XCTAssertFalse(kscrash_testcode_readOrCreateDeviceID(path.fileSystemRepresentation, deviceID));
    XCTAssertTrue(ksid_isValid(deviceID));
}

- (void)testDynamicFieldsUpdated
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // Call addContextualInfoToEvent to trigger dynamic field update
    KSCrash_MonitorContext context = { 0 };
    api->addContextualInfoToEvent(&context, NULL);

    // Read the sidecar to check dynamic fields
    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    int fd = open(sidecarFile.fileSystemRepresentation, O_RDONLY);
    XCTAssertNotEqual(fd, -1);
    XCTAssertTrue(ksfu_readBytesFromFD(fd, (char *)&sc, (int)sizeof(sc)));
    close(fd);

    // freeMemory and usableMemory should be non-zero after update
    XCTAssertGreaterThan(sc.freeMemory, 0ULL, @"freeMemory should be populated after addContextualInfoToEvent");
    XCTAssertGreaterThan(sc.usableMemory, 0ULL, @"usableMemory should be populated after addContextualInfoToEvent");

    api->setEnabled(false, NULL);
}

- (void)testStitchProducesValidJSON
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();
    KSCrash_ExceptionHandlerCallbacks callbacks = { .getRunSidecarPath = stubRunSidecarPath };
    api->init(&callbacks, NULL);
    api->setEnabled(true, NULL);

    // Update dynamic fields
    KSCrash_MonitorContext context = { 0 };
    api->addContextualInfoToEvent(&context, NULL);

    api->setEnabled(false, NULL);

    // Build a minimal report dict
    NSDictionary *minimalReport = @{
        KSCrashField_System : @ {},
        KSCrashField_Report : @ { KSCrashField_ProcessName : @"placeholder" },
    };

    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];

    NSDictionary *result = (__bridge_transfer NSDictionary *)api->createStitchedReport(
        (__bridge CFDictionaryRef)minimalReport, sidecarFile.fileSystemRepresentation, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil, @"createStitchedReport should return non-NULL");

    XCTAssertTrue([result isKindOfClass:[NSDictionary class]]);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertTrue([system isKindOfClass:[NSDictionary class]]);
    XCTAssertNotNil(system[KSCrashField_Machine], @"machine should be populated");
    XCTAssertNotNil(system[KSCrashField_ProcessName], @"processName should be populated");
    XCTAssertNotNil(system[KSCrashField_CPUArch], @"cpuArchitecture should be populated");

    NSDictionary *memory = system[KSCrashField_Memory];
    XCTAssertTrue([memory isKindOfClass:[NSDictionary class]]);
    XCTAssertNotNil(memory[KSCrashField_Size], @"memorySize should be populated");
    XCTAssertNotNil(memory[KSCrashField_Free], @"freeMemory should be populated");
    XCTAssertNotNil(memory[KSCrashField_Usable], @"usableMemory should be populated");

    // processName should also be in report.report
    NSDictionary *reportInfo = result[KSCrashField_Report];
    XCTAssertNotNil(reportInfo[KSCrashField_ProcessName], @"processName should be stitched into report info");
}

- (void)testStitchDeliversTheReportUnchangedForInvalidMagic
{
    KSCrashMonitorAPI *api = kscm_system_getAPI();

    // Write a sidecar with bad magic
    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System.ksscr"];
    KSCrash_SystemData sc = {};
    sc.header.magic = (int32_t)0xDEADBEEF;
    sc.header.version = KSCrash_System_CurrentVersion;
    NSData *data = [NSData dataWithBytes:&sc length:sizeof(sc)];
    [data writeToFile:sidecarFile atomically:YES];

    NSDictionary *minimalReport = @{ KSCrashField_System : @ {} };

    NSDictionary *result = (__bridge_transfer NSDictionary *)api->createStitchedReport(
        (__bridge CFDictionaryRef)minimalReport, sidecarFile.fileSystemRepresentation, KSCrashSidecarScopeRun, NULL);
    // NULL is the retry signal, and no later read makes sense of these bytes:
    // returning it would stop the report being finalized for good. It
    // delivers without the system section instead.
    XCTAssertEqualObjects(result, minimalReport);
}

- (void)testReadSystem_v1Sidecar_zeroFillsNewFields
{
    // A sidecar written by a v1 build ends before the appended isBeingDebugged
    // field. The reader reads it as v1 and leaves the new field zero-filled,
    // rather than dropping the previous run's data.
    KSCrash_SystemData sc = {};
    sc.header.magic = KSSYS_MAGIC;
    sc.header.version = 1;  // pretend this is a v1 sidecar
    strlcpy(sc.systemName, "iOS", sizeof(sc.systemName));
    sc.isBeingDebugged = 1;  // trailing byte we deliberately do NOT write

    NSData *full = [NSData dataWithBytes:&sc length:sizeof(sc)];
    NSData *v1 = [full subdataWithRange:NSMakeRange(0, offsetof(KSCrash_SystemData, isBeingDebugged))];
    NSString *sidecarFile = [self.tempDir stringByAppendingPathComponent:@"System-v1.ksscr"];
    XCTAssertTrue([v1 writeToFile:sidecarFile atomically:YES]);

    KSCrash_SystemData out = {};
    XCTAssertEqual(kssidecar_readSystem(sidecarFile.fileSystemRepresentation, &out), KSCrashSidecarReadOK);
    XCTAssertEqual(out.header.version, 1);
    XCTAssertEqualObjects(@(out.systemName), @"iOS");
    // isBeingDebugged wasn't in the v1 file → zero-filled, not the struct's garbage.
    XCTAssertEqual(out.isBeingDebugged, 0);
}

@end
