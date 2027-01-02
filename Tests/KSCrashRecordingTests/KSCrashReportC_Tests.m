//
//  KSCrashReportC_Tests.m
//
//  Created by Alexander Cohen on 2025-12-27.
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

#import <TargetConditionals.h>
#import <XCTest/XCTest.h>
#import <mach/mach.h>

#import "KSBinaryImageCache.h"
#import "KSCrashC.h"
#import "KSCrashMonitor.h"
#import "KSCrashMonitorAPI.h"
#import "KSCrashMonitorHelper.h"
#import "KSCrashMonitor_MachException.h"
#import "KSCrashMonitor_NSException.h"
#import "KSCrashReportC.h"

extern void kscrash_testcode_setRunID(const char *runID);
extern void ksbic_testcode_setAllImageInfos(struct dyld_all_image_infos *infos);
#import "KSDynamicLinker.h"
#import "KSJSONCodec.h"
#import "KSMachineContext.h"
#import "KSStackCursor_Backtrace.h"
#import "KSStackCursor_SelfThread.h"
#import "MonitorTestControl.h"

#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>

static void writeFloatMonitorSection(__unused const KSCrash_MonitorContext *eventContext,
                                     const KSCrashReportWriter *writer, __unused void *context)
{
    writer->addFloatElement(writer, "ratio", 0.2f);
    writer->addFloatingPointElement(writer, "precise", 0.1);
    writer->addFloatingPointElement(writer, "infinite", (double)INFINITY);
    writer->addFloatElement(writer, "notANumber", NAN);
}
static void writeTestMonitorSection(__unused const KSCrash_MonitorContext *eventContext,
                                    const KSCrashReportWriter *writer, __unused void *context)
{
    writer->addStringElement(writer, "custom_key", "custom_value");
}

#pragma mark - Test monitor exercising the no-nulls contract

// Guarded with the tests that use it: without Mach there is no report to write,
// and an unused file-scope function is an error in that build.
#if KSCRASH_HAS_MACH

static void nullContractWriteSection(__unused const KSCrash_MonitorContext *eventContext,
                                     const KSCrashReportWriter *writer, __unused void *context)
{
    static const unsigned char uuidBytes[16] = { 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
                                                 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10 };
    writer->addStringElement(writer, "present_string", "value");
    writer->addStringElement(writer, "absent_string", NULL);
    writer->addUUIDElement(writer, "present_uuid", uuidBytes);
    writer->addUUIDElement(writer, "absent_uuid", NULL);
    writer->addFloatingPointElement(writer, "present_double", 1.5);
    writer->addFloatingPointElement(writer, "absent_nan", NAN);
    writer->addFloatingPointElement(writer, "absent_inf", INFINITY);
    writer->addFloatingPointElement(writer, "absent_neg_inf", -INFINITY);
    writer->addDataElement(writer, "present_data", "\x01\x02", 2);
    // A length with no pointer: the encoder would walk the NULL.
    writer->addDataElement(writer, "absent_data", NULL, 2);
    writer->beginArray(writer, "list");
    {
        writer->addStringElement(writer, NULL, "a");
        writer->addStringElement(writer, NULL, NULL);
        writer->addStringElement(writer, NULL, "b");
    }
    writer->endContainer(writer);
}

static KSCrashMonitorAPI g_nullContractMonitorAPI;

#endif

/// A class the tests restrict via doNotIntrospectClasses.
@interface KSCrashTestRestrictedSecret : NSObject
@end
@implementation KSCrashTestRestrictedSecret
@end

/** Removes a monitor a test registered. A test that never set it up leaves the table zeroed. */
static void removeMonitorIfSet(const KSCrashMonitorAPI *api)
{
    if (api->monitorId != NULL) {
        monitortest_remove(api->monitorId);
    }
}

@interface KSCrashReportC_Tests : XCTestCase
@end

@implementation KSCrashReportC_Tests {
    KSCrashMonitorAPI _customMonitorAPI;
    KSCrashMonitorAPI _floatMonitorAPI;
}

- (void)setUp
{
    [super setUp];
}

- (void)tearDown
{
    removeMonitorIfSet(&_customMonitorAPI);
    removeMonitorIfSet(&_floatMonitorAPI);
    [super tearDown];
}

/// A monitor-caused report for the monitor id `monitorId`, written and
/// read back.
- (NSDictionary *)writeReportForMonitor:(KSCrashMonitorAPI *)monitorAPI monitorId:(const char *)monitorId
{
    return [self writeReportForMonitor:monitorAPI monitorId:monitorId section:writeTestMonitorSection];
}

- (NSDictionary *)writeReportForMonitor:(KSCrashMonitorAPI *)monitorAPI
                              monitorId:(const char *)monitorId
                                section:(void (*)(const KSCrash_MonitorContext *, const KSCrashReportWriter *,
                                                  void *))section
{
    monitorAPI->monitorId = monitorId;
    monitorAPI->writeInReportSection = section;
    monitortest_addPlugin(monitorAPI);

    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));
    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "MONITORSECTIONTEST");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.omitBinaryImages = true;
    context.monitorId = monitorAPI->monitorId;

    NSString *path = [self temporaryReportPath];
    NSDictionary *json = nil;
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);
        json = [self readJSONObjectAtPath:path];
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    return json;
}

- (void)testWriteRecrashReportPreservesTheOriginalReportID
{
    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));
    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "4c1b2f3e-0000-4000-8000-00000000000a");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.omitBinaryImages = true;
    context.monitorId = "TestMonitor";

    NSString *path = [self temporaryReportPath];
    NSDictionary *json = nil;
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        // The handler crashed: the recrash context has its own fresh event
        // id, but the rewritten file keeps the identity its filename carries.
        KSCrash_MonitorContext recrashContext = { 0 };
        snprintf(recrashContext.eventID, sizeof(recrashContext.eventID), "ffffffff-ffff-4fff-8fff-ffffffffffff");
        recrashContext.offendingMachineContext = &machineContext;
        recrashContext.stackCursor = &stackCursor;
        recrashContext.omitBinaryImages = true;
        recrashContext.monitorId = "TestMonitor";
        kscrashreport_writeRecrashReport(&recrashContext, path.UTF8String, "4c1b2f3e-0000-4000-8000-00000000000a");
        json = [self readJSONObjectAtPath:path];
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }

    XCTAssertEqualObjects(json[@"report"][@"id"], @"4c1b2f3e-0000-4000-8000-00000000000a");
    XCTAssertEqualObjects(json[@"recrash_report"][@"report"][@"id"], @"4c1b2f3e-0000-4000-8000-00000000000a",
                          @"the embedded original keeps its id too");
    XCTAssertNotNil(json[@"crash"][@"crashed_thread"]);
}

- (void)testWriteRecrashReportWithoutAMachineContextLeavesOutTheCrashedThread
{
    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));
    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "4c1b2f3e-0000-4000-8000-00000000000b");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.omitBinaryImages = true;
    context.monitorId = "TestMonitor";

    NSString *path = [self temporaryReportPath];
    NSDictionary *json = nil;
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        // The event that recrashed is about no thread of this process, as a profile is, so
        // it carries no machine context and no stack.
        KSCrash_MonitorContext recrashContext = { 0 };
        snprintf(recrashContext.eventID, sizeof(recrashContext.eventID), "ffffffff-ffff-4fff-8fff-ffffffffffff");
        recrashContext.omitBinaryImages = true;
        recrashContext.monitorId = "TestMonitor";
        kscrashreport_writeRecrashReport(&recrashContext, path.UTF8String, "4c1b2f3e-0000-4000-8000-00000000000b");
        json = [self readJSONObjectAtPath:path];
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }

    XCTAssertEqualObjects(json[@"report"][@"id"], @"4c1b2f3e-0000-4000-8000-00000000000b");
    XCTAssertNotNil(json[@"recrash_report"], @"the interrupted report is still embedded");
    XCTAssertNotNil(json[@"crash"][@"error"]);
    XCTAssertNil(json[@"crash"][@"crashed_thread"]);
}

- (void)testWriteStandardReportFencesACustomMonitorSection
{
    NSDictionary *error = [self writeReportForMonitor:&_customMonitorAPI
                                            monitorId:"TestCustomMonitor"][@"crash"][@"error"];

    XCTAssertEqualObjects(error[@"type"], @"TestCustomMonitor");
    XCTAssertEqualObjects(error[@"monitor_data"][@"TestCustomMonitor"][@"custom_key"], @"custom_value");
    XCTAssertNil(error[@"TestCustomMonitor"], @"The section lives only in the fenced namespace");
}

- (void)testWriteStandardReportOmitsAnEmptyRunID
{
    // A corpse the extension could not stamp has no run id. An empty string
    // is not an id: the report model refuses it and the report is never sent.
    const char *current = kscrash_getRunID();
    NSString *saved = current != NULL ? @(current) : nil;
    kscrash_clearRunID();
    NSDictionary *info = nil;
    @try {
        info = [self writeReportForMonitor:&_customMonitorAPI monitorId:"TestCustomMonitor"][@"report"];
    } @finally {
        kscrash_testcode_setRunID(saved.length > 0 ? saved.UTF8String : NULL);
    }
    XCTAssertNotNil(info[@"id"]);
    XCTAssertNil(info[@"run_id"], @"an empty run id is absence, not \"\"");
}

- (void)testWriteStandardReportKeepsAFloatAtItsOwnPrecision
{
    // A float widened to a double and printed at DBL_DIG carries the
    // widening's noise, not the value: 0.2f comes out 0.200000002980232. The
    // writer takes floats through their own slot so the digits it prints are
    // the ones the value is worth.
    NSDictionary *section =
        [self writeReportForMonitor:&_floatMonitorAPI monitorId:"TestFloatMonitor"
                            section:writeFloatMonitorSection][@"crash"][@"error"][@"monitor_data"][@"TestFloatMonitor"];

    XCTAssertEqualObjects([section[@"ratio"] stringValue], @"0.2");
    XCTAssertEqualObjects([section[@"precise"] stringValue], @"0.1");

    // JSON carries no infinity: the encoder writes `1e999`, and one of those
    // anywhere in a report makes the whole thing undeliverable, so the element
    // is left out rather than written. The keys that can be written still are.
    XCTAssertNil(section[@"infinite"]);
    XCTAssertNil(section[@"notANumber"]);
}

- (NSString *)temporaryReportPath
{
    return [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"kscrash-report-%@.json", [NSUUID UUID].UUIDString]];
}

- (NSDictionary *)readJSONObjectAtPath:(NSString *)path
{
    NSData *data = [NSData dataWithContentsOfFile:path];
    XCTAssertNotNil(data);
    if (data == nil) {
        return nil;
    }

    NSError *error = nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    XCTAssertNil(error);
    XCTAssertTrue([json isKindOfClass:[NSDictionary class]]);
    return json;
}

#pragma mark - Basic Functionality Tests

#pragma mark - Contention Tests

- (void)testWriteStandardReportPreserves64BitMachCodeAndSubcode
{
#if KSCRASH_HAS_MACH
    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));

    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "MACHCODETEST");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.registersAreValid = true;
    context.omitBinaryImages = true;
    context.monitorId = KSCrashMonitorID_MachException;
    context.crashReason = "Mach code serialization test";
    context.faultAddress = (uintptr_t)0xDEADBEEF;
    context.mach.type = EXC_BAD_ACCESS;
    context.mach.code = INT64_C(0x123456789ABCDEF0);
    context.mach.subcode = INT64_C(0x7EEDFACEDEADBEEF);
    context.signal.signum = SIGBUS;

    NSString *path = [self temporaryReportPath];
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        NSDictionary *json = [self readJSONObjectAtPath:path];
        NSDictionary *crash = json[@"crash"];
        NSDictionary *error = crash[@"error"];
        NSDictionary *mach = error[@"mach"];

        XCTAssertEqual([mach[@"code"] unsignedLongLongValue], UINT64_C(0x123456789ABCDEF0));
        XCTAssertEqual([mach[@"subcode"] unsignedLongLongValue], UINT64_C(0x7EEDFACEDEADBEEF));
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
#endif
}

/** Write a report carrying the given user info and hand back the file's raw bytes. */
#pragma mark - No Nulls In A Report

/** Collect the paths of every JSON null in the tree, so a failure names the offender. */
- (void)collectNullPathsIn:(id)node path:(NSString *)path into:(NSMutableArray<NSString *> *)paths
{
    if ([node isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in (NSDictionary *)node) {
            id value = [(NSDictionary *)node objectForKey:key];
            NSString *childPath = [NSString stringWithFormat:@"%@.%@", path, key];
            if ([value isKindOfClass:[NSNull class]]) {
                [paths addObject:childPath];
            } else {
                [self collectNullPathsIn:value path:childPath into:paths];
            }
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        NSArray *array = (NSArray *)node;
        for (NSUInteger i = 0; i < array.count; i++) {
            id value = array[i];
            NSString *childPath = [NSString stringWithFormat:@"%@[%lu]", path, (unsigned long)i];
            if ([value isKindOfClass:[NSNull class]]) {
                [paths addObject:childPath];
            } else {
                [self collectNullPathsIn:value path:childPath into:paths];
            }
        }
    }
}

- (NSDictionary *)writeReportForMonitorId:(const char *)monitorId toPath:(NSString *)path
{
    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));

    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "NULLCONTRACT");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.registersAreValid = true;
    context.monitorId = monitorId;
    context.crashReason = "No-nulls contract test";

    kscrashreport_writeStandardReport(&context, path.UTF8String);
    return [self readJSONObjectAtPath:path];
}

- (void)testWriterOmitsNullValuesInsteadOfWritingNull
{
#if KSCRASH_HAS_MACH
    g_nullContractMonitorAPI.monitorId = "NullContractTestMonitor";
    g_nullContractMonitorAPI.writeInReportSection = nullContractWriteSection;
    monitortest_addPlugin(&g_nullContractMonitorAPI);

    NSString *path = [self temporaryReportPath];
    @try {
        NSDictionary *json = [self writeReportForMonitorId:"NullContractTestMonitor" toPath:path];
        NSDictionary *section = json[@"crash"][@"error"][@"monitor_data"][@"NullContractTestMonitor"];
        XCTAssertNotNil(section, @"the test monitor's section should be present");

        XCTAssertEqualObjects(section[@"present_string"], @"value");
        XCTAssertEqualObjects(section[@"present_uuid"], @"01234567-89AB-CDEF-FEDC-BA9876543210");
        XCTAssertEqualObjects(section[@"present_double"], @1.5);
        XCTAssertEqualObjects(section[@"present_data"], @"0102");

        // A value the producer does not have leaves no trace at all: not a null,
        // and not a key holding one.
        XCTAssertNil(section[@"absent_string"]);
        XCTAssertNil(section[@"absent_uuid"]);
        XCTAssertFalse([section.allKeys containsObject:@"absent_string"]);
        XCTAssertFalse([section.allKeys containsObject:@"absent_uuid"]);

        // JSON has no non-finite numbers: NaN would go out as the literal null
        // and an infinity as 1e999, which a strict reader rejects whole.
        XCTAssertFalse([section.allKeys containsObject:@"absent_nan"]);
        XCTAssertFalse([section.allKeys containsObject:@"absent_inf"]);
        XCTAssertFalse([section.allKeys containsObject:@"absent_neg_inf"]);
        XCTAssertFalse([section.allKeys containsObject:@"absent_data"]);

        // Same in an array: the element is not added, rather than added as null.
        XCTAssertEqualObjects(section[@"list"], (@[ @"a", @"b" ]));
    } @finally {
        removeMonitorIfSet(&g_nullContractMonitorAPI);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
#endif
}

- (void)testStandardReportHoldsNoNulls
{
#if KSCRASH_HAS_MACH
    NSString *path = [self temporaryReportPath];
    @try {
        NSDictionary *json = [self writeReportForMonitorId:KSCrashMonitorID_MachException toPath:path];
        NSMutableArray<NSString *> *nullPaths = [NSMutableArray array];
        [self collectNullPathsIn:json path:@"" into:nullPaths];
        XCTAssertEqualObjects(nullPaths, @[], @"a report holds no nulls");
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
#endif
}

- (void)testRestrictedClassObjectWritesASingleTypeAndNoContents
{
    __attribute__((objc_precise_lifetime)) KSCrashTestRestrictedSecret *secret = [KSCrashTestRestrictedSecret new];
    const char *restricted[] = { "KSCrashTestRestrictedSecret" };
    kscrashreport_setDoNotIntrospectClasses(restricted, 1);

    struct KSMachineContext machineContext = { 0 };
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), &machineContext, true));
    KSStackCursor stackCursor;
    kssc_initSelfThread(&stackCursor, 0);

    KSCrash_MonitorContext context = { 0 };
    snprintf(context.eventID, sizeof(context.eventID), "RESTRICTEDTEST");
    context.offendingMachineContext = &machineContext;
    context.stackCursor = &stackCursor;
    context.omitBinaryImages = true;
    context.monitorId = kscm_nsexception_getAPI()->monitorId;
    context.NSException.name = "TestException";
    char reason[64];
    snprintf(reason, sizeof(reason), "Object at %p is upset", (__bridge void *)secret);
    context.crashReason = reason;

    NSString *path = [self temporaryReportPath];
    NSDictionary *json = nil;
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);
        json = [self readJSONObjectAtPath:path];
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        kscrashreport_setDoNotIntrospectClasses(NULL, 0);
    }

    NSDictionary *referenced = json[@"crash"][@"error"][@"nsexception"][@"referenced_object"];
    XCTAssertNotNil(referenced);
    // The restricted record is complete as address + type + class. The
    // raw-memory fallback must not run: it would add a second "type" key
    // (surfacing here as "unknown" or "string" under last-key-wins) and
    // could write the restricted object's memory as a string value.
    XCTAssertEqualObjects(referenced[@"type"], @"objc_object");
    XCTAssertEqualObjects(referenced[@"class"], @"KSCrashTestRestrictedSecret");
    XCTAssertNil(referenced[@"value"]);
    XCTAssertNil(referenced[@"ivars"]);
}

#pragma mark - Provided Binary Images

/** Build the minimal context the writer needs, pointing at the current thread. */
- (void)fillWriterContext:(KSCrash_MonitorContext *)context machineContext:(struct KSMachineContext *)machineContext
{
    XCTAssertTrue(ksmc_getContextForThread(pthread_mach_thread_np(pthread_self()), machineContext, true));
    snprintf(context->eventID, sizeof(context->eventID), "BINARYIMAGETEST");
    context->offendingMachineContext = machineContext;
    context->registersAreValid = true;
    context->monitorId = KSCrashMonitorID_MachException;
    context->mach.type = EXC_BAD_ACCESS;
    context->signal.signum = SIGBUS;
}

// An out-of-process report (a corpse) must list the subject's images, which the caller
// provides, not whatever happens to be loaded in the reporting process.
- (void)testWriteStandardReportUsesProvidedBinaryImages
{
    struct KSMachineContext machineContext = { 0 };
    KSCrash_MonitorContext context = { 0 };
    [self fillWriterContext:&context machineContext:&machineContext];

    const uint8_t uuid[16] = { 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                               0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    KSBinaryImage providedImages[2] = {
        { .address = 0x100000000,
          .vmAddress = 0x4000,
          .size = 0x8000,
          .name = "/corpse/app/Binary",
          .uuid = uuid,
          .cpuType = 16777228,
          .cpuSubType = 2 },
        { .address = 0x200000000, .size = 0x4000, .name = "/corpse/lib/Framework", .uuid = NULL, .cpuType = 16777228 },
    };
    context.providedBinaryImages = providedImages;
    context.providedBinaryImageCount = 2;

    NSString *path = [self temporaryReportPath];
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        NSArray *images = [self readJSONObjectAtPath:path][@"binary_images"];
        XCTAssertEqual(images.count, 2, @"Exactly the provided images, nothing from live dyld");

        NSDictionary *first = images[0];
        XCTAssertEqual([first[@"image_addr"] unsignedLongLongValue], 0x100000000);
        XCTAssertEqual([first[@"image_vmaddr"] unsignedLongLongValue], 0x4000);
        XCTAssertEqual([first[@"image_size"] unsignedLongLongValue], 0x8000);
        XCTAssertEqualObjects(first[@"name"], @"/corpse/app/Binary");
        XCTAssertEqualObjects([first[@"uuid"] lowercaseString], @"00112233-4455-6677-8899-aabbccddeeff");
        XCTAssertEqual([first[@"cpu_type"] intValue], 16777228);
        XCTAssertEqual([first[@"cpu_subtype"] intValue], 2);

        NSDictionary *second = images[1];
        XCTAssertEqual([second[@"image_addr"] unsignedLongLongValue], 0x200000000);
        XCTAssertEqualObjects(second[@"name"], @"/corpse/lib/Framework");
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

// Compact mode must not filter a provided image list: remote frames never populate the
// referenced-image set (they don't symbolicate, and the set would hold this process's
// bases anyway), so filtering would ship an empty binary_images section.
- (void)testWriteStandardReportKeepsProvidedBinaryImagesInCompactMode
{
    struct KSMachineContext machineContext = { 0 };
    KSCrash_MonitorContext context = { 0 };
    [self fillWriterContext:&context machineContext:&machineContext];

    KSBinaryImage providedImages[2] = {
        { .address = 0x100000000, .size = 0x8000, .name = "/corpse/app/Binary", .cpuType = 16777228 },
        { .address = 0x200000000, .size = 0x4000, .name = "/corpse/lib/Framework", .cpuType = 16777228 },
    };
    context.providedBinaryImages = providedImages;
    context.providedBinaryImageCount = 2;

    kscrashreport_setCompactBinaryImages(true);
    NSString *path = [self temporaryReportPath];
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        NSArray *images = [self readJSONObjectAtPath:path][@"binary_images"];
        XCTAssertEqual(images.count, 2, @"Compact mode must keep every provided image");
    } @finally {
        kscrashreport_setCompactBinaryImages(false);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

- (void)testWriteStandardReportDefaultsToLiveBinaryImages
{
    // The live path reads the binary image cache, which install normally initializes.
    ksdl_init();

    struct KSMachineContext machineContext = { 0 };
    KSCrash_MonitorContext context = { 0 };
    [self fillWriterContext:&context machineContext:&machineContext];

    NSString *path = [self temporaryReportPath];
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);

        NSArray *images = [self readJSONObjectAtPath:path][@"binary_images"];
        XCTAssertGreaterThan(images.count, 10, @"Without a provided list, the live process's images are written");
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

#if TARGET_OS_SIMULATOR

- (NSArray<NSDictionary *> *)simulatorDyldEntriesInReport:(NSDictionary *)report
{
    const struct mach_header *header = ksbic_getSimulatorDyldHeader();
    uint8_t uuid[16] = { 0 };
    XCTAssertTrue(ksbic_copyUUIDForHeader(header, uuid));
    NSString *uuidString = [[NSUUID alloc] initWithUUIDBytes:uuid].UUIDString;

    NSMutableArray *entries = [NSMutableArray array];
    for (NSDictionary *image in report[@"binary_images"]) {
        if ([image[@"image_addr"] unsignedLongLongValue] == (uint64_t)(uintptr_t)header) {
            XCTAssertEqualObjects([image[@"name"] lastPathComponent], @"dyld_sim");
            XCTAssertEqualObjects([image[@"uuid"] uppercaseString], uuidString);
            [entries addObject:image];
        }
    }
    return entries;
}

// A report of this process whose crashed thread has the one given frame.
- (NSDictionary *)writeReportWithLiveBinaryImagesAndFrame:(uintptr_t)frame
{
    struct KSMachineContext machineContext = { 0 };
    KSCrash_MonitorContext context = { 0 };
    [self fillWriterContext:&context machineContext:&machineContext];
    KSStackCursor stackCursor;
    kssc_initWithBacktrace(&stackCursor, &frame, 1, 0);
    context.stackCursor = &stackCursor;

    NSString *path = [self temporaryReportPath];
    @try {
        kscrashreport_writeStandardReport(&context, path.UTF8String);
        return [self readJSONObjectAtPath:path];
    } @finally {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

- (void)testReportListsTheSimulatorDyldOnce
{
    ksdl_init();
    NSDictionary *report = [self writeReportWithLiveBinaryImagesAndFrame:(uintptr_t)&writeFloatMonitorSection];
    XCTAssertEqual([self simulatorDyldEntriesInReport:report].count, 1u);
}

// Whether dyld's own list holds the simulator's dyld depends on the macOS running the simulator,
// so this plays a host that lists it. Such a host lists it under its full path.
- (void)testReportListsTheSimulatorDyldOnceWhenDyldListsItToo
{
    ksdl_init();

    struct task_dyld_info dyldInfo;
    mach_msg_type_number_t infoCount = TASK_DYLD_INFO_COUNT;
    XCTAssertEqual(task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyldInfo, &infoCount), KERN_SUCCESS);
    static struct dyld_all_image_infos infos;
    infos = *(struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;

    extern const struct mach_header __dso_handle;
    struct dyld_image_info images[2] = {
        { &__dso_handle, "/fake/app", 0 },
        { ksbic_getSimulatorDyldHeader(), "/fake/RuntimeRoot/usr/lib/dyld_sim", 0 },
    };
    infos.infoArray = images;
    infos.infoArrayCount = 2;

    ksbic_testcode_setAllImageInfos(&infos);
    @try {
        NSDictionary *report = [self writeReportWithLiveBinaryImagesAndFrame:(uintptr_t)&writeFloatMonitorSection];
        NSArray<NSDictionary *> *entries = [self simulatorDyldEntriesInReport:report];
        XCTAssertEqual(entries.count, 1u);
        XCTAssertEqualObjects(entries.firstObject[@"name"], @"/fake/RuntimeRoot/usr/lib/dyld_sim");
    } @finally {
        ksbic_testcode_setAllImageInfos(NULL);
    }
}

- (void)testCompactReportListsTheSimulatorDyldOnlyWhenAFrameIsInIt
{
    ksdl_init();
    kscrashreport_setCompactBinaryImages(true);
    @try {
        uintptr_t inSimulatorDyld = (uintptr_t)ksbic_getSimulatorDyldHeader() + 0x1000;
        NSDictionary *report = [self writeReportWithLiveBinaryImagesAndFrame:inSimulatorDyld];
        XCTAssertEqual([self simulatorDyldEntriesInReport:report].count, 1u);

        report = [self writeReportWithLiveBinaryImagesAndFrame:(uintptr_t)&writeFloatMonitorSection];
        XCTAssertGreaterThan([report[@"binary_images"] count], 0u);
        XCTAssertEqual([self simulatorDyldEntriesInReport:report].count, 0u);
    } @finally {
        kscrashreport_setCompactBinaryImages(false);
    }
}

#endif

@end
