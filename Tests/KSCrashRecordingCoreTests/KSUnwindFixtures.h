//
//  KSUnwindFixtures.h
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

#ifndef HDR_KSUnwindFixtures_h
#define HDR_KSUnwindFixtures_h

#include <stdint.h>

// The fixtures are hand-written 64-bit arm64. They are left out of arm64e builds (the callers
// branch through an unsigned function pointer, and the tests place raw addresses in PC) and of
// arm64_32, where a frame record is not two 8-byte words.
#if defined(__arm64__) && defined(__LP64__) && !defined(__arm64e__)
#define KSUNWIND_FIXTURES_AVAILABLE 1
#else
#define KSUNWIND_FIXTURES_AVAILABLE 0
#endif

#if KSUNWIND_FIXTURES_AVAILABLE

#ifdef __cplusplus
extern "C" {
#endif

/** What a parking fixture is handed. The layout is fixed: the assembly indexes it. */
typedef struct {
    /** Written non-zero by the test to let the parked function return. */
    volatile int32_t release;
    /** Written to 1 by the fixture once it is in its parking loop, with its frame (if it
     *  has one) set up and nothing left to run but the loop. */
    volatile int32_t parked;
} KSUnwindFixtureGate;

typedef void (*KSUnwindFixtureParkFunction)(KSUnwindFixtureGate *gate);

/** The value ksunwind_fixture_leaf_stack_park keeps in the top slot of its frame. */
#define KSUNWIND_FIXTURE_LOCAL_MARKER ((uintptr_t)0x5a5a)

void ksunwind_fixture_nop(void);

/** Frame-based; LR is stale (points into this function) while parked. */
void ksunwind_fixture_framed_park(KSUnwindFixtureGate *gate);
/** Frame-based; LR still equals the saved return address while parked. */
void ksunwind_fixture_framed_fresh_park(KSUnwindFixtureGate *gate);
/** Frameless leaf, no stack. */
void ksunwind_fixture_leaf_park(KSUnwindFixtureGate *gate);
/** Frameless leaf with 32 bytes of locals. */
void ksunwind_fixture_leaf_stack_park(KSUnwindFixtureGate *gate);
/** No unwind info (compact encoding 0). Keeps a frame record; LR is stale while parked. */
void ksunwind_fixture_bare_park(KSUnwindFixtureGate *gate);

/** Frame-based callers: each calls fn(gate) and returns. */
void ksunwind_fixture_call_a(KSUnwindFixtureGate *gate, KSUnwindFixtureParkFunction fn);
void ksunwind_fixture_call_b(KSUnwindFixtureGate *gate, KSUnwindFixtureParkFunction fn);
void ksunwind_fixture_call_c(KSUnwindFixtureGate *gate, KSUnwindFixtureParkFunction fn);
void ksunwind_fixture_call_d(KSUnwindFixtureGate *gate, KSUnwindFixtureParkFunction fn);

/** A caller only DWARF can unwind: 32-byte frame, LR saved at [sp + 16], no frame record. */
void ksunwind_fixture_dwarf_call(KSUnwindFixtureGate *gate, KSUnwindFixtureParkFunction fn);

/** The dwarf caller's frame, for tests that lay one out by hand. */
#define KSUNWIND_FIXTURE_DWARF_FRAME_SIZE 32
#define KSUNWIND_FIXTURE_DWARF_LR_OFFSET 16

/** Addresses inside the fixtures. Field order must match the table in the assembly. */
typedef struct {
    /** ksunwind_fixture_framed_park: its first instruction; no frame record pushed yet. */
    uintptr_t framedStart;
    /** Frame record pushed at [sp], x29 not yet pointing at it. */
    uintptr_t framedAfterPush;
    /** Return address of the call it makes: the stale LR it carries from then on. */
    uintptr_t framedAfterCall;
    /** Its parking loop: frame established. */
    uintptr_t framedLoop;
    /** Its ret: frame popped, x29 and x30 restored. */
    uintptr_t framedRet;
    /** ksunwind_fixture_framed_fresh_park's parking loop. */
    uintptr_t freshLoop;
    /** ksunwind_fixture_leaf_park's parking loop. */
    uintptr_t leafLoop;
    /** ksunwind_fixture_leaf_stack_park's parking loop. */
    uintptr_t leafStackLoop;
    /** Return address of the call inside ksunwind_fixture_dwarf_call. */
    uintptr_t dwarfCallReturn;
    /** Return address of the call inside ksunwind_fixture_call_a .. _d. */
    uintptr_t callReturn[4];
    /** ksunwind_fixture_bare_park: its first instruction; no frame record pushed yet. */
    uintptr_t bareStart;
    /** Return address of the call it makes: the stale LR it carries from then on. */
    uintptr_t bareAfterCall;
    /** Its parking loop: frame established. */
    uintptr_t bareLoop;
} KSUnwindFixtureAddresses;

extern const KSUnwindFixtureAddresses ksunwind_fixture_addresses;

#ifdef __cplusplus
}
#endif

#endif  // KSUNWIND_FIXTURES_AVAILABLE

#endif  // HDR_KSUnwindFixtures_h
