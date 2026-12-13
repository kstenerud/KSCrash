//
//  KSCxaThrowSwapper.cpp
//
//  Copyright (c) 2019 YANDEX LLC. All rights reserved.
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
//
// Inspired by facebook/fishhook
// https://github.com/facebook/fishhook
//
// Copyright (c) 2013, Facebook, Inc.
// All rights reserved.
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//   * Redistributions of source code must retain the above copyright notice,
//     this list of conditions and the following disclaimer.
//   * Redistributions in binary form must reproduce the above copyright notice,
//     this list of conditions and the following disclaimer in the documentation
//     and/or other materials provided with the distribution.
//   * Neither the name Facebook nor the names of its contributors may be used to
//     endorse or promote products derived from this software without specific
//     prior written permission.
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

#include "KSCxaThrowSwapper.h"

#include <assert.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <pthread.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <unistd.h>

#include "KSBinaryImageCache.h"
#include "KSDynamicLinker.h"
#include "KSLogger.h"
#include "KSMach-O.h"
#include "KSPlatformSpecificDefines.h"
#include "KSSystemCapabilities.h"

#if !KSCRASH_HAS_SANITIZER

// Thread-safety: `function` is the synchronization point. Writers store all other fields
// before storing `function` with release semantics. Readers must load `function` with
// acquire semantics and only access other fields if `function != 0`.
//
// [textStart, textEnd) is the image's loaded __TEXT segment. The decorator matches a
// throw site against it, so finding the throwing image touches nothing but this array:
// no dyld image list, no image cache, nothing another thread can hold.
typedef struct {
    uintptr_t textStart;
    uintptr_t textEnd;
    _Atomic(uintptr_t) function;  // Atomic: non-zero signals slot is ready (written last). Callable from C.
    void **binding;               // Pointer to the GOT entry, for restoring original
} KSAddressPair;

// Maximum number of dylibs we expect to handle. Modern iOS apps typically have
// 300-500 dylibs, but "super apps" can exceed 2000. We pre-allocate to avoid
// realloc races during dyld callbacks. Memory impact: 4096 * 32 bytes = 128KB.
#define MAX_CXA_ORIGINALS 4096

typedef void (*cxa_throw_type)(void *, ksct_type_info *, ksct_destructor);
static _Atomic(ksct_filter) g_filter = NULL;

// Pre-allocated array to avoid realloc during concurrent dyld callbacks
static KSAddressPair g_cxa_originals[MAX_CXA_ORIGINALS];
static _Atomic(size_t) g_cxa_originals_count = 0;

// Fallback __cxa_throw for when findAddress fails during concurrent reset.
// This ensures the decorator never returns (which would be undefined behavior).
static _Atomic(uintptr_t) g_fallback_cxa_throw = 0;

static atomic_bool g_loggedRebindFailure = false;

// Cached page size to avoid repeated sysconf() syscalls
static uintptr_t g_page_size = 0;
static uintptr_t g_page_mask = 0;
static pthread_once_t g_page_size_once = PTHREAD_ONCE_INIT;

static void initPageSize(void)
{
    g_page_size = (uintptr_t)sysconf(_SC_PAGESIZE);
    g_page_mask = g_page_size - 1;
}

static void ensurePageSizeCached(void) { pthread_once(&g_page_size_once, initPageSize); }

static bool reserveIndex(size_t *out_index)
{
    size_t count = atomic_load_explicit(&g_cxa_originals_count, memory_order_relaxed);
    for (;;) {
        if (count >= MAX_CXA_ORIGINALS) {
            return false;
        }
        if (atomic_compare_exchange_weak_explicit(&g_cxa_originals_count, &count, count + 1, memory_order_acq_rel,
                                                  memory_order_relaxed)) {
            *out_index = count;
            return true;
        }
    }
}

static bool addPair(uintptr_t textStart, uintptr_t textEnd, uintptr_t function, void **binding, size_t *out_index)
{
    KSLOG_DEBUG("Adding address pair: text=%p-%p, function=%p", (void *)textStart, (void *)textEnd, (void *)function);

    // Atomically reserve a slot in the array without exceeding MAX_CXA_ORIGINALS
    size_t index = 0;
    if (!reserveIndex(&index)) {
        KSLOG_ERROR("Exceeded maximum number of dylibs (%d)", MAX_CXA_ORIGINALS);
        return false;
    }

    // Write to the reserved slot. Write function LAST with release semantics
    // to signal the slot is ready. findAddress uses acquire to read function
    // and skips zero entries, so this ensures the range and binding are visible
    // when function is non-zero.
    g_cxa_originals[index].textStart = textStart;
    g_cxa_originals[index].textEnd = textEnd;
    g_cxa_originals[index].binding = binding;
    atomic_store_explicit(&g_cxa_originals[index].function, function, memory_order_release);
    *out_index = index;

    // Capture the first valid __cxa_throw as fallback (only once, never cleared)
    uintptr_t expected = 0;
    atomic_compare_exchange_strong_explicit(&g_fallback_cxa_throw, &expected, function, memory_order_release,
                                            memory_order_relaxed);

    return true;
}

static uintptr_t findAddress(uintptr_t address)
{
    KSLOG_TRACE("Finding address for %p", (void *)address);

    // Read the count atomically to know how many slots have been reserved
    size_t count = atomic_load_explicit(&g_cxa_originals_count, memory_order_acquire);
    for (size_t i = 0; i < count; i++) {
        // Read function with acquire semantics. A non-zero value means the slot
        // is fully written (addPair writes function last with release semantics).
        // This acquire-release pairing ensures the range and binding are visible.
        uintptr_t function = atomic_load_explicit(&g_cxa_originals[i].function, memory_order_acquire);
        if (function == 0) {
            // Slot reserved but not yet written, skip it
            continue;
        }
        if (address >= g_cxa_originals[i].textStart && address < g_cxa_originals[i].textEnd) {
            return function;
        }
    }
    KSLOG_WARN("Address %p not found", (void *)address);
    return (uintptr_t)NULL;
}

static int posixProtection(vm_prot_t protection)
{
    int result = PROT_NONE;
    if (protection & VM_PROT_READ) {
        result |= PROT_READ;
    }
    if (protection & VM_PROT_WRITE) {
        result |= PROT_WRITE;
    }
    if (protection & VM_PROT_EXECUTE) {
        result |= PROT_EXEC;
    }
    return result;
}

// Read the protection at write time rather than deriving it from the
// segment: the segment does not determine it. dyld mprotects a segment only
// when the linker flagged it SG_READ_ONLY, so a __DATA_CONST without that
// flag stays writable for the life of the process, and dyld reopens the
// flagged ones around the Objective-C map_images callback. Neither state is
// visible from the segment name this rebinder walks, and handing a page
// back read-only that dyld or the Objective-C runtime is about to write
// faults the process.
static bool writeProtectedBinding(void **binding, void *value)
{
    vm_prot_t currentProtection = ksmacho_getSectionProtection(binding);
    if (currentProtection & VM_PROT_WRITE) {
        *binding = value;
        return true;
    }

    // Page-align the address for mprotect (must be page-aligned)
    // Uses cached page size to avoid syscall overhead
    ensurePageSizeCached();
    uintptr_t pageStart = (uintptr_t)binding & ~g_page_mask;
    size_t protectSize = (uintptr_t)binding - pageStart + sizeof(void *);

    if (mprotect((void *)pageStart, protectSize, PROT_READ | PROT_WRITE) != 0) {
        // The caller logs, with errno as mprotect left it.
        return false;
    }

    *binding = value;

    if (mprotect((void *)pageStart, protectSize, posixProtection(currentProtection)) != 0) {
        KSLOG_WARN("mprotect restore failed for binding at %p: %s", (void *)binding, strerror(errno));
        // Continue anyway - the write succeeded, protection restore is best-effort
    }

    return true;
}

__attribute__((noreturn)) static void __cxa_throw_decorator(void *thrown_exception, void *tinfo, void (*dest)(void *))
{
    KSLOG_TRACE("Decorating __cxa_throw");

    ksct_filter filter = atomic_load_explicit(&g_filter, memory_order_acquire);
    if (filter != NULL) {
        dest = filter(thrown_exception, tinfo, dest);
    }

    uintptr_t function = 0;

    // Get the return address to identify which image threw the exception.
    // __builtin_return_address(0) returns the address our caller will return to,
    // which is in the code that executed `throw`. Only a rebound image's code
    // calls this decorator, so the address lies in one of the __TEXT ranges
    // recorded at rebind time, and that entry holds the image's original.
    //
    // This runs on every throw, caught or not, and on many threads at once, so
    // the lookup must not scale with the image's size and must not share state
    // a thread can hold. dladdr() also resolves the nearest symbol, a scan of the
    // image's whole symbol table, which made each throw cost time proportional to
    // the throwing binary's symbol count. The image cache admits one thread at a
    // time and walks dyld's image list on a miss.
    //
    // __builtin_extract_return_addr strips pointer authentication bits on ARM64e
    // and is a no-op on other architectures. We check for NULL in case the
    // builtin fails under unusual optimization/unwind settings.
    void *return_addr = __builtin_extract_return_addr(__builtin_return_address(0));
    if (return_addr != NULL) {
        function = findAddress((uintptr_t)return_addr);
    }

    // If we couldn't find the image-specific original, use the fallback.
    // This can happen during concurrent ksct_swapReset() when the originals
    // array is being cleared while exceptions are in flight.
    if (function == 0) {
        function = atomic_load_explicit(&g_fallback_cxa_throw, memory_order_acquire);
        KSLOG_TRACE("Using fallback __cxa_throw at %p", (void *)function);
    }

    if (function != 0) {
        KSLOG_TRACE("Calling original __cxa_throw function at %p", (void *)function);
        cxa_throw_type original = (cxa_throw_type)function;
        original(thrown_exception, tinfo, dest);
    }

    // __cxa_throw is noreturn. If we reach here, something went very wrong.
    // Trap to make the failure visible rather than causing undefined behavior.
    KSLOG_ERROR("Failed to find any valid __cxa_throw function");
    __builtin_trap();
}

#if __has_feature(ptrauth_calls)
// Under pointer authentication an import is called through __auth_got, whose entries hold the
// target signed with the IA key and the entry's own address as discriminator: that is what the
// stub calling through it authenticates (`braa x16, x17`, with x17 the entry's address). So a
// value written there is signed that way, and one read out is re-signed as a plain function
// pointer before C calls it. No call goes through the other symbol pointer sections, which hold
// unsigned pointers, so they are left alone.
static bool canRebindSection(const section_t *section)
{
    return strncmp(section->sectname, "__auth_got", sizeof(section->sectname)) == 0;
}

static void *bindingValueForFunction(void *function, void **binding)
{
    return ptrauth_auth_and_resign(function, ptrauth_key_function_pointer, 0, ptrauth_key_asia, binding);
}

static uintptr_t functionForBindingValue(void *value, void **binding)
{
    return (uintptr_t)ptrauth_auth_and_resign(value, ptrauth_key_asia, binding, ptrauth_key_function_pointer, 0);
}

// Whether an entry holds a value signed for it, checked without authenticating it: authentication
// traps on a value that is not, and one can be there because another library rewrote the entry with
// an unsigned pointer (upstream fishhook does). An unbound entry's null fails the check too.
static bool isSignedForBinding(void *value, void **binding)
{
    return value == ptrauth_sign_unauthenticated(ptrauth_strip(value, ptrauth_key_asia), ptrauth_key_asia, binding);
}
#else
static bool canRebindSection(__unused const section_t *section) { return true; }

static void *bindingValueForFunction(void *function, __unused void **binding) { return function; }

static uintptr_t functionForBindingValue(void *value, __unused void **binding) { return (uintptr_t)value; }

static bool isSignedForBinding(__unused void *value, __unused void **binding) { return true; }
#endif

// Returns true if __cxa_throw was found and rebound in this section
static bool perform_rebinding_with_section(const section_t *dataSection, intptr_t slide, nlist_t *symtab, char *strtab,
                                           uint32_t *indirect_symtab, uintptr_t textStart, uintptr_t textEnd,
                                           uint32_t nsyms, uint32_t strsize, uint32_t nindirectsyms)
{
    // Symbol names in Mach-O start with '_', so "__cxa_throw" is stored as "___cxa_throw"
    static const char kNeedle[] = "__cxa_throw";
    static const size_t kNeedleLen = sizeof(kNeedle) - 1;

    KSLOG_TRACE("Performing rebinding with section %s,%s", dataSection->segname, dataSection->sectname);

    const uint32_t numSymbols = (uint32_t)(dataSection->size / sizeof(void *));

    // Bounds check: ensure reserved1 + numSymbols doesn't exceed indirect symbol table size.
    // This prevents walking past indirect_symtab if reserved1 is corrupt.
    uint32_t start = dataSection->reserved1;
    if (start > nindirectsyms || numSymbols > nindirectsyms - start) {
        return false;
    }

    uint32_t *indirect_symbol_indices = indirect_symtab + start;
    void **indirect_symbol_bindings = (void **)((uintptr_t)slide + dataSection->addr);

    // Scan for __cxa_throw. In standard Mach-O, each imported symbol appears at most once
    // per section. process_segment_direct checks every symbol pointer section in turn.
    for (uint32_t i = 0; i < numSymbols; i++) {
        uint32_t symtab_index = indirect_symbol_indices[i];
        if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL ||
            symtab_index == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
            continue;
        }
        // Bounds check: ensure symtab_index is within the symbol table
        if (symtab_index >= nsyms) {
            continue;
        }
        uint32_t strtab_offset = symtab[symtab_index].n_un.n_strx;
        // Bounds check: ensure string offset allows reading the full symbol name + null terminator.
        // Use 64-bit arithmetic to avoid overflow with large offsets.
        uint64_t need = (uint64_t)strtab_offset + 1 + kNeedleLen;
        if (need >= strsize) {
            continue;
        }
        char *symbol_name = strtab + strtab_offset;
        // Fast exact match for "___cxa_throw":
        // 1. Check leading '_' (all Mach-O symbols have this prefix)
        // 2. Use memcmp for fixed-length compare (faster than strcmp for known length)
        // 3. Verify null terminator to ensure exact match, not just prefix
        if (symbol_name[0] == '_' && memcmp(symbol_name + 1, kNeedle, kNeedleLen) == 0 &&
            symbol_name[1 + kNeedleLen] == '\0') {
            void **binding = &indirect_symbol_bindings[i];
            void *decorator = bindingValueForFunction((void *)__cxa_throw_decorator, binding);
            // Already rebound - skip (handles re-registration case)
            if (*binding == decorator) {
                return true;
            }
            if (!isSignedForBinding(*binding, binding)) {
                KSLOG_DEBUG("Leaving __cxa_throw at %p: its value is not signed for it", (void *)binding);
                return false;
            }

            // Only rebind if we successfully store the original. This prevents
            // rebinding when the array is full, which would break exception flow.
            size_t index = 0;
            if (addPair(textStart, textEnd, functionForBindingValue(*binding, binding), binding, &index)) {
                if (!writeProtectedBinding(binding, decorator)) {
                    // Retract the record, so reset does not try to undo a write that never landed. It
                    // was published first so that a throw racing the write always finds its original.
                    // Under Enhanced Security's dyld-ro every write here fails: __DATA_CONST cannot be
                    // made writable by any means, so the hook is unavailable there by design.
                    atomic_store_explicit(&g_cxa_originals[index].function, 0, memory_order_release);
                    // Where one write fails they all do, for every image on every launch, so this is
                    // logged once per process.
                    if (!atomic_exchange_explicit(&g_loggedRebindFailure, true, memory_order_relaxed)) {
                        KSLOG_WARN("Could not rebind __cxa_throw at %p: %s. Further failures are not logged.",
                                   (void *)binding, strerror(errno));
                    }
                    return false;
                }
            }
            return true;  // Early exit - only one __cxa_throw per section
        }
    }

    return false;  // __cxa_throw not found in this section
}

// Returns true if __cxa_throw was found and rebound in this segment
static bool process_segment_direct(const segment_command_t *segment, intptr_t slide, nlist_t *symtab, char *strtab,
                                   uint32_t *indirect_symtab, uintptr_t textStart, uintptr_t textEnd, uint32_t nsyms,
                                   uint32_t strsize, uint32_t nindirectsyms)
{
    if (segment == NULL) {
        return false;
    }

    KSLOG_TRACE("Processing segment %s", segment->segname);

    // Lazy symbol pointers first (more common location for __cxa_throw), then non-lazy. Every
    // section of each type is checked: a segment can hold more than one (arm64e puts __auth_got
    // and __got side by side in __DATA_CONST, and __cxa_throw is in the first).
    // Use the standard Mach-O iteration pattern: sections immediately follow the segment header,
    // so (segment + 1) points to the first section, and section++ advances correctly.
    const uint32_t sectionTypes[] = { S_LAZY_SYMBOL_POINTERS, S_NON_LAZY_SYMBOL_POINTERS };
    for (size_t t = 0; t < sizeof(sectionTypes) / sizeof(sectionTypes[0]); t++) {
        const section_t *section = (const section_t *)(segment + 1);
        for (uint32_t i = 0; i < segment->nsects; i++, section++) {
            if ((section->flags & SECTION_TYPE) != sectionTypes[t] || !canRebindSection(section)) {
                continue;
            }
            if (perform_rebinding_with_section(section, slide, symtab, strtab, indirect_symtab, textStart, textEnd,
                                               nsyms, strsize, nindirectsyms)) {
                return true;
            }
        }
    }

    return false;
}

// MH_DYLIB_IN_CACHE marks images resident in the dyld shared cache; older SDK
// headers may not define it.
#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000
#endif

static void rebind_symbols_for_image(const struct mach_header *header, intptr_t slide)
{
    if (atomic_load_explicit(&g_filter, memory_order_acquire) == NULL) {
        return;
    }

    // Skip images in the dyld shared cache: their __DATA_CONST is a shared,
    // OS-managed read-only mapping. Rewriting it is tolerated on older systems
    // but corrupts the mapping on newer ones (observed faulting the ObjC
    // runtime's map_images on iOS 26.5), so only the app and its own
    // (non-cache) dylibs are rebound.
    if ((header->flags & MH_DYLIB_IN_CACHE) != 0) {
        return;
    }

    // Single pass through load commands to collect all needed structures.
    // This avoids multiple passes that helper functions like ksmacho_getSegmentByNameFromHeader would require.
    const struct symtab_command *symtab_cmd = NULL;
    const struct dysymtab_command *dysymtab_cmd = NULL;
    const segment_command_t *text_segment = NULL;
    const segment_command_t *linkedit_segment = NULL;
    const segment_command_t *data_segment = NULL;
    const segment_command_t *data_const_segment = NULL;

    uintptr_t current = (uintptr_t)header + sizeof(mach_header_t);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const struct load_command *)current;
        if (cmd->cmd == LC_SYMTAB) {
            symtab_cmd = (const struct symtab_command *)cmd;
        } else if (cmd->cmd == LC_DYSYMTAB) {
            dysymtab_cmd = (const struct dysymtab_command *)cmd;
        } else if (cmd->cmd == LC_SEGMENT_ARCH_DEPENDENT) {
            // Cast via void* to avoid alignment warnings - load commands are properly aligned in Mach-O
            const segment_command_t *seg = (const segment_command_t *)(const void *)cmd;
            // Fast rejection: all segments we care about start with '_' (__TEXT, __LINKEDIT, __DATA,
            // __DATA_CONST), so a segment with any other name costs no strcmp.
            const char first = seg->segname[0];
            if (first == '_') {
                if (strcmp(seg->segname, SEG_TEXT) == 0) {
                    text_segment = seg;
                } else if (strcmp(seg->segname, SEG_LINKEDIT) == 0) {
                    linkedit_segment = seg;
                } else if (strcmp(seg->segname, SEG_DATA) == 0) {
                    data_segment = seg;
                } else if (strcmp(seg->segname, SEG_DATA_CONST) == 0) {
                    data_const_segment = seg;
                }
            }
        }
        current += cmd->cmdsize;
    }

    if (symtab_cmd == NULL || dysymtab_cmd == NULL || linkedit_segment == NULL || text_segment == NULL) {
        return;
    }

    // Every call into the decorator from this image comes from its code, which is
    // in __TEXT, so this range identifies the image to the decorator.
    uintptr_t textStart = (uintptr_t)slide + (uintptr_t)text_segment->vmaddr;
    uintptr_t textEnd = textStart + (uintptr_t)text_segment->vmsize;

    // Compute base addresses for symbol/string tables
    uintptr_t linkedit_base = (uintptr_t)slide + linkedit_segment->vmaddr - linkedit_segment->fileoff;
    nlist_t *symtab = (nlist_t *)(linkedit_base + symtab_cmd->symoff);
    char *strtab = (char *)(linkedit_base + symtab_cmd->stroff);
    uint32_t *indirect_symtab = (uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

    // Try SEG_DATA first (more common), then SEG_DATA_CONST
    // Early exit if found - each image has at most one __cxa_throw binding
    if (process_segment_direct(data_segment, slide, symtab, strtab, indirect_symtab, textStart, textEnd,
                               symtab_cmd->nsyms, symtab_cmd->strsize, dysymtab_cmd->nindirectsyms)) {
        return;
    }
    process_segment_direct(data_const_segment, slide, symtab, strtab, indirect_symtab, textStart, textEnd,
                           symtab_cmd->nsyms, symtab_cmd->strsize, dysymtab_cmd->nindirectsyms);
}
#endif  // KSCRASH_HAS_SANITIZER

int ksct_swap(ksct_filter filter)
{
    KSLOG_DEBUG("Swapping __cxa_throw handler");

#if KSCRASH_HAS_SANITIZER
    // Sanitizers (ASan, TSan, etc.) also intercept __cxa_throw and conflict
    // with our decorator, causing hangs during exception handling.
    KSLOG_DEBUG("Sanitizer detected, skipping __cxa_throw swap");
    (void)filter;
    return 0;
#else
    // Cache page size upfront to avoid syscall overhead during rebinding
    ensurePageSizeCached();

    // Reset any existing swap first to restore original bindings
    ksct_swapReset();

    // Publish the filter before scanning images or registering the callback.
    atomic_store_explicit(&g_filter, filter, memory_order_release);

    // Initialize and scan all currently loaded images.
    // The callback skips already-swapped images, so re-scanning is safe.
    ksdl_init();
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    if (images != NULL) {
        for (uint32_t i = 0; i < count; i++) {
            const struct mach_header *header = images[i].imageLoadAddress;
            intptr_t slide = ksbic_getImageSlide(header);
            rebind_symbols_for_image(header, slide);
        }
    }

    // Register for future image loads (replaces any previous callback)
    ksbic_registerForImageAdded(rebind_symbols_for_image);

    return 0;
#endif
}

void ksct_swapReset(void)
{
    KSLOG_DEBUG("Resetting __cxa_throw bindings");

#if KSCRASH_HAS_SANITIZER
    KSLOG_DEBUG("Sanitizer detected, nothing to reset");
#else
    // Unregister dyld callback and prevent rebinding while reset is in progress.
    ksbic_registerForImageAdded(NULL);
    atomic_store_explicit(&g_filter, NULL, memory_order_release);

    size_t count = atomic_load_explicit(&g_cxa_originals_count, memory_order_acquire);

    for (size_t i = 0; i < count; i++) {
        KSAddressPair *pair = &g_cxa_originals[i];
        // Read function atomically since it's the "ready" signal
        uintptr_t function = atomic_load_explicit(&pair->function, memory_order_acquire);
        if (function != 0 && pair->binding != NULL) {
            // Re-signing the callable original for its entry gives back the entry's original bits
            // exactly, because only entries whose value was signed for them are ever recorded.
            void *original = bindingValueForFunction((void *)function, pair->binding);
            KSLOG_TRACE("Restoring binding at %p to %p", (void *)pair->binding, original);
            bool success = writeProtectedBinding(pair->binding, original);
            if (!success) {
                KSLOG_ERROR("Failed to restore binding at %p: %s", (void *)pair->binding, strerror(errno));
            }
            assert(success);
        }
        // Clear the slot so it's not considered "ready" anymore
        atomic_store_explicit(&pair->function, 0, memory_order_release);
    }

    atomic_store_explicit(&g_cxa_originals_count, 0, memory_order_release);
#endif
}
