//
//  KSCrashMonitor_ResourceStitch_Tests.m
//
//  Created by Alexander Cohen on 2026-03-04.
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

#import "KSCrashMonitor_Resource.h"
#import "KSCrashReportFields.h"

#include <fcntl.h>
#include <unistd.h>

#pragma mark - Helpers

static NSString *createTempDir(void)
{
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *writeResourceSidecarBytes(NSString *dir, const KSCrash_ResourceData *data, size_t length)
{
    NSString *path = [dir stringByAppendingPathComponent:@"Resource.ksscr"];
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    NSCAssert(fd >= 0, @"Failed to open sidecar for writing: %s", path.UTF8String);
    ssize_t written = write(fd, data, length);
    NSCAssert(written == (ssize_t)length, @"Short write to sidecar");
    close(fd);
    return path;
}

static NSString *writeResourceSidecar(NSString *dir, KSCrash_ResourceData data)
{
    return writeResourceSidecarBytes(dir, &data, sizeof(data));
}

static KSCrash_ResourceData makeValidResourceData(void)
{
    KSCrash_ResourceData data = {};
    data.header.magic = KSRESOURCE_MAGIC;
    data.header.version = KSCrash_Resource_CurrentVersion;
    data.memoryPressure = 0;  // normal
    data.memoryLevel = 1;     // warn
    data.memoryHeadroom = 2;  // urgent
    data.memoryFootprint = 50000000;
    data.memoryRemaining = 150000000;
    data.memoryLimit = 200000000;
    data.systemMemoryRemaining = 500000000;
    data.systemMemoryLimit = 8000000000;
    data.batteryLevel = 72;
    data.batteryState = KSCrashBatteryStateCharging;
    data.lowPowerMode = 0;
    data.cpuCoreCount = 6;
    data.cpuUsageUser = 350;    // 350 permil = 0.35 cores worth of user time
    data.cpuUsageSystem = 120;  // 120 permil = 0.12 cores worth of system time
    data.cpuState = 0;          // normal
    data.thermalState = 1;      // fair
    data.threadCount = 42;
    data.dataProtectionActive = 1;
    data.dataProtectionUpdatedAtNs = 1000;
    return data;
}

#pragma mark - Tests

@interface KSCrashMonitor_ResourceStitch_Tests : XCTestCase
@property(nonatomic, strong) NSString *tempDir;
@end

@implementation KSCrashMonitor_ResourceStitch_Tests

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
    XCTAssertTrue(kscm_resource_createStitchedReport(NULL, "/tmp/fake", KSCrashSidecarScopeRun, NULL) == NULL);
}

- (void)testNullSidecarPathReturnsNull
{
    XCTAssertTrue(
        kscm_resource_createStitchedReport((__bridge CFDictionaryRef) @{}, NULL, KSCrashSidecarScopeRun, NULL) == NULL);
}

- (void)testWrongScopeReturnsInputUnchanged
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{ @"report" : @ {} };
    // Resource is run-scope only; report scope returns the input unchanged
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeReport, NULL);
    XCTAssertNotNil(result);
    XCTAssertEqualObjects(result, report);
}

#pragma mark - Invalid Sidecar

// A sidecar no later read could make sense of is a verdict, not a hiccup:
// returning the stitch's retry signal for one stops the report being finalized
// for good. These deliver the report without this monitor's section instead.

- (void)testBadMagicDeliversTheReportUnchanged
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.header.magic = 0x12345678;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testVersionZeroDeliversTheReportUnchanged
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.header.version = 0;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testFutureVersionDeliversTheReportUnchanged
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.header.version = KSCrash_Resource_CurrentVersion + 1;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testTruncatedSidecarDeliversTheReportUnchanged
{
    // Write fewer bytes than sizeof(KSCrash_ResourceData)
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"Resource.ksscr"];
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    XCTAssertTrue(fd >= 0);
    uint8_t partial[16] = {};
    write(fd, partial, sizeof(partial));
    close(fd);

    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testMissingSidecarFileDeliversTheReportUnchanged
{
    NSString *missingPath = [self.tempDir stringByAppendingPathComponent:@"missing.ksscr"];
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, missingPath.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

#pragma mark - Older Versions

- (void)testVersion1SidecarLoadsWithoutSystemFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.header.version = 1;
    NSString *path = writeResourceSidecarBytes(self.tempDir, &data, KSCrash_Resource_V1Size);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *appMemory = result[KSCrashField_System][KSCrashField_AppMemory];
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryFootprint], @(50000000));
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryLevel], @"warn");
    XCTAssertNil(appMemory[KSCrashField_MemoryHeadroom]);
    XCTAssertNil(appMemory[KSCrashField_SystemMemoryRemaining]);
    XCTAssertNil(appMemory[KSCrashField_SystemMemoryLimit]);
}

- (void)testVersion2SidecarTruncatedToV1SizeDeliversTheReportUnchanged
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecarBytes(self.tempDir, &data, KSCrash_Resource_V1Size);
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testVersion1SidecarAtV2SizeDeliversTheReportUnchanged
{
    // The declared version's size must match the size read: a v1 declaration
    // can only legitimately exist in a v1-sized file. That verdict never
    // changes on a later read, so the report is delivered without the section
    // rather than asking to be retried forever.
    KSCrash_ResourceData data = makeValidResourceData();
    data.header.version = 1;
    NSString *path = writeResourceSidecarBytes(self.tempDir, &data, KSCrash_Resource_V2Size);
    NSDictionary *report = @{ @"report" : @ {} };
    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertEqualObjects(result, report);
}

- (void)testOutOfRangeStateBytesStitchAsUnknown
{
    // Single-byte corruption of a state field must degrade to "unknown", not
    // abort report delivery.
    KSCrash_ResourceData data = makeValidResourceData();
    data.memoryHeadroom = 200;
    data.memoryLevel = 250;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *appMemory = result[KSCrashField_System][KSCrashField_AppMemory];
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryHeadroom], @"unknown");
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryLevel], @"unknown");
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryPressure], @"normal");
}

- (void)testZeroSystemMemoryLimitOmitsSystemFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.systemMemoryRemaining = 0;
    data.systemMemoryLimit = 0;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *appMemory = result[KSCrashField_System][KSCrashField_AppMemory];
    XCTAssertNil(appMemory[KSCrashField_MemoryHeadroom]);
    XCTAssertNil(appMemory[KSCrashField_SystemMemoryRemaining]);
    XCTAssertNil(appMemory[KSCrashField_SystemMemoryLimit]);
}

#pragma mark - Valid Stitch

- (void)testStitchCreatesSystemDict
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    XCTAssertNotNil(result[KSCrashField_System]);
}

- (void)testStitchAppMemoryFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *appMemory = result[KSCrashField_System][KSCrashField_AppMemory];
    XCTAssertNotNil(appMemory);
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryFootprint], @(50000000));
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryRemaining], @(150000000));
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryLimit], @(200000000));
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryPressure], @"normal");
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryLevel], @"warn");
    XCTAssertEqualObjects(appMemory[KSCrashField_MemoryHeadroom], @"urgent");
    XCTAssertEqualObjects(appMemory[KSCrashField_SystemMemoryRemaining], @(500000000));
    XCTAssertEqualObjects(appMemory[KSCrashField_SystemMemoryLimit], @(8000000000));
}

- (void)testStitchResourceFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[KSCrashField_BatteryLevel], @(72));
    XCTAssertEqualObjects(system[KSCrashField_BatteryState], @(2));
    XCTAssertEqualObjects(system[KSCrashField_LowPowerModeEnabled], @NO);
    XCTAssertEqualObjects(system[KSCrashField_CPUCoreCount], @(6));
    XCTAssertEqualObjects(system[KSCrashField_CPUUsageUser], @(350));
    XCTAssertEqualObjects(system[KSCrashField_CPUUsageSystem], @(120));
    XCTAssertEqualObjects(system[KSCrashField_CPUState], @"normal");
    XCTAssertEqualObjects(system[KSCrashField_CPUAverageUsagePermil], @(0));
    XCTAssertEqualObjects(system[KSCrashField_ThermalState], @(1));
    XCTAssertEqualObjects(system[KSCrashField_ThreadCount], @(42));
    XCTAssertEqualObjects(system[KSCrashField_DataProtectionActive], @YES);
}

- (void)testBatteryLevel255OmitsBatteryLevel
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.batteryLevel = 255;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertNil(system[KSCrashField_BatteryLevel]);
    // batteryState should still be present
    XCTAssertNotNil(system[KSCrashField_BatteryState]);
}

- (void)testDataProtectionInactive
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.dataProtectionActive = 0;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    XCTAssertEqualObjects(result[KSCrashField_System][KSCrashField_DataProtectionActive], @NO);
}

- (void)testUnreadDataProtectionIsOmitted
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.dataProtectionActive = 1;
    data.dataProtectionUpdatedAtNs = 0;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    XCTAssertNil(result[KSCrashField_System][KSCrashField_DataProtectionActive]);
}

- (void)testLowPowerModeEnabled
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.lowPowerMode = 1;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    XCTAssertEqualObjects(result[KSCrashField_System][KSCrashField_LowPowerModeEnabled], @YES);
}

#pragma mark - Existing Data Preservation

- (void)testStitchPreservesExistingSystemFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);

    NSDictionary *existing = @{
        KSCrashField_System : @ {
            @"existing_field" : @"should_survive",
        }
    };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)existing, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[@"existing_field"], @"should_survive");
    // Resource fields should also be present
    XCTAssertNotNil(system[KSCrashField_BatteryLevel]);
}

- (void)testStitchPreservesExistingAppMemoryFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);

    NSDictionary *existing = @{
        KSCrashField_System : @ {
            KSCrashField_AppMemory : @ {
                @"existing_memory_field" : @"should_survive",
            }
        }
    };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)existing, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *appMemory = result[KSCrashField_System][KSCrashField_AppMemory];
    XCTAssertEqualObjects(appMemory[@"existing_memory_field"], @"should_survive");
    // Resource memory fields should also be present
    XCTAssertNotNil(appMemory[KSCrashField_MemoryFootprint]);
}

- (void)testStitchPreservesNonSystemFields
{
    KSCrash_ResourceData data = makeValidResourceData();
    NSString *path = writeResourceSidecar(self.tempDir, data);

    NSDictionary *existing = @{
        @"crash" : @ { @"error" : @ { @"type" : @"mach" } },
    };

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)existing, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    XCTAssertEqualObjects(result[@"crash"][@"error"][@"type"], @"mach");
    XCTAssertNotNil(result[KSCrashField_System]);
}

#pragma mark - Edge Cases

- (void)testAllThermalStatesStitchCorrectly
{
    for (uint8_t state = 0; state <= 3; state++) {
        KSCrash_ResourceData data = makeValidResourceData();
        data.thermalState = state;
        NSString *path = writeResourceSidecar(self.tempDir, data);
        NSDictionary *report = @{};

        NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
            (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
        XCTAssertTrue(result != nil);

        XCTAssertEqualObjects(result[KSCrashField_System][KSCrashField_ThermalState], @(state));
    }
}

- (void)testNormalCPUStateStitchesCorrectly
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.cpuState = 0;
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[KSCrashField_CPUState], @"normal");
    XCTAssertNil(system[KSCrashField_CPUTimeInWindow]);
    XCTAssertNil(system[KSCrashField_CPUWallTimeInWindow]);
}

- (void)testCriticalCPUStateStitchesWithWindowData
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.cpuState = 2;                            // critical
    data.cpuAverageUsagePermil = 850;             // 85% of total capacity
    data.cpuTimeInWindowNs = 48000000000ULL;      // 48s of CPU time
    data.cpuWallTimeInWindowNs = 60000000000ULL;  // over 60s wall time
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[KSCrashField_CPUState], @"critical");
    XCTAssertEqualObjects(system[KSCrashField_CPUAverageUsagePermil], @(850));
    XCTAssertEqualObjects(system[KSCrashField_CPUUsageUser], @(350));
    XCTAssertEqualObjects(system[KSCrashField_CPUUsageSystem], @(120));
    XCTAssertEqualWithAccuracy([system[KSCrashField_CPUTimeInWindow] doubleValue], 48.0, 0.01);
    XCTAssertEqualWithAccuracy([system[KSCrashField_CPUWallTimeInWindow] doubleValue], 60.0, 0.01);
}

- (void)testWarningCPUStateStitchesCorrectly
{
    KSCrash_ResourceData data = makeValidResourceData();
    data.cpuState = 1;                             // warning
    data.cpuAverageUsagePermil = 520;              // 52% of total capacity
    data.cpuTimeInWindowNs = 100000000000ULL;      // 100s of CPU time
    data.cpuWallTimeInWindowNs = 180000000000ULL;  // over 180s wall time
    NSString *path = writeResourceSidecar(self.tempDir, data);
    NSDictionary *report = @{};

    NSDictionary *result = (__bridge_transfer NSDictionary *)kscm_resource_createStitchedReport(
        (__bridge CFDictionaryRef)report, path.UTF8String, KSCrashSidecarScopeRun, NULL);
    XCTAssertTrue(result != nil);

    NSDictionary *system = result[KSCrashField_System];
    XCTAssertEqualObjects(system[KSCrashField_CPUState], @"warning");
    XCTAssertEqualObjects(system[KSCrashField_CPUAverageUsagePermil], @(520));
    XCTAssertEqualWithAccuracy([system[KSCrashField_CPUTimeInWindow] doubleValue], 100.0, 0.01);
    XCTAssertEqualWithAccuracy([system[KSCrashField_CPUWallTimeInWindow] doubleValue], 180.0, 0.01);
}

@end
