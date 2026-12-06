//
//  KSUnwindTopFrame_Tests.m
//
//  Created by Alexander Cohen on 2026-12-02.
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

// What the unwind cursor emits for the first frames of a stack, by the state the thread was
// in when it stopped. The top of the stack is the one place the registers alone do not say
// where the caller is: a function that has set up its frame keeps its return address at
// [fp + 8] and LR is whatever its last call left there, while a leaf, a function still in
// its prologue, and a PC outside every image all have the return address in LR and the
// caller's frame record in FP.
//
// The cursor's answer is to report both: the PC, then LR, then the return address the top
// frame itself unwinds to unless that is the value LR already gave. So a frame-based function
// that has made a call shows one stale LR frame at index 1, and no state loses a caller.
//
// Two kinds of test, both asserting the whole frame list:
//
// - Synthetic: registers and a hand-built stack, so every state (mid-prologue, at the ret,
//   a PC of zero) is reachable and the expected list is exact.
// - Parked: a real thread stopped inside a fixture function, compared against the frame
//   record chain read straight off its stack. These keep the synthetic layouts honest.

#import <TargetConditionals.h>
#import <XCTest/XCTest.h>
#import <mach-o/compact_unwind_encoding.h>
#import <mach/mach.h>
#import <pthread.h>

#import "KSBinaryImageCache.h"
#import "KSCPU.h"
#import "KSDynamicLinker.h"
#import "KSMachineContext.h"
#import "KSMachineContext_Apple.h"
#import "KSMemory.h"
#import "KSUnwindFixtures.h"
#import "Unwind/KSCompactUnwind.h"
#import "Unwind/KSStackCursor_Unwind.h"

#if KSUNWIND_FIXTURES_AVAILABLE

#define KSTEST_MAX_FRAMES 64

typedef struct {
    uintptr_t pc;
    uintptr_t sp;
    uintptr_t fp;
    uintptr_t lr;
} KSTestRegisters;

static const KSUnwindMethod kAllMethods[] = { KSUnwindMethod_CompactUnwind, KSUnwindMethod_Dwarf,
                                              KSUnwindMethod_FramePointer };
// What the time profiler asks for by default (KSBacktraceUnwindFast).
static const KSUnwindMethod kCompactThenFramePointer[] = { KSUnwindMethod_CompactUnwind, KSUnwindMethod_FramePointer };
// What the deprecated kssc_initWithMachineContext asks for.
static const KSUnwindMethod kFramePointerOnly[] = { KSUnwindMethod_FramePointer };
static const KSUnwindMethod kCompactOnly[] = { KSUnwindMethod_CompactUnwind };

#define METHODS(list) (list), (sizeof(list) / sizeof(*(list)))

// MARK: - Naming frames

/// A fixture address by name, anything else in hex, so a failed comparison reads as a stack.
static NSString *frameName(uintptr_t address)
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    if (address == a->framedStart) return @"framed+start";
    if (address == a->framedAfterPush) return @"framed+pushed";
    if (address == a->framedAfterCall) return @"framed+afterCall";
    if (address == a->framedLoop) return @"framed+loop";
    if (address == a->framedRet) return @"framed+ret";
    if (address == a->freshLoop) return @"fresh+loop";
    if (address == a->leafLoop) return @"leaf+loop";
    if (address == a->leafStackLoop) return @"leafStack+loop";
    if (address == a->dwarfCallReturn) return @"dwarfCall";
    if (address == a->callReturn[0]) return @"callA";
    if (address == a->callReturn[1]) return @"callB";
    if (address == a->callReturn[2]) return @"callC";
    if (address == a->callReturn[3]) return @"callD";
    if (address == a->bareStart) return @"bare+start";
    if (address == a->bareAfterCall) return @"bare+afterCall";
    if (address == a->bareLoop) return @"bare+loop";
    return [NSString stringWithFormat:@"0x%lx", (unsigned long)address];
}

static NSArray<NSString *> *frameNames(const uintptr_t *addresses, size_t count)
{
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        [names addObject:frameName(addresses[i])];
    }
    return names;
}

// MARK: - Walking

typedef struct {
    uintptr_t frames[KSTEST_MAX_FRAMES];
    KSUnwindMethod methods[KSTEST_MAX_FRAMES];
    size_t count;
    bool gaveUp;
} KSTestWalk;

static KSTestWalk walkContext(const KSMachineContext *context, const KSUnwindMethod *methods, size_t methodCount,
                              int maxDepth)
{
    KSTestWalk walk = { .count = 0, .gaveUp = false };
    KSStackCursor cursor;
    kssc_initWithUnwindMethods(&cursor, maxDepth, context, methods, methodCount);
    while (walk.count < KSTEST_MAX_FRAMES && cursor.advanceCursor(&cursor)) {
        walk.methods[walk.count] = kssc_getUnwindMethod(&cursor);
        walk.frames[walk.count++] = cursor.stackEntry.address;
    }
    walk.gaveUp = cursor.state.hasGivenUp;
    return walk;
}

/// A context holding just these registers. The caller frees it: the context carries a
/// 1000-entry thread list, which is kept off the test's stack.
static KSMachineContext *newContext(KSTestRegisters registers)
{
    KSMachineContext *context = calloc(1, sizeof(*context));
    context->task = mach_task_self();
    context->machineContext.__ss.__pc = registers.pc;
    context->machineContext.__ss.__sp = registers.sp;
    context->machineContext.__ss.__fp = registers.fp;
    context->machineContext.__ss.__lr = registers.lr;
    return context;
}

static KSTestWalk walkRegisters(KSTestRegisters registers, const KSUnwindMethod *methods, size_t methodCount,
                                int maxDepth)
{
    KSMachineContext *context = newContext(registers);
    KSTestWalk walk = walkContext(context, methods, methodCount, maxDepth);
    free(context);
    return walk;
}

// MARK: - Parked threads

#if !TARGET_OS_WATCH

typedef struct {
    KSUnwindFixtureGate gate;
    KSUnwindFixtureParkFunction park;
    bool throughDwarfCaller;
} KSParkedThreadPlan;

static volatile int g_parkSink;

// optnone keeps each level a real frame with a real call, whatever the build configuration.
__attribute__((noinline, optnone)) static void parkLevel2(KSParkedThreadPlan *plan)
{
    if (plan->throughDwarfCaller) {
        ksunwind_fixture_dwarf_call(&plan->gate, plan->park);
    } else {
        ksunwind_fixture_call_a(&plan->gate, plan->park);
    }
    g_parkSink++;
}

__attribute__((noinline, optnone)) static void parkLevel1(KSParkedThreadPlan *plan)
{
    parkLevel2(plan);
    g_parkSink++;
}

static void *parkThreadMain(void *arg)
{
    parkLevel1((KSParkedThreadPlan *)arg);
    return NULL;
}

/// The return addresses in the frame record chain starting at `fp`, innermost first, ending
/// with the record whose saved FP is zero. This is the reference the cursor is held to: it
/// uses no unwind info and no LR, only the records a frame-based caller chain leaves behind.
static size_t frameRecordChain(uintptr_t fp, uintptr_t *outAddresses, size_t capacity)
{
    size_t count = 0;
    while (fp != 0 && count < capacity) {
        uintptr_t record[2];
        if (!ksmem_copySafely((const void *)fp, record, sizeof(record))) {
            break;
        }
        outAddresses[count++] = kscpu_normaliseInstructionPointer(record[1]);
        fp = record[0];
    }
    return count;
}

#endif  // !TARGET_OS_WATCH

// MARK: - Tests

@interface KSUnwindTopFrame_Tests : XCTestCase
@end

@implementation KSUnwindTopFrame_Tests {
    // Stands in for a thread's stack. Higher index is higher address, so older frames sit
    // at higher indexes, as on the real thing.
    uintptr_t _stack[32];
}

- (void)setUp
{
    [super setUp];
    ksdl_init();
    memset(_stack, 0, sizeof(_stack));
}

// MARK: Synthetic stack layout
//
// Every synthetic test shares one caller chain, the frames of call_a <- call_b <- call_c,
// with call_d as the outermost caller:
//
//   recA = { recB, callB }   call_a's record: return address into call_b
//   recB = { recC, callC }
//   recC = { 0,    callD }   saved FP of zero marks the end, as _pthread_start's record does
//
// so a function called from call_a must be reported with the callers
// callA, callB, callC, callD, in that order, whatever state it stopped in.

- (uintptr_t)recA
{
    return (uintptr_t)&_stack[20];
}

- (uintptr_t)recB
{
    return (uintptr_t)&_stack[22];
}

- (uintptr_t)recC
{
    return (uintptr_t)&_stack[24];
}

/// The record a frame-based function called from call_a pushes: saved FP is recA, saved LR
/// is the return address into call_a.
- (uintptr_t)recTop
{
    return (uintptr_t)&_stack[18];
}

- (void)layCallerChain
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    _stack[20] = self.recB;
    _stack[21] = a->callReturn[1];
    _stack[22] = self.recC;
    _stack[23] = a->callReturn[2];
    _stack[24] = 0;
    _stack[25] = a->callReturn[3];
}

- (void)layTopRecord
{
    _stack[18] = self.recA;
    _stack[19] = ksunwind_fixture_addresses.callReturn[0];
}

// MARK: Register sets for each top-of-stack state

/// Frameless leaf called from call_a: return address in LR, FP is the caller's.
- (KSTestRegisters)leafOnTop
{
    [self layCallerChain];
    return (KSTestRegisters) { .pc = ksunwind_fixture_addresses.leafLoop,
                               .sp = self.recA,
                               .fp = self.recA,
                               .lr = ksunwind_fixture_addresses.callReturn[0] };
}

/// Frameless leaf with 32 bytes of locals called from call_a. The slot an unwinder would
/// read if it took the return address from the top of the frame holds the marker.
- (KSTestRegisters)leafWithLocalsOnTop
{
    [self layCallerChain];
    _stack[19] = KSUNWIND_FIXTURE_LOCAL_MARKER;
    return (KSTestRegisters) { .pc = ksunwind_fixture_addresses.leafStackLoop,
                               .sp = self.recA - 32,
                               .fp = self.recA,
                               .lr = ksunwind_fixture_addresses.callReturn[0] };
}

/// Frame-based function in its body after it has made a call: LR points back into itself.
- (KSTestRegisters)framedOnTopWithStaleLR
{
    [self layCallerChain];
    [self layTopRecord];
    return (KSTestRegisters) { .pc = ksunwind_fixture_addresses.framedLoop,
                               .sp = self.recTop,
                               .fp = self.recTop,
                               .lr = ksunwind_fixture_addresses.framedAfterCall };
}

/// Frame-based function in its body before any call: LR still equals the saved return address.
- (KSTestRegisters)framedOnTopBeforeAnyCall
{
    [self layCallerChain];
    [self layTopRecord];
    return (KSTestRegisters) { .pc = ksunwind_fixture_addresses.freshLoop,
                               .sp = self.recTop,
                               .fp = self.recTop,
                               .lr = ksunwind_fixture_addresses.callReturn[0] };
}

// MARK: - The fixtures are what the tests assume

- (compact_unwind_encoding_t)encodingAt:(uintptr_t)address
{
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(address, &imageInfo) || !imageInfo.hasCompactUnwind) {
        XCTFail(@"No compact unwind info for %@", frameName(address));
        return 0;
    }
    KSCompactUnwindEntry entry;
    if (!kscu_findEntry(imageInfo.unwindInfo, imageInfo.unwindInfoSize, address, (uintptr_t)imageInfo.header,
                        imageInfo.slide, &entry)) {
        XCTFail(@"No compact unwind entry for %@", frameName(address));
        return 0;
    }
    return entry.encoding;
}

- (void)testFixtureEncodings
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;

    // One encoding covers a frame-based function from its first instruction to its ret:
    // compact unwind has no way to say "the frame is not set up yet".
    const uintptr_t framed[] = { a->framedStart,   a->framedAfterPush, a->framedLoop,    a->framedRet,    a->freshLoop,
                                 a->callReturn[0], a->callReturn[1],   a->callReturn[2], a->callReturn[3] };
    for (size_t i = 0; i < sizeof(framed) / sizeof(*framed); i++) {
        XCTAssertEqual([self encodingAt:framed[i]] & UNWIND_ARM64_MODE_MASK, (uint32_t)UNWIND_ARM64_MODE_FRAME, @"%@",
                       frameName(framed[i]));
    }

    compact_unwind_encoding_t leaf = [self encodingAt:a->leafLoop];
    XCTAssertEqual(leaf & UNWIND_ARM64_MODE_MASK, (uint32_t)UNWIND_ARM64_MODE_FRAMELESS);
    XCTAssertEqual((leaf & UNWIND_ARM64_FRAMELESS_STACK_SIZE_MASK) >> 12, 0u);

    compact_unwind_encoding_t leafStack = [self encodingAt:a->leafStackLoop];
    XCTAssertEqual(leafStack & UNWIND_ARM64_MODE_MASK, (uint32_t)UNWIND_ARM64_MODE_FRAMELESS);
    XCTAssertEqual(((leafStack & UNWIND_ARM64_FRAMELESS_STACK_SIZE_MASK) >> 12) * 16, 32u);

    XCTAssertEqual([self encodingAt:a->dwarfCallReturn] & UNWIND_ARM64_MODE_MASK, (uint32_t)UNWIND_ARM64_MODE_DWARF);

    // No CFI, so no unwind info: the whole function has an encoding of zero.
    const uintptr_t bare[] = { a->bareStart, a->bareAfterCall, a->bareLoop };
    for (size_t i = 0; i < sizeof(bare) / sizeof(*bare); i++) {
        XCTAssertEqual([self encodingAt:bare[i]], 0u, @"%@", frameName(bare[i]));
    }
}

// MARK: - Comparing

- (void)assertWalk:(KSTestWalk)walk isExactly:(NSArray<NSString *> *)expected
{
    XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
}

// MARK: - Synthetic: the return address is in LR

- (void)testLeafOnTopIsExact
{
    KSTestRegisters registers = [self leafOnTop];
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"callA", @"callB", @"callC", @"callD" ]];
    XCTAssertFalse(walk.gaveUp);
}

- (void)testLeafOnTopIsExactWithCompactThenFramePointer
{
    KSTestWalk walk = walkRegisters([self leafOnTop], METHODS(kCompactThenFramePointer), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A frame-pointer walk has no unwind info to say the top function is a leaf. FP is the
/// caller's record, and the return address in it comes after LR.
- (void)testLeafOnTopIsExactWithFramePointerOnly
{
    KSTestWalk walk = walkRegisters([self leafOnTop], METHODS(kFramePointerOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// Compact unwind alone gets from the leaf to its callers.
- (void)testLeafOnTopIsExactWithCompactOnly
{
    KSTestWalk walk = walkRegisters([self leafOnTop], METHODS(kCompactOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The return address of a frameless function is in LR however much stack it uses
/// (compact_unwind_encoding.h: "The return address remains in LR throughout the function").
/// The marker in the frame's top slot must not come out as a frame.
- (void)testLeafWithLocalsOnTopIsExact
{
    KSTestWalk walk = walkRegisters([self leafWithLocalsOnTop], METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leafStack+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A leaf called from the DWARF-only caller. FP is still call_a's record, so the caller has to
/// be unwound with its own unwind info: walking frame records from the leaf would skip the
/// return address the DWARF caller keeps in its saved-LR slot.
- (void)testLeafOnTopOfDwarfCallerIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    uintptr_t dwarfFrame = self.recA - KSUNWIND_FIXTURE_DWARF_FRAME_SIZE;
    *(uintptr_t *)(dwarfFrame + KSUNWIND_FIXTURE_DWARF_LR_OFFSET) = a->callReturn[0];

    KSTestRegisters registers = { .pc = a->leafLoop, .sp = dwarfFrame, .fp = self.recA, .lr = a->dwarfCallReturn };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"dwarfCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// Stopped on the first instruction of a frame-based function (where a stack overflow
/// faults): nothing is pushed yet, LR is the caller and FP is the caller's record. The
/// function's unwind info says frame-based all the same, so what it unwinds is the caller's
/// record, and that return address comes after LR.
- (void)testFramedAtFirstInstructionIsExact
{
    [self layCallerChain];
    KSTestRegisters registers = { .pc = ksunwind_fixture_addresses.framedStart,
                                  .sp = self.recA,
                                  .fp = self.recA,
                                  .lr = ksunwind_fixture_addresses.callReturn[0] };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+start", @"callA", @"callB", @"callC", @"callD" ]];
}

/// Stopped after the frame record is pushed but before x29 points at it.
- (void)testFramedMidPrologueIsExact
{
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = { .pc = ksunwind_fixture_addresses.framedAfterPush,
                                  .sp = self.recTop,
                                  .fp = self.recA,
                                  .lr = ksunwind_fixture_addresses.callReturn[0] };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+pushed", @"callA", @"callB", @"callC", @"callD" ]];
}

/// Stopped on the ret: the frame is popped and x29/x30 are the caller's again.
- (void)testFramedAtRetIsExact
{
    [self layCallerChain];
    KSTestRegisters registers = { .pc = ksunwind_fixture_addresses.framedRet,
                                  .sp = self.recA,
                                  .fp = self.recA,
                                  .lr = ksunwind_fixture_addresses.callReturn[0] };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+ret", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A call through a dangling function pointer: PC is outside every image, LR is the caller,
/// and nothing has touched the stack.
- (void)testPCOutsideEveryImageIsExact
{
    [self layCallerChain];
    KSTestRegisters registers = {
        .pc = (uintptr_t)&_stack[0], .sp = self.recA, .fp = self.recA, .lr = ksunwind_fixture_addresses.callReturn[0]
    };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ frameName(registers.pc), @"callA", @"callB", @"callC", @"callD" ]];
}

/// The same with compact unwind alone: nothing can unwind a PC outside every image, so the
/// walk carries on from LR with the registers as they are.
- (void)testPCOutsideEveryImageIsExactWithCompactOnly
{
    [self layCallerChain];
    KSTestRegisters registers = {
        .pc = (uintptr_t)&_stack[0], .sp = self.recA, .fp = self.recA, .lr = ksunwind_fixture_addresses.callReturn[0]
    };
    KSTestWalk walk = walkRegisters(registers, METHODS(kCompactOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ frameName(registers.pc), @"callA", @"callB", @"callC", @"callD" ]];
}

/// A call through a null function pointer. The zero PC is where the thread stopped and is
/// reported as frame 0; the callers follow.
- (void)testNullPCIsExact
{
    [self layCallerChain];
    KSTestRegisters registers = {
        .pc = 0, .sp = self.recA, .fp = self.recA, .lr = ksunwind_fixture_addresses.callReturn[0]
    };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"0x0", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A null call made by the DWARF-only caller. No code ran at the zero PC, so FP and SP are
/// still that caller's, and its own unwind info is what finds the return address it keeps in
/// its saved-LR slot. The frame record in FP belongs to the frame above it.
- (void)testNullPCUnderDwarfCallerIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    uintptr_t dwarfFrame = self.recA - KSUNWIND_FIXTURE_DWARF_FRAME_SIZE;
    *(uintptr_t *)(dwarfFrame + KSUNWIND_FIXTURE_DWARF_LR_OFFSET) = a->callReturn[0];

    KSTestRegisters registers = { .pc = 0, .sp = dwarfFrame, .fp = self.recA, .lr = a->dwarfCallReturn };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"0x0", @"dwarfCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A null call made by a function that was itself called from the same call site: LR and the
/// return address in the caller's frame record are the same value, and both are frames.
- (void)testNullPCUnderRecursionIsExact
{
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = {
        .pc = 0, .sp = self.recTop, .fp = self.recTop, .lr = ksunwind_fixture_addresses.callReturn[0]
    };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"0x0", @"callA", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A context that was never filled in has no frames, not a single frame at address zero.
- (void)testEmptyContextHasNoFrames
{
    KSTestWalk walk = walkRegisters((KSTestRegisters) { 0 }, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[]];
    XCTAssertFalse(walk.gaveUp);
}

// MARK: - Synthetic: the return address is in the frame record

/// LR and the saved return address are the same value here, and it is reported once.
- (void)testFramedOnTopBeforeAnyCallIsExact
{
    KSTestWalk walk = walkRegisters([self framedOnTopBeforeAnyCall], METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

- (void)testFramedOnTopBeforeAnyCallIsExactWithFramePointerOnly
{
    KSTestWalk walk = walkRegisters([self framedOnTopBeforeAnyCall], METHODS(kFramePointerOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The caller of a frame-based function is at [fp + 8]; LR is left over from the function's
/// own last call. LR is reported (the stale frame at index 1), and then the caller.
- (void)testFramedOnTopWithStaleLRIsExact
{
    KSTestWalk walk = walkRegisters([self framedOnTopWithStaleLR], METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"framed+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The time profiler's default methods.
- (void)testFramedOnTopWithStaleLRIsExactWithCompactThenFramePointer
{
    KSTestWalk walk =
        walkRegisters([self framedOnTopWithStaleLR], METHODS(kCompactThenFramePointer), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"framed+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

- (void)testFramedOnTopWithStaleLRIsExactWithFramePointerOnly
{
    KSTestWalk walk = walkRegisters([self framedOnTopWithStaleLR], METHODS(kFramePointerOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"framed+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The PC and LR frames are read off registers; every frame after them is unwound.
- (void)testUnwindMethodPerFrame
{
    KSTestWalk walk = walkRegisters([self framedOnTopWithStaleLR], METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    XCTAssertEqual(walk.count, 6u);
    XCTAssertEqual(walk.methods[0], KSUnwindMethod_None, @"PC");
    XCTAssertEqual(walk.methods[1], KSUnwindMethod_None, @"LR");
    for (size_t i = 2; i < walk.count; i++) {
        XCTAssertEqual(walk.methods[i], KSUnwindMethod_CompactUnwind, @"frame %zu", i);
    }
}

/// A zero LR is not reported, and the function is unwound from its own frame record.
- (void)testFramedOnTopWithZeroLRIsExact
{
    KSTestRegisters registers = [self framedOnTopWithStaleLR];
    registers.lr = 0;
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// LR can hold anything once a function has saved it. A value inside the null page is not
/// reported and does not end the walk.
- (void)testFramedOnTopWithSmallLRIsExact
{
    KSTestRegisters registers = [self framedOnTopWithStaleLR];
    registers.lr = 0x10;
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The same for a value that is only in the null page once its upper bits are stripped, as
/// every reported address is.
- (void)testFramedOnTopWithSmallLRUnderHighBitsIsExact
{
    KSTestRegisters registers = [self framedOnTopWithStaleLR];
    registers.lr = 0x8000000000000010;
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A caller that only DWARF describes, between a frame-based function and the rest of the
/// chain: its return address comes from the FDE's saved-LR slot, and FP passes through it.
- (void)testFramedOnTopOfDwarfCallerIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    // dwarf_call's 32-byte frame sits directly below call_a's record, with the return
    // address into call_a in its saved-LR slot.
    uintptr_t dwarfFrame = self.recA - KSUNWIND_FIXTURE_DWARF_FRAME_SIZE;
    *(uintptr_t *)(dwarfFrame + KSUNWIND_FIXTURE_DWARF_LR_OFFSET) = a->callReturn[0];
    // The top function's record sits below that. dwarf_call never touched FP, so the FP it
    // saved is still call_a's.
    uintptr_t topRecord = dwarfFrame - 16;
    ((uintptr_t *)topRecord)[0] = self.recA;
    ((uintptr_t *)topRecord)[1] = a->dwarfCallReturn;

    KSTestRegisters registers = { .pc = a->freshLoop, .sp = topRecord, .fp = topRecord, .lr = a->dwarfCallReturn };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"dwarfCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The top frame returns to the address LR already gave, and its saved FP is zero: that was
/// the last frame. The return address is one a walk could carry on from (the DWARF caller
/// needs no FP, and the slot it would read holds a code address), and it must not.
- (void)testTopFrameReturningToLRAtTheEndOfTheStackStops
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    _stack[18] = 0;
    _stack[19] = a->dwarfCallReturn;
    // Where the DWARF caller's saved LR would be if the walk went on: 16 bytes into the frame
    // that starts above the top record.
    _stack[22] = a->callReturn[0];

    KSTestRegisters registers = { .pc = a->freshLoop, .sp = self.recTop, .fp = self.recTop, .lr = a->dwarfCallReturn };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"dwarfCall" ]];
    XCTAssertFalse(walk.gaveUp);
}

// MARK: - Synthetic: no unwind info
//
// A function the linker has no unwind info for (compact encoding 0) is one nothing describes:
// it may keep a frame record or not. Compact unwind cannot unwind it, and the frame-record walk
// does.

/// On top, after it has made a call: LR is stale and its caller is in its frame record.
- (void)testFunctionWithoutUnwindInfoOnTopAfterACallIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = { .pc = a->bareLoop, .sp = self.recTop, .fp = self.recTop, .lr = a->bareAfterCall };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"bare+loop", @"bare+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A trampoline that has moved SP to a stack at a higher address while FP still points into
/// the one it came from. Its frame record chain is intact, and where SP is says nothing
/// about it.
- (void)testFunctionWithoutUnwindInfoOnAnotherStackIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = {
        .pc = a->bareLoop, .sp = (uintptr_t)&_stack[30], .fp = self.recTop, .lr = a->bareAfterCall
    };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"bare+loop", @"bare+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// The same with frame records as the only method.
- (void)testFramedOnAnotherStackIsExactWithFramePointerOnly
{
    KSTestRegisters registers = [self framedOnTopWithStaleLR];
    registers.sp = (uintptr_t)&_stack[30];
    KSTestWalk walk = walkRegisters(registers, METHODS(kFramePointerOnly), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"framed+loop", @"framed+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// On top, before any call: LR and the saved return address are the same value, reported once.
- (void)testFunctionWithoutUnwindInfoOnTopBeforeAnyCallIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = { .pc = a->bareLoop, .sp = self.recTop, .fp = self.recTop, .lr = a->callReturn[0] };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"bare+loop", @"callA", @"callB", @"callC", @"callD" ]];
}

/// On top with nothing pushed, which is every thread waiting in a syscall stub: LR is the
/// caller, and FP is the caller's record.
- (void)testFunctionWithoutUnwindInfoAtFirstInstructionIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    KSTestRegisters registers = { .pc = a->bareStart, .sp = self.recA, .fp = self.recA, .lr = a->callReturn[0] };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"bare+start", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A leaf called from a function without unwind info. LR points into that function, and it is
/// that function's frame record that leads to the rest of the stack.
- (void)testLeafOnTopOfCallerWithoutUnwindInfoIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    [self layTopRecord];
    KSTestRegisters registers = { .pc = a->leafLoop, .sp = self.recTop, .fp = self.recTop, .lr = a->bareAfterCall };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"bare+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// A frame-based function called from a function without unwind info.
- (void)testFramedOnTopOfCallerWithoutUnwindInfoIsExact
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    [self layTopRecord];  // the caller's record
    _stack[16] = self.recTop;
    _stack[17] = a->bareAfterCall;
    uintptr_t record = (uintptr_t)&_stack[16];

    KSTestRegisters registers = { .pc = a->freshLoop, .sp = record, .fp = record, .lr = a->bareAfterCall };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"bare+afterCall", @"callA", @"callB", @"callC", @"callD" ]];
}

/// Where this is wrong. A function without unwind info that has pushed nothing, called from a
/// function that keeps no frame record (the DWARF-only caller): the frame-record walk starts
/// from the record FP points at, which is two callers up, so the return address the DWARF
/// caller keeps in its saved-LR slot (callA) is never read. Telling this apart from a
/// function that has pushed its record takes unwind info the function does not have.
- (void)testFunctionWithoutUnwindInfoUnderDwarfCallerLosesTheNextFrame
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    uintptr_t dwarfFrame = self.recA - KSUNWIND_FIXTURE_DWARF_FRAME_SIZE;
    *(uintptr_t *)(dwarfFrame + KSUNWIND_FIXTURE_DWARF_LR_OFFSET) = a->callReturn[0];

    KSTestRegisters registers = { .pc = a->bareStart, .sp = dwarfFrame, .fp = self.recA, .lr = a->dwarfCallReturn };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"bare+start", @"dwarfCall", @"callB", @"callC", @"callD" ]];
}

// MARK: - Synthetic: below the top frame

/// LR belongs to the top frame only. A return address further down that lands in a function
/// with a frameless encoding (here the leaf, which could never really be a caller) must
/// neither get LR back as its own return address nor end the walk: compact unwind cannot
/// unwind it, and the frame-record walk takes over.
- (void)testFramelessEntryBelowTheTopFallsBackToFrameRecords
{
    const KSUnwindFixtureAddresses *a = &ksunwind_fixture_addresses;
    [self layCallerChain];
    _stack[18] = self.recA;
    _stack[19] = a->leafLoop;

    KSTestRegisters registers = { .pc = a->freshLoop, .sp = self.recTop, .fp = self.recTop, .lr = a->leafLoop };
    KSTestWalk walk = walkRegisters(registers, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
    [self assertWalk:walk isExactly:@[ @"fresh+loop", @"leaf+loop", @"callB", @"callC", @"callD" ]];
}

- (void)testDepthLimitStopsTheWalkAndSaysSo
{
    KSTestWalk walk = walkRegisters([self leafOnTop], METHODS(kAllMethods), 3);
    [self assertWalk:walk isExactly:@[ @"leaf+loop", @"callA", @"callB" ]];
    XCTAssertTrue(walk.gaveUp);
}

/// A reset cursor walks the same stack again, the LR frame included.
- (void)testResetCursorWalksTheSameStackAgain
{
    KSMachineContext *context = newContext([self framedOnTopWithStaleLR]);
    KSStackCursor cursor;
    kssc_initWithUnwindMethods(&cursor, KSTEST_MAX_FRAMES, context, METHODS(kAllMethods));

    NSArray<NSString *> *expected = @[ @"framed+loop", @"framed+afterCall", @"callA", @"callB", @"callC", @"callD" ];
    for (int pass = 0; pass < 2; pass++) {
        NSMutableArray<NSString *> *frames = [NSMutableArray array];
        while (frames.count < KSTEST_MAX_FRAMES && cursor.advanceCursor(&cursor)) {
            [frames addObject:frameName(cursor.stackEntry.address)];
        }
        XCTAssertEqualObjects(frames, expected, @"pass %d", pass);
        cursor.resetCursor(&cursor);
        XCTAssertEqual(cursor.state.currentDepth, 0, @"pass %d", pass);
    }
    free(context);
}

// MARK: - Parked threads

#if !TARGET_OS_WATCH

/// Parks a thread in `park` (under parkLevel1 -> parkLevel2 -> call_a or dwarf_call),
/// suspends it, and hands its machine context to `inspect`.
- (void)withThreadParkedIn:(KSUnwindFixtureParkFunction)park
        throughDwarfCaller:(BOOL)throughDwarfCaller
                   inspect:(void (^)(const KSMachineContext *context))inspect
{
    KSParkedThreadPlan *plan = calloc(1, sizeof(*plan));
    plan->park = park;
    plan->throughDwarfCaller = throughDwarfCaller;

    pthread_t thread;
    if (pthread_create(&thread, NULL, parkThreadMain, plan) != 0) {
        XCTFail(@"Could not start the thread to park");
        free(plan);
        return;
    }
    thread_t machThread = pthread_mach_thread_np(thread);

    // Whatever `inspect` does, an exception included, the thread is resumed, released and
    // joined: a thread left suspended or spinning in its parking loop outlives the test.
    @try {
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
        while (plan->gate.parked == 0 && deadline.timeIntervalSinceNow > 0) {
            usleep(200);
        }
        const int32_t parked = plan->gate.parked;
        XCTAssertEqual(parked, 1, @"The fixture never reached its parking loop");

        if (parked == 1 && thread_suspend(machThread) == KERN_SUCCESS) {
            KSMachineContext *context = calloc(1, sizeof(*context));
            @try {
                if (ksmc_getContextForThread(machThread, context, false)) {
                    inspect(context);
                } else {
                    XCTFail(@"Could not read the parked thread's registers");
                }
            } @finally {
                free(context);
                thread_resume(machThread);
            }
        } else {
            XCTFail(@"Could not suspend the parked thread");
        }
    } @finally {
        plan->gate.release = 1;
        pthread_join(thread, NULL);
        free(plan);
    }
}

/// [pc, extra..., frame record chain from `fp`], as names.
static NSArray<NSString *> *stackFrom(uintptr_t pc, const uintptr_t *extra, size_t extraCount, uintptr_t fp)
{
    uintptr_t frames[KSTEST_MAX_FRAMES];
    size_t count = 0;
    frames[count++] = pc;
    for (size_t i = 0; i < extraCount; i++) {
        frames[count++] = kscpu_normaliseInstructionPointer(extra[i]);
    }
    count += frameRecordChain(fp, frames + count, KSTEST_MAX_FRAMES - count);
    return frameNames(frames, count);
}

/// A leaf's caller is in LR and the rest of the stack is the record chain from FP.
- (void)testThreadParkedInLeafIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_leaf_park
          throughDwarfCaller:NO
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         uintptr_t lr = kscpu_linkRegister(context);
                         XCTAssertEqual(lr, ksunwind_fixture_addresses.callReturn[0]);

                         NSArray<NSString *> *expected = stackFrom(pc, &lr, 1, kscpu_framePointer(context));
                         XCTAssertGreaterThanOrEqual(expected.count, 5u, @"pc, callA, parkLevel2, parkLevel1, main");
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

- (void)testThreadParkedInLeafWithLocalsIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_leaf_stack_park
          throughDwarfCaller:NO
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         uintptr_t lr = kscpu_linkRegister(context);
                         XCTAssertEqual(lr, ksunwind_fixture_addresses.callReturn[0]);

                         NSArray<NSString *> *expected = stackFrom(pc, &lr, 1, kscpu_framePointer(context));
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

/// A frame-based function's whole stack, itself included, is the record chain from FP.
- (void)testThreadParkedInFramedFunctionBeforeAnyCallIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_framed_fresh_park
          throughDwarfCaller:NO
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         XCTAssertEqual(kscpu_linkRegister(context), ksunwind_fixture_addresses.callReturn[0]);

                         NSArray<NSString *> *expected = stackFrom(pc, NULL, 0, kscpu_framePointer(context));
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

/// The frame-based function reached through the DWARF-only caller: the record chain from FP
/// skips that caller's return address (it keeps no record), which sits in its saved-LR slot
/// just above the top function's record.
- (void)testThreadParkedInFramedFunctionUnderDwarfCallerIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_framed_fresh_park
          throughDwarfCaller:YES
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         uintptr_t fp = kscpu_framePointer(context);
                         uintptr_t record[2];
                         XCTAssertTrue(ksmem_copySafely((const void *)fp, record, sizeof(record)));
                         XCTAssertEqual(record[1], ksunwind_fixture_addresses.dwarfCallReturn);
                         uintptr_t dwarfSavedLR = 0;
                         XCTAssertTrue(ksmem_copySafely((const void *)(fp + 16 + KSUNWIND_FIXTURE_DWARF_LR_OFFSET),
                                                        &dwarfSavedLR, sizeof(dwarfSavedLR)));

                         const uintptr_t throughDwarf[] = { record[1], dwarfSavedLR };
                         NSArray<NSString *> *expected = stackFrom(pc, throughDwarf, 2, record[0]);
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

/// A real thread parked in a frame-based function that has already made a call. The stale LR
/// is reported, then the whole record chain, the caller first.
- (void)testThreadParkedInFramedFunctionAfterACallIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_framed_park
          throughDwarfCaller:NO
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         uintptr_t lr = kscpu_linkRegister(context);
                         XCTAssertEqual(lr, ksunwind_fixture_addresses.framedAfterCall, @"LR should be stale");

                         NSArray<NSString *> *expected = stackFrom(pc, &lr, 1, kscpu_framePointer(context));
                         XCTAssertGreaterThanOrEqual(expected.count, 3u);
                         if (expected.count >= 3) {
                             XCTAssertEqualObjects(expected[2], @"callA");
                         }
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

/// The same in a function with no unwind info: nothing describes it, and its frame record is
/// what unwinds it. The stale LR is reported, then the whole record chain, the caller first.
- (void)testThreadParkedInFunctionWithoutUnwindInfoIsExact
{
    [self withThreadParkedIn:ksunwind_fixture_bare_park
          throughDwarfCaller:NO
                     inspect:^(const KSMachineContext *context) {
                         uintptr_t pc = kscpu_instructionAddress(context);
                         uintptr_t lr = kscpu_linkRegister(context);
                         XCTAssertEqual(lr, ksunwind_fixture_addresses.bareAfterCall, @"LR should be stale");

                         NSArray<NSString *> *expected = stackFrom(pc, &lr, 1, kscpu_framePointer(context));
                         XCTAssertGreaterThanOrEqual(expected.count, 3u);
                         if (expected.count >= 3) {
                             XCTAssertEqualObjects(expected[2], @"callA");
                         }
                         KSTestWalk walk = walkContext(context, METHODS(kAllMethods), KSTEST_MAX_FRAMES);
                         XCTAssertEqualObjects(frameNames(walk.frames, walk.count), expected);
                     }];
}

#endif  // !TARGET_OS_WATCH

@end

#endif  // KSUNWIND_FIXTURES_AVAILABLE
