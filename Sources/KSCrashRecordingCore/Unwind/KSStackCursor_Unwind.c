//
// KSStackCursor_Unwind.c
//
// Created by Alexander Cohen on 2025-01-16.
//
// Copyright (c) 2012 Karl Stenerud. All rights reserved.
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

#include "Unwind/KSStackCursor_Unwind.h"

#include <mach/vm_param.h>

#include "KSBinaryImageCache.h"
#include "KSCPU.h"
#include "KSMemory.h"
#include "Unwind/KSCompactUnwind.h"
#include "Unwind/KSDwarfUnwind.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

// MARK: - Address Validation

/**
 * Check if an address is valid for use as a code address.
 *
 * Addresses in or near the NULL page are invalid. We use > PAGE_SIZE (rather than >=)
 * to be conservative and reject the page boundary itself, since the minimum valid
 * text address on iOS/macOS is far above PAGE_SIZE.
 * This catches:
 * - NULL pointers
 * - Uninitialized LR values
 * - Corrupted return addresses at thread boundaries (thread_start, _pthread_start)
 *
 * This approach is used by PLCrashReporter and prevents spurious frames
 * at the bottom of the stack.
 *
 * The address is judged as it would be reported, with its upper bits stripped: a raw value
 * can be far above the NULL page and still name an address inside it.
 */
static inline bool isValidCodeAddress(uintptr_t address)
{
    return kscpu_normaliseInstructionPointer(address) > PAGE_SIZE;
}

// MARK: - Types

/** Represents a frame entry for frame pointer walking (fallback). */
typedef struct FrameEntry {
    struct FrameEntry *previous;
    uintptr_t return_address;
} FrameEntry;

// Note: KSUnwindMethod enum is defined in the header file

/** Maximum number of unwind methods (CompactUnwind, Dwarf, FramePointer). */
#define KSUNWIND_MAX_METHODS 3

/** How far the cursor is through the frame at the top of the stack. ARM only: the steps exist
 *  because of the link register (see advanceCursor). */
typedef enum {
    KSTopFrame_ReportLR,  // PC reported; LR comes next
    KSTopFrame_Unwind,    // LR dealt with; the frame itself is still to be unwound
    KSTopFrame_Done,
} KSTopFrameStep;

/** Internal context for the unwind cursor. */
typedef struct {
    const struct KSMachineContext *machineContext;
    int maxStackDepth;

    // Current register state (updated as we unwind)
    uintptr_t pc;      // Program counter / instruction pointer
    uintptr_t sp;      // Stack pointer
    uintptr_t fp;      // Frame pointer
    uintptr_t lr;      // Link register (ARM only)
    uintptr_t prevSP;  // Previous stack pointer (for progress detection)

    // State tracking
    bool isFirstFrame;
    KSTopFrameStep topFrame;
    bool reachedEndOfStack;     // Set when FP becomes 0 (thread entry point reached)
    bool framePointerRestored;  // True if last unwind restored FP from stack
    KSUnwindMethod lastMethod;

    // Method selection - try methods in order until one succeeds (0 = end)
    KSUnwindMethod methods[KSUNWIND_MAX_METHODS];

    // Frame pointer fallback state
    FrameEntry currentFrame;
} UnwindCursorContext;

// MARK: - Architecture-Specific Helpers

#if defined(__arm64__)

static bool tryCompactUnwindForPC(uintptr_t pc, uintptr_t sp, uintptr_t fp, uintptr_t lr, KSCompactUnwindResult *result)
{
    // Find unwind info for this PC
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(pc, &imageInfo) || !imageInfo.hasCompactUnwind) {
        KSLOG_TRACE("No compact unwind info for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    // Find the compact unwind entry for this function
    KSCompactUnwindEntry entry;
    uintptr_t imageBase = (uintptr_t)imageInfo.header;
    if (!kscu_findEntry(imageInfo.unwindInfo, imageInfo.unwindInfoSize, pc, imageBase, imageInfo.slide, &entry)) {
        KSLOG_TRACE("No compact unwind entry for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    // Check if this encoding requires DWARF
    if (kscu_encodingRequiresDwarf(entry.encoding)) {
        KSLOG_TRACE("Encoding 0x%x requires DWARF for PC 0x%lx", entry.encoding, (unsigned long)pc);
        return false;
    }

    // Decode the compact unwind encoding
    return kscu_arm64_decode(entry.encoding, pc, sp, fp, lr, result);
}

#elif defined(__x86_64__)

static bool tryCompactUnwindForPC(uintptr_t pc, uintptr_t sp, uintptr_t fp, uintptr_t lr __attribute__((unused)),
                                  KSCompactUnwindResult *result)
{
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(pc, &imageInfo) || !imageInfo.hasCompactUnwind) {
        KSLOG_TRACE("No compact unwind info for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    KSCompactUnwindEntry entry;
    uintptr_t imageBase = (uintptr_t)imageInfo.header;
    if (!kscu_findEntry(imageInfo.unwindInfo, imageInfo.unwindInfoSize, pc, imageBase, imageInfo.slide, &entry)) {
        KSLOG_TRACE("No compact unwind entry for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    if (kscu_encodingRequiresDwarf(entry.encoding)) {
        KSLOG_TRACE("Encoding 0x%x requires DWARF for PC 0x%lx", entry.encoding, (unsigned long)pc);
        return false;
    }

    return kscu_x86_64_decode(entry.encoding, pc, sp, fp, result);
}

#elif defined(__arm__)

static bool tryCompactUnwindForPC(uintptr_t pc, uintptr_t sp, uintptr_t fp, uintptr_t lr, KSCompactUnwindResult *result)
{
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(pc, &imageInfo) || !imageInfo.hasCompactUnwind) {
        KSLOG_TRACE("No compact unwind info for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    KSCompactUnwindEntry entry;
    uintptr_t imageBase = (uintptr_t)imageInfo.header;
    if (!kscu_findEntry(imageInfo.unwindInfo, imageInfo.unwindInfoSize, pc, imageBase, imageInfo.slide, &entry)) {
        KSLOG_TRACE("No compact unwind entry for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    if (kscu_encodingRequiresDwarf(entry.encoding)) {
        KSLOG_TRACE("Encoding 0x%x requires DWARF for PC 0x%lx", entry.encoding, (unsigned long)pc);
        return false;
    }

    return kscu_arm_decode(entry.encoding, pc, sp, fp, lr, result);
}

#elif defined(__i386__)

static bool tryCompactUnwindForPC(uintptr_t pc, uintptr_t sp, uintptr_t fp, uintptr_t lr __attribute__((unused)),
                                  KSCompactUnwindResult *result)
{
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(pc, &imageInfo) || !imageInfo.hasCompactUnwind) {
        KSLOG_TRACE("No compact unwind info for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    KSCompactUnwindEntry entry;
    uintptr_t imageBase = (uintptr_t)imageInfo.header;
    if (!kscu_findEntry(imageInfo.unwindInfo, imageInfo.unwindInfoSize, pc, imageBase, imageInfo.slide, &entry)) {
        KSLOG_TRACE("No compact unwind entry for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    if (kscu_encodingRequiresDwarf(entry.encoding)) {
        KSLOG_TRACE("Encoding 0x%x requires DWARF for PC 0x%lx", entry.encoding, (unsigned long)pc);
        return false;
    }

    return kscu_x86_decode(entry.encoding, pc, sp, fp, result);
}

#else
// Unsupported architecture - compact unwind always fails
static bool tryCompactUnwindForPC(uintptr_t pc __attribute__((unused)), uintptr_t sp __attribute__((unused)),
                                  uintptr_t fp __attribute__((unused)), uintptr_t lr __attribute__((unused)),
                                  KSCompactUnwindResult *result __attribute__((unused)))
{
    return false;
}
#endif

// MARK: - DWARF Unwinding

static bool tryDwarfUnwindForPC(uintptr_t pc, uintptr_t sp, uintptr_t fp, uintptr_t lr, KSCompactUnwindResult *result)
{
    // Find unwind info for this PC
    KSBinaryImageUnwindInfo imageInfo;
    if (!ksbic_getUnwindInfoForAddress(pc, &imageInfo) || !imageInfo.hasEhFrame) {
        KSLOG_TRACE("No DWARF eh_frame info for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    // Try DWARF unwinding
    KSDwarfUnwindResult dwarfResult;
    uintptr_t imageBase = (uintptr_t)imageInfo.header;
    if (!ksdwarf_unwind(imageInfo.ehFrame, imageInfo.ehFrameSize, pc, sp, fp, lr, imageBase, &dwarfResult)) {
        KSLOG_TRACE("DWARF unwind failed for PC 0x%lx", (unsigned long)pc);
        return false;
    }

    if (!dwarfResult.valid) {
        return false;
    }

    // Copy results to compact unwind result format
    result->valid = true;
    result->framePointerRestored = dwarfResult.framePointerRestored;
    result->returnAddress = dwarfResult.returnAddress;
    result->stackPointer = dwarfResult.stackPointer;
    result->framePointer = dwarfResult.framePointer;
    result->savedRegisterMask = 0;

    KSLOG_TRACE("DWARF unwind succeeded: returnAddr=0x%lx", (unsigned long)result->returnAddress);
    return true;
}

// MARK: - Frame Pointer Fallback

static bool tryFramePointerUnwind(UnwindCursorContext *ctx, uintptr_t *outReturnAddress)
{
    if (ctx->fp == 0) {
        return false;
    }

    // Read the frame entry at FP
    FrameEntry frame;
    if (!ksmem_copySafely((const void *)ctx->fp, &frame, sizeof(frame))) {
        KSLOG_TRACE("Failed to read frame at FP 0x%lx", (unsigned long)ctx->fp);
        return false;
    }

    // Only check return_address - a NULL previous just means end of chain.
    // A NULL return_address means we can't continue (invalid frame).
    if (frame.return_address == 0) {
        KSLOG_TRACE("Frame at FP 0x%lx has NULL return address", (unsigned long)ctx->fp);
        return false;
    }

    // Validate stack direction: On all Apple platforms, the stack grows downward,
    // so older frames (callers) are at higher addresses. When unwinding, the new FP
    // should be greater than the current FP. If it's less than or equal, we've hit
    // corruption or an invalid frame chain.
    uintptr_t newFP = (uintptr_t)frame.previous;
    if (newFP != 0 && newFP <= ctx->fp) {
        KSLOG_TRACE("Stack direction violation: new FP 0x%lx <= current FP 0x%lx", (unsigned long)newFP,
                    (unsigned long)ctx->fp);
        return false;
    }

    *outReturnAddress = frame.return_address;
    ctx->currentFrame = frame;

    // Calculate SP from current FP BEFORE updating it
    // On x86/x86_64, SP = FP + 16 (after the saved FP and return address)
    // On ARM64, similar layout
#if defined(__x86_64__) || defined(__arm64__)
    ctx->sp = ctx->fp + 16;
#elif defined(__i386__) || defined(__arm__)
    ctx->sp = ctx->fp + 8;
#endif

    // Update FP for next iteration (AFTER calculating SP)
    ctx->fp = newFP;

    return true;
}

// MARK: - Cursor Implementation

/**
 * Compute the PC to use for unwind info lookup.
 *
 * Return addresses point to the instruction AFTER the call instruction.
 * To look up unwind info for the function containing the call, we need
 * to subtract 1 from the return address. This prevents spurious frames
 * at function boundaries (e.g., _pthread_start -> thread_start).
 *
 * This technique is used by Firebase/Crashlytics (FIRCLSUnwind.c:156-180).
 *
 * @param pc The program counter value
 * @param isReturnAddress Whether this PC is a return address (vs. current instruction pointer)
 * @return The PC value to use for unwind info lookup
 */
static inline uintptr_t lookupPCForUnwind(uintptr_t pc, bool isReturnAddress)
{
    if (isReturnAddress && pc > 0) {
        return pc - 1;
    }
    return pc;
}

/** Try to unwind one frame using a specific method. Updates ctx state on success.
 *  @param isReturnAddress If true, ctx->pc is a return address and should be adjusted for lookup.
 */
static bool tryUnwindWithMethod(UnwindCursorContext *ctx, KSUnwindMethod method, uintptr_t *outAddress,
                                bool isReturnAddress)
{
    KSCompactUnwindResult result;
    // Normalize the PC to strip PAC bits (arm64e) before looking up unwind info.
    // Return addresses read from stack memory contain PAC signatures, but unwind
    // tables store canonical (unsigned) addresses.
    uintptr_t lookupPC = kscpu_normaliseInstructionPointer(lookupPCForUnwind(ctx->pc, isReturnAddress));

    switch (method) {
        case KSUnwindMethod_CompactUnwind:
            if (tryCompactUnwindForPC(lookupPC, ctx->sp, ctx->fp, ctx->lr, &result) && result.valid) {
                *outAddress = result.returnAddress;
                ctx->sp = result.stackPointer;
                ctx->fp = result.framePointer;
                ctx->framePointerRestored = result.framePointerRestored;
                ctx->pc = result.returnAddress;
                ctx->lastMethod = KSUnwindMethod_CompactUnwind;
                KSLOG_TRACE("Compact unwind succeeded: returnAddr=0x%lx", (unsigned long)*outAddress);
                return true;
            }
            break;

        case KSUnwindMethod_Dwarf:
            if (tryDwarfUnwindForPC(lookupPC, ctx->sp, ctx->fp, ctx->lr, &result) && result.valid) {
                *outAddress = result.returnAddress;
                ctx->sp = result.stackPointer;
                ctx->fp = result.framePointer;
                ctx->framePointerRestored = result.framePointerRestored;
                ctx->pc = result.returnAddress;
                ctx->lastMethod = KSUnwindMethod_Dwarf;
                KSLOG_TRACE("DWARF unwind succeeded: returnAddr=0x%lx", (unsigned long)*outAddress);
                return true;
            }
            break;

        case KSUnwindMethod_FramePointer:
            if (tryFramePointerUnwind(ctx, outAddress)) {
                ctx->pc = *outAddress;
                ctx->framePointerRestored = true;  // Frame pointer walking always restores FP
                ctx->lastMethod = KSUnwindMethod_FramePointer;
                KSLOG_TRACE("Frame pointer unwind succeeded: returnAddr=0x%lx", (unsigned long)*outAddress);
                return true;
            }
            break;

        default:
            break;
    }
    return false;
}

/**
 * Unwind one frame with the first method that can, noting whether it was the last one.
 *
 * @param ctx The cursor context. Its registers become the caller's on success.
 * @param pcIsReturnAddress True if ctx->pc is a return address, which is looked up one byte
 *        back so it falls inside the function that made the call. False for a PC that is
 *        where the thread stopped.
 * @param outAddress Receives the return address of the frame that was unwound.
 * @return True if a method unwound the frame.
 */
static bool unwindOneFrame(UnwindCursorContext *ctx, bool pcIsReturnAddress, uintptr_t *outAddress)
{
    for (int i = 0; i < KSUNWIND_MAX_METHODS && ctx->methods[i] != KSUnwindMethod_None; i++) {
        if (!tryUnwindWithMethod(ctx, ctx->methods[i], outAddress, pcIsReturnAddress)) {
            continue;
        }

        // Check if we've reached end of frame chain.
        // At thread entry points (thread_start, _pthread_start), FP is typically 0.
        // If FP is 0 after unwinding, we've reached the bottom of the stack.
        // Accept this frame but mark that we should stop on the next iteration.
        // IMPORTANT: Only treat FP==0 as end-of-stack if FP was actually restored
        // from unwind info. Frameless functions (compact unwind frameless mode,
        // or DWARF CFI without FP rule) pass FP through unchanged.
        if (ctx->fp == 0 && ctx->framePointerRestored) {
            KSLOG_TRACE("FP is 0 after unwind (restored from stack) - marking end of stack");
            ctx->reachedEndOfStack = true;
        }

        // Secondary stop condition: SP must progress (increase) when unwinding.
        // On stack-grows-down architectures, older frames are at higher addresses.
        // If SP doesn't increase, we're stuck or walking into garbage.
        //
        // IMPORTANT: Only apply this check for frame pointer walking, where SP non-progress
        // is genuinely suspicious. For compact unwind and DWARF, the unwind info explicitly
        // tells us the new SP, and SP == prevSP can be legitimate in scenarios like:
        // - Stack switching (signal handlers on alternate stacks)
        // - Trampoline frames that don't modify the stack
        // - DWARF CFI where CFA equals the current SP
        // Trusting the unwind info avoids truncating valid stack traces.
        if (ctx->lastMethod == KSUnwindMethod_FramePointer && ctx->sp != 0 && ctx->sp <= ctx->prevSP) {
            KSLOG_TRACE("SP not progressing during FP walk (0x%lx <= 0x%lx) - marking end of stack",
                        (unsigned long)ctx->sp, (unsigned long)ctx->prevSP);
            ctx->reachedEndOfStack = true;
        }
        ctx->prevSP = ctx->sp;
        return true;
    }
    return false;
}

static void reportFrame(KSStackCursor *cursor, uintptr_t address)
{
    cursor->stackEntry.address = kscpu_normaliseInstructionPointer(address);
    cursor->state.currentDepth++;
    if (cursor->state.currentDepth >= KSSC_STACK_OVERFLOW_THRESHOLD) {
        cursor->state.stackOverflow = true;
    }
}

static bool advanceCursor(KSStackCursor *cursor)
{
    UnwindCursorContext *ctx = (UnwindCursorContext *)cursor->context;
    uintptr_t nextAddress = 0;

    if (cursor->state.currentDepth >= ctx->maxStackDepth) {
        cursor->state.hasGivenUp = true;
        return false;
    }

    // If we've already reached the end of the stack (FP became 0), stop.
    // This prevents spurious frames after thread entry points (thread_start, _pthread_start).
    if (ctx->reachedEndOfStack) {
        KSLOG_TRACE("Stopping unwind - already reached end of stack (FP was 0)");
        return false;
    }

    // First frame: return the current instruction pointer
    if (ctx->isFirstFrame) {
        ctx->isFirstFrame = false;
        ctx->pc = kscpu_instructionAddress(ctx->machineContext);
        ctx->sp = kscpu_stackPointer(ctx->machineContext);
        ctx->fp = kscpu_framePointer(ctx->machineContext);
        ctx->lr = kscpu_linkRegister(ctx->machineContext);
        // prevSP stays zero, so the first frame-record step is not held to the SP the thread
        // stopped with: a trampoline that has switched stacks has SP on one stack and its
        // frame records on another.

#if defined(__arm64__) || defined(__arm__)
        // A context that was never filled in (the thread's state could not be read) has no frames.
        if (ctx->pc == 0 && ctx->lr == 0 && ctx->fp == 0) {
            return false;
        }

        // LR is only of use as a code address. Once a function has saved it, it is a scratch
        // register and can hold anything; a value in the NULL page is dropped here so it is
        // neither reported as a frame nor handed to a decoder as a return address.
        if (!isValidCodeAddress(ctx->lr)) {
            ctx->lr = 0;
        }

        // The PC is where the thread stopped, not something worked out by unwinding, so it is
        // reported whatever it is. A call through a null or dangling function pointer leaves it
        // at zero or outside every image, and the caller chain is still there to walk.
        reportFrame(cursor, ctx->pc);
        return true;
#else
        if (ctx->pc == 0) {
            return false;
        }

        nextAddress = ctx->pc;
        goto successfulExit;
#endif
    }

#if defined(__arm64__) || defined(__arm__)
    // The frame at the top of the stack. Where its caller is depends on a state the registers do
    // not spell out. A function that has set up its frame keeps its return address in its frame
    // record, and LR is whatever its last call left there. A leaf, a function still in its
    // prologue or already through its epilogue, and a PC outside every image all have the return
    // address in LR and the caller's frame record in FP. Unwind info gives a function one shape,
    // prologue and epilogue included, so it cannot tell these apart either.
    //
    // So both candidates are reported, LR first and then the return address the frame itself
    // unwinds to. When LR is stale that is a frame too many, which is the price of not losing
    // the caller in the states where LR is the only place it is.
    if (ctx->topFrame == KSTopFrame_ReportLR) {
        ctx->topFrame = KSTopFrame_Unwind;
        if (ctx->lr != 0) {
            // Read off a register, not unwound.
            ctx->lastMethod = KSUnwindMethod_None;
            nextAddress = ctx->lr;
            goto successfulExit;
        }
    }

    if (ctx->topFrame == KSTopFrame_Unwind) {
        ctx->topFrame = KSTopFrame_Done;

        // No code runs at a PC in the NULL page (a call through a null pointer), so there is no
        // frame there to unwind. The frame record in FP is the caller's, or an older one when the
        // caller keeps none, and only the caller's own unwind info can say which.
        const bool hasFrame = ctx->lr == 0 || isValidCodeAddress(ctx->pc);

        // LR is the top frame's to unwind with (a frameless function returns through it) and no
        // other frame's. Left in place, any frame further down whose unwind info says frameless
        // would hand it back as its own return address.
        const uintptr_t reportedLR = ctx->lr;
        const bool unwound = hasFrame && unwindOneFrame(ctx, false /* pcIsReturnAddress */, &nextAddress);
        ctx->lr = 0;

        if (!unwound) {
            if (reportedLR == 0) {
                return false;
            }
            // The top frame has nothing to unwind: no code ran there, or nothing describes it and
            // it has no frame record to follow. The registers are still the caller's, and LR is
            // where the caller resumes.
            ctx->pc = reportedLR;
        } else if (reportedLR == 0 ||
                   kscpu_normaliseInstructionPointer(nextAddress) != kscpu_normaliseInstructionPointer(reportedLR)) {
            goto successfulExit;
        } else if (ctx->reachedEndOfStack) {
            // The top frame returns to the address LR already reported, and that was the last frame.
            return false;
        }
        // Otherwise the top frame returns to the address LR already reported: LR was not stale,
        // the registers are now that caller's, and the walk carries on from there.
    }
#endif

    // ctx->pc is a return address at this point, so use PC-1 for unwind info lookup.
    if (!unwindOneFrame(ctx, true /* pcIsReturnAddress */, &nextAddress)) {
        // All methods exhausted
        return false;
    }

successfulExit:
    // Final validation: reject addresses in the NULL page.
    // This catches corrupted return addresses and prevents spurious frames
    // at thread boundaries (thread_start, _pthread_start, etc.).
    if (!isValidCodeAddress(nextAddress)) {
        KSLOG_TRACE("Address 0x%lx is in NULL page - terminating unwind", (unsigned long)nextAddress);
        return false;
    }

    reportFrame(cursor, nextAddress);
    return true;
}

static void resetCursor(KSStackCursor *cursor)
{
    kssc_resetCursor(cursor);
    UnwindCursorContext *ctx = (UnwindCursorContext *)cursor->context;

    ctx->pc = 0;
    ctx->sp = 0;
    ctx->fp = 0;
    ctx->lr = 0;
    ctx->prevSP = 0;
    ctx->isFirstFrame = true;
    ctx->topFrame = KSTopFrame_ReportLR;
    ctx->reachedEndOfStack = false;
    ctx->framePointerRestored = false;
    ctx->lastMethod = KSUnwindMethod_None;
    // Note: methods[] is preserved across reset
    ctx->currentFrame.previous = NULL;
    ctx->currentFrame.return_address = 0;
}

// MARK: - Public API

void kssc_initWithUnwindMethods(KSStackCursor *cursor, int maxStackDepth, const struct KSMachineContext *machineContext,
                                const KSUnwindMethod *methods, size_t methodCount)
{
    kssc_initCursor(cursor, resetCursor, advanceCursor);

    UnwindCursorContext *ctx = (UnwindCursorContext *)cursor->context;
    ctx->machineContext = machineContext;
    ctx->maxStackDepth = maxStackDepth;
    ctx->pc = 0;
    ctx->sp = 0;
    ctx->fp = 0;
    ctx->lr = 0;
    ctx->prevSP = 0;
    ctx->isFirstFrame = true;
    ctx->topFrame = KSTopFrame_ReportLR;
    ctx->reachedEndOfStack = false;
    ctx->framePointerRestored = false;
    ctx->lastMethod = KSUnwindMethod_None;
    ctx->currentFrame.previous = NULL;
    ctx->currentFrame.return_address = 0;

    memset(ctx->methods, 0, sizeof(ctx->methods));
    if (methods != NULL && methodCount > 0) {
        size_t count = methodCount > KSUNWIND_MAX_METHODS ? KSUNWIND_MAX_METHODS : methodCount;
        memcpy(ctx->methods, methods, count * sizeof(KSUnwindMethod));
    }
}

void kssc_initWithUnwind(KSStackCursor *cursor, int maxStackDepth, const struct KSMachineContext *machineContext)
{
    kssc_initWithUnwindMethods(
        cursor, maxStackDepth, machineContext,
        (KSUnwindMethod[]) { KSUnwindMethod_CompactUnwind, KSUnwindMethod_Dwarf, KSUnwindMethod_FramePointer }, 3);
}

const char *kssc_unwindMethodName(KSUnwindMethod method)
{
    switch (method) {
        case KSUnwindMethod_None:
            return "none";
        case KSUnwindMethod_CompactUnwind:
            return "compact_unwind";
        case KSUnwindMethod_Dwarf:
            return "dwarf";
        case KSUnwindMethod_FramePointer:
            return "frame_pointer";
        default:
            return "unknown";
    }
}

KSUnwindMethod kssc_getUnwindMethod(const KSStackCursor *cursor)
{
    if (cursor == NULL) {
        return KSUnwindMethod_None;
    }

    // The context must be an UnwindCursorContext.
    // Verify this by checking if the advanceCursor function matches ours.
    // Cursors from kssc_initWithBacktrace or kssc_initSelfThread have different
    // context layouts and would read garbage if we cast blindly.
    if (cursor->advanceCursor != advanceCursor) {
        return KSUnwindMethod_None;
    }

    const UnwindCursorContext *ctx = (const UnwindCursorContext *)cursor->context;
    return ctx->lastMethod;
}
