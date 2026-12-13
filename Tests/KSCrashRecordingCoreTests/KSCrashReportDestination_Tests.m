//
//  KSCrashReportDestination_Tests.m
//
//  Created by Alexander Cohen on 2026-11-30.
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

#import "KSCrashReportDestination.h"

@interface KSCrashReportDestination_Tests : FileBasedTestCase
@end

@implementation KSCrashReportDestination_Tests

- (void)testMemoryDestinationCollectsEveryWriteInOrder
{
    KSCrashReportMemory memory = { 0 };
    KSCrashReportDestination destination = kscrd_memoryDestination(&memory);

    XCTAssertTrue(destination.open(destination.context));
    XCTAssertTrue(destination.write("{\"a\":", 5, destination.context));
    XCTAssertTrue(destination.flush(destination.context));
    XCTAssertTrue(destination.write("1}", 2, destination.context));
    destination.close(destination.context);

    XCTAssertFalse(memory.failed);
    NSData *collected = [NSData dataWithBytes:memory.bytes length:memory.length];
    XCTAssertEqualObjects(collected, [@"{\"a\":1}" dataUsingEncoding:NSUTF8StringEncoding]);
    free(memory.bytes);
}

- (void)testMemoryDestinationGrowsPastItsFirstAllocation
{
    KSCrashReportMemory memory = { 0 };
    KSCrashReportDestination destination = kscrd_memoryDestination(&memory);

    NSMutableData *expected = [NSMutableData data];
    char chunk[1000];
    for (int i = 0; i < 100; i++) {
        memset(chunk, 'a' + (i % 26), sizeof(chunk));
        XCTAssertTrue(destination.write(chunk, (int)sizeof(chunk), destination.context));
        [expected appendBytes:chunk length:sizeof(chunk)];
    }
    destination.close(destination.context);

    XCTAssertFalse(memory.failed);
    XCTAssertEqual(memory.length, (size_t)100000);
    XCTAssertGreaterThanOrEqual(memory.capacity, memory.length);
    XCTAssertEqualObjects([NSData dataWithBytes:memory.bytes length:memory.length], expected);
    free(memory.bytes);
}

- (void)testMemoryDestinationRefusesANegativeLength
{
    KSCrashReportMemory memory = { 0 };
    KSCrashReportDestination destination = kscrd_memoryDestination(&memory);

    XCTAssertFalse(destination.write("x", -1, destination.context));
    XCTAssertEqual(memory.length, (size_t)0);
    free(memory.bytes);
}

- (void)testAFailedMemoryDestinationTakesNothingMore
{
    KSCrashReportMemory memory = { .failed = true };
    KSCrashReportDestination destination = kscrd_memoryDestination(&memory);

    XCTAssertFalse(destination.open(destination.context));
    XCTAssertFalse(destination.write("x", 1, destination.context));
    XCTAssertFalse(destination.flush(destination.context));
    XCTAssertEqual(memory.length, (size_t)0);
}

- (void)testFileDestinationWritesTheFile
{
    NSString *path = [self.tempPath stringByAppendingPathComponent:@"report.json"];
    KSCrashReportFile file = { .path = path.UTF8String };
    KSCrashReportDestination destination = kscrd_fileDestination(&file);

    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:path], @"nothing exists before open");
    XCTAssertTrue(destination.open(destination.context));
    XCTAssertTrue(file.created);

    XCTAssertTrue(destination.write("{\"a\":", 5, destination.context));
    XCTAssertTrue(destination.flush(destination.context));
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil],
                          @"{\"a\":", @"a flush puts the bytes so far in the file");

    // Longer than the file's own buffer.
    NSString *longValue = [@"" stringByPaddingToLength:5000 withString:@"x" startingAtIndex:0];
    NSString *rest = [NSString stringWithFormat:@"\"%@\"}", longValue];
    XCTAssertTrue(destination.write(rest.UTF8String, (int)rest.length, destination.context));
    destination.close(destination.context);

    NSString *expected = [@"{\"a\":" stringByAppendingString:rest];
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil], expected);
}

- (void)testFileDestinationThatCannotCreateItsFileDoesNotOpen
{
    NSString *path =
        [[self.tempPath stringByAppendingPathComponent:@"missing"] stringByAppendingPathComponent:@"r.json"];
    KSCrashReportFile file = { .path = path.UTF8String };
    KSCrashReportDestination destination = kscrd_fileDestination(&file);

    XCTAssertFalse(destination.open(destination.context));
    XCTAssertFalse(file.created);
    destination.close(destination.context);
}

- (void)testFileDestinationWithoutAPathDoesNotOpen
{
    KSCrashReportFile file = { 0 };
    KSCrashReportDestination destination = kscrd_fileDestination(&file);

    XCTAssertFalse(destination.open(destination.context));
    XCTAssertFalse(file.created);
}

@end
