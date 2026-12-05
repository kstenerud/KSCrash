//
//  KSUnwindFixtures_arm64.S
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

// Functions whose frame shape, unwind encoding and interior addresses are fixed, so a test
// can put a thread (or a made-up register set) at an exact point in one of them and know
// what the caller chain is. See KSUnwindFixtures.h.
//
// The CFI directives mirror what clang emits on Darwin, because that is what makes the
// assembler produce the compact unwind encoding each function is named for. Epilogues carry
// no CFI for the same reason: compact unwind describes a function by one encoding, prologue
// and epilogue included. KSUnwindTopFrame_Tests asserts the encodings, so a change here
// that alters one fails loudly.
//
// Interior labels are assembler-local (L prefix) and exported through an address table: a
// global label inside a function would split it into two symbols.

// Same condition as KSUNWIND_FIXTURES_AVAILABLE in KSUnwindFixtures.h.
#if defined(__arm64__) && defined(__LP64__) && !defined(__arm64e__)

// Offsets into KSUnwindFixtureGate.
#define GATE_RELEASE 0
#define GATE_PARKED 4

    .text

// -----------------------------------------------------------------------------
// void ksunwind_fixture_nop(void)
// A leaf that returns at once. A call to it leaves the caller's LR pointing back
// into the caller, which is the stale value a framed function carries after its
// first call.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_nop
    .p2align 2
_ksunwind_fixture_nop:
    .cfi_startproc
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_framed_park(KSUnwindFixtureGate *gate)
// Frame-based (UNWIND_ARM64_MODE_FRAME). Makes a call before it parks, so while
// parked LR points into this function, not at the caller.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_framed_park
    .p2align 2
_ksunwind_fixture_framed_park:
    .cfi_startproc
Lframed_start:
    stp     x29, x30, [sp, #-16]!
Lframed_after_push:
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    bl      _ksunwind_fixture_nop
Lframed_after_call:
    mov     w9, #1
    str     w9, [x0, #GATE_PARKED]
Lframed_loop:
    ldr     w9, [x0, #GATE_RELEASE]
    cbz     w9, Lframed_loop
    ldp     x29, x30, [sp], #16
Lframed_ret:
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_framed_fresh_park(KSUnwindFixtureGate *gate)
// Frame-based, parks before making any call: LR still equals the saved return
// address.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_framed_fresh_park
    .p2align 2
_ksunwind_fixture_framed_fresh_park:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    mov     w9, #1
    str     w9, [x0, #GATE_PARKED]
Lfresh_loop:
    ldr     w9, [x0, #GATE_RELEASE]
    cbz     w9, Lfresh_loop
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_leaf_park(KSUnwindFixtureGate *gate)
// Frameless leaf with no stack (UNWIND_ARM64_MODE_FRAMELESS, stack size 0): the
// return address is in LR and FP is the caller's.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_leaf_park
    .p2align 2
_ksunwind_fixture_leaf_park:
    .cfi_startproc
    mov     w9, #1
    str     w9, [x0, #GATE_PARKED]
Lleaf_loop:
    ldr     w9, [x0, #GATE_RELEASE]
    cbz     w9, Lleaf_loop
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_leaf_stack_park(KSUnwindFixtureGate *gate)
// Frameless leaf with 32 bytes of locals (UNWIND_ARM64_MODE_FRAMELESS, stack size
// 32). The return address is still in LR. The top slot of the frame holds
// KSUNWIND_FIXTURE_LOCAL_MARKER, a value that is not a return address, so an
// unwinder that reads the return address off the stack for this encoding emits it.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_leaf_stack_park
    .p2align 2
_ksunwind_fixture_leaf_stack_park:
    .cfi_startproc
    sub     sp, sp, #32
    .cfi_def_cfa_offset 32
    mov     x9, #0x5a5a
    str     x9, [sp, #24]
    mov     w9, #1
    str     w9, [x0, #GATE_PARKED]
Lleaf_stack_loop:
    ldr     w9, [x0, #GATE_RELEASE]
    cbz     w9, Lleaf_stack_loop
    add     sp, sp, #32
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_call_{a,b,c,d}(KSUnwindFixtureGate *gate, void (*fn)(KSUnwindFixtureGate *))
// Frame-based callers. Four copies so a chain of them has four distinct return
// addresses.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_call_a
    .p2align 2
_ksunwind_fixture_call_a:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    blr     x1
Lcall_a_ret:
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc

    .globl  _ksunwind_fixture_call_b
    .p2align 2
_ksunwind_fixture_call_b:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    blr     x1
Lcall_b_ret:
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc

    .globl  _ksunwind_fixture_call_c
    .p2align 2
_ksunwind_fixture_call_c:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    blr     x1
Lcall_c_ret:
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc

    .globl  _ksunwind_fixture_call_d
    .p2align 2
_ksunwind_fixture_call_d:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    .cfi_def_cfa w29, 16
    .cfi_offset w30, -8
    .cfi_offset w29, -16
    blr     x1
Lcall_d_ret:
    ldp     x29, x30, [sp], #16
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_dwarf_call(KSUnwindFixtureGate *gate, void (*fn)(KSUnwindFixtureGate *))
// A caller with no frame record: LR is saved at [sp + 16] of a 32-byte frame and
// FP is left alone. Compact unwind cannot describe that, so the linker marks it
// UNWIND_ARM64_MODE_DWARF and only the eh_frame FDE says where the return address is.
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_dwarf_call
    .p2align 2
_ksunwind_fixture_dwarf_call:
    .cfi_startproc
    sub     sp, sp, #32
    .cfi_def_cfa_offset 32
    str     x30, [sp, #16]
    .cfi_offset w30, -16
    blr     x1
Ldwarf_call_ret:
    ldr     x30, [sp, #16]
    add     sp, sp, #32
    ret
    .cfi_endproc

// -----------------------------------------------------------------------------
// void ksunwind_fixture_bare_park(KSUnwindFixtureGate *gate)
// The same shape as framed_park (frame record, a call, then the parking loop) with
// no CFI at all, so the linker records no unwind info for it: compact encoding 0,
// as for the hand-written assembly in the system libraries (the syscall stubs).
// -----------------------------------------------------------------------------
    .globl  _ksunwind_fixture_bare_park
    .p2align 2
_ksunwind_fixture_bare_park:
Lbare_start:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    bl      _ksunwind_fixture_nop
Lbare_after_call:
    mov     w9, #1
    str     w9, [x0, #GATE_PARKED]
Lbare_loop:
    ldr     w9, [x0, #GATE_RELEASE]
    cbz     w9, Lbare_loop
    ldp     x29, x30, [sp], #16
    ret

// -----------------------------------------------------------------------------
// const KSUnwindFixtureAddresses ksunwind_fixture_addresses
// Field order must match the struct in KSUnwindFixtures.h.
// -----------------------------------------------------------------------------
    .section __DATA,__const
    .globl  _ksunwind_fixture_addresses
    .p2align 3
_ksunwind_fixture_addresses:
    .quad   Lframed_start
    .quad   Lframed_after_push
    .quad   Lframed_after_call
    .quad   Lframed_loop
    .quad   Lframed_ret
    .quad   Lfresh_loop
    .quad   Lleaf_loop
    .quad   Lleaf_stack_loop
    .quad   Ldwarf_call_ret
    .quad   Lcall_a_ret
    .quad   Lcall_b_ret
    .quad   Lcall_c_ret
    .quad   Lcall_d_ret
    .quad   Lbare_start
    .quad   Lbare_after_call
    .quad   Lbare_loop

#endif  // __arm64__ && __LP64__ && !__arm64e__
