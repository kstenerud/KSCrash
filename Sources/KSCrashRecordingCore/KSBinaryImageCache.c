//
// KSBinaryImageCache.c
//
// Created by Gleb Linnik on 2025-04-20.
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

#include "KSBinaryImageCache.h"

#include <TargetConditionals.h>
#include <dlfcn.h>
#include <mach-o/dyld_images.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/task.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "KSLogger.h"
#include "KSMach-O.h"
#include "KSMemory.h"
#include "KSPlatformSpecificDefines.h"

// MARK: - Image Address Range Cache

#define KSBIC_MAX_CACHE_ENTRIES 2048

// The effective capacity, which is the compile-time one except when a test lowers it. The
// cache-full branch is unreachable otherwise: saturating it needs 2048 distinct images and a
// test host has a few hundred. Atomic because the readers below run in crash handlers, where a
// test thread's write would otherwise be a data race; relaxed, since it orders nothing but
// itself, and lock-free so the crash-time read stays async-signal-safe.
static _Atomic uint32_t g_maxCacheEntries = KSBIC_MAX_CACHE_ENTRIES;
#define KSBIC_MAX_SEGMENTS_PER_IMAGE 16

static inline uint32_t maxCacheEntries(void) { return atomic_load_explicit(&g_maxCacheEntries, memory_order_relaxed); }

/**
 * Cached segment range for fast address-in-segment checks.
 */
typedef struct {
    uintptr_t start;  // Segment start address (with slide applied)
    uintptr_t end;    // Segment end address (exclusive, with slide applied)
} KSSegmentRange;

/**
 * Cached image address range for fast lookups.
 * Stores pre-computed segment ranges for fast address validation (O(segments), typically 4-6 segments).
 * Also caches unwind section pointers for async-signal-safe access during crash handling.
 */
typedef struct {
    uintptr_t startAddress;  // Min segment address (for quick rejection)
    uintptr_t endAddress;    // Max segment address (for quick rejection)
    uintptr_t slide;         // Pre-computed ASLR slide
    uintptr_t segmentBase;   // Pre-computed segment base for symbol lookups (vmaddr - fileoff for __LINKEDIT)
    const struct mach_header *_Nullable header;
    const char *_Nullable name;
    KSSegmentRange segments[KSBIC_MAX_SEGMENTS_PER_IMAGE];  // Actual segment ranges
    uint8_t segmentCount;                                   // Number of valid segments

    // LC_UUID bytes copied out of the header at populate time. A pointer into the image would
    // outlive the image once dyld unmaps it, and the report writer reads the UUID inside the
    // handler; the entry owns its bytes instead.
    uint8_t uuid[16];
    bool hasUUID;

    // Cached unwind section data (populated at image load time for async-signal-safety)
    KSBinaryImageUnwindInfo unwindInfo;
} KSBinaryImageRange;

typedef struct {
    KSBinaryImageRange entries[KSBIC_MAX_CACHE_ENTRIES];
    uint32_t count;
} KSBinaryImageRangeCache;

// Static cache storage (pre-allocated for async-signal-safety)
static KSBinaryImageRangeCache g_cache_storage = { .count = 0 };

// Atomic pointer to the cache. NULL means cache is in use by another caller.
static _Atomic(KSBinaryImageRangeCache *) g_cache_ptr = NULL;

// Set by the dyld notifier when it has an image to evict but a caller holds the cache. The
// notifier runs on the dlclose thread under dyld's lock and must not wait, and the holder may be
// a crash handler with every other thread suspended. The next acquire empties the cache instead;
// the entries come back through misses, as they do after install.
static _Atomic bool g_flushPending = false;

// Every exclusive use of the cache goes through here so a pending flush is applied before the
// caller reads a single entry. NULL means another caller holds it; callers fall back to uncached
// work, never wait.
static KSBinaryImageRangeCache *acquireCache(void)
{
    KSBinaryImageRangeCache *cache = atomic_exchange(&g_cache_ptr, NULL);
    // A relaxed load keeps the hit path at one read-modify-write (the pointer exchange). A store the
    // load misses is picked up on the next acquire, which is the flag's guarantee anyway.
    if (cache != NULL && atomic_load_explicit(&g_flushPending, memory_order_relaxed) &&
        atomic_exchange(&g_flushPending, false)) {
        cache->count = 0;
    }
    return cache;
}

static void removeCacheEntry(KSBinaryImageRangeCache *cache, int32_t index)
{
    uint32_t tail = cache->count - (uint32_t)index - 1;
    if (tail > 0) {
        memmove(&cache->entries[index], &cache->entries[index + 1], tail * sizeof(cache->entries[0]));
    }
    cache->count--;
}

// Check if an address falls within any of the cached segment ranges.
// This is O(segments) but segments is typically 4-6, so very fast.
static inline bool addressInCachedSegments(const KSBinaryImageRange *entry, uintptr_t address)
{
    for (uint8_t i = 0; i < entry->segmentCount; i++) {
        if (address >= entry->segments[i].start && address < entry->segments[i].end) {
            return true;
        }
    }
    return false;
}

// Range of one element in an array whose elements lead with a KSBinaryImageRange. The void* hop
// silences -Wcast-align; alignment is guaranteed because `stride` is the real element size of a
// properly aligned array.
static inline const KSBinaryImageRange *rangeAtIndex(const void *entries, size_t stride, int32_t index)
{
    return (const KSBinaryImageRange *)(const void *)((const char *)entries + (size_t)index * stride);
}

// Find the entry whose segments contain `address` in an array sorted ascending by startAddress.
// Entries may be any struct whose first member is a KSBinaryImageRange; `stride` is the element
// size. Binary-searches for the rightmost entry with startAddress <= address, then scans backward
// across overlapping ranges (dyld shared cache images interleave) until the segment check passes.
// Returns the matching index, or -1 if no entry contains the address.
// Allocation-free and lock-free: the live cache calls this in async-signal context.
static int32_t findEntryForAddress(const void *entries, uint32_t count, size_t stride, uintptr_t address)
{
    int32_t left = 0;
    int32_t right = (int32_t)count - 1;
    int32_t idx = -1;

    while (left <= right) {
        int32_t mid = left + (right - left) / 2;
        if (rangeAtIndex(entries, stride, mid)->startAddress <= address) {
            idx = mid;
            left = mid + 1;
        } else {
            right = mid - 1;
        }
    }

    for (; idx >= 0; idx--) {
        const KSBinaryImageRange *range = rangeAtIndex(entries, stride, idx);
        if (address >= range->startAddress && address < range->endAddress && addressInCachedSegments(range, address)) {
            return idx;
        }
    }
    return -1;
}

// Insert an entry into the cache maintaining sorted order by startAddress.
// Uses binary search to find insertion point, then shifts entries in-place.
// Avoid libc calls here to keep this async-signal-safe.
static void insertSortedCacheEntry(KSBinaryImageRangeCache *cache, const KSBinaryImageRange *entry)
{
    if (cache->count >= maxCacheEntries()) {
        return;
    }

    // Binary search for insertion point (first entry with startAddress >= entry->startAddress)
    int32_t left = 0;
    int32_t right = (int32_t)cache->count;

    while (left < right) {
        int32_t mid = left + (right - left) / 2;
        if (cache->entries[mid].startAddress < entry->startAddress) {
            left = mid + 1;
        } else {
            right = mid;
        }
    }

    // Shift entries to make room for the new entry.
    if (left < (int32_t)cache->count) {
        for (uint32_t i = cache->count; i > (uint32_t)left; i--) {
            cache->entries[i] = cache->entries[i - 1];
        }
    }

    cache->entries[left] = *entry;
    cache->count++;
}

// MARK: - Shared 64-bit Mach-O load-command walker

// Optional named-section lookup performed during a walk. Found addresses are returned slid
// (runtime addresses in the walked image's address space).
typedef struct {
    const char *segName;
    const char *sectName;
    uintptr_t addr;  // out: runtime (slid) address, 0 if not found
    uintptr_t size;  // out: section size, 0 if not found
    bool found;      // out
} KSMachOSectionQuery;

// Geometry recovered from one image's load commands. Runtime addresses (segments, queries,
// startAddress, endAddress) are slid; the fields explicitly documented as unslid below
// (textVMAddr, segmentBase) are raw link-time values and callers apply the slide themselves.
typedef struct {
    uintptr_t slide;
    uintptr_t textSize;      // __TEXT vmsize: the size in-process reports record for an image
    uint64_t textVMAddr;     // __TEXT vmaddr, UNSLID: what reports record as image_vmaddr, and
                             // what symbolication subtracts from the load address to get the slide
    uint64_t dylibVersion;   // LC_ID_DYLIB current_version, 0 if absent (packed major/minor/revision)
    uintptr_t segmentBase;   // UNSLID vmaddr - fileoff of __LINKEDIT (for symbol lookups), 0 if absent
    uintptr_t startAddress;  // min segment start, 0 if no segments
    uintptr_t endAddress;    // max segment end, 0 if no segments
    KSSegmentRange segments[KSBIC_MAX_SEGMENTS_PER_IMAGE];
    uint8_t segmentCount;
    const uint8_t *uuid;  // LC_UUID bytes pointing INTO the walked buffer, NULL if absent.
                          // Only valid as long as the walked buffer is; do not keep it when
                          // walking a temporary copy of a remote task's load commands.
} KSMachOImageGeometry;

// Walk a 64-bit Mach-O load-command region. `cmds` is either the live in-process region or a
// copy of a remote task's; every offset is bounds-checked against `sizeofcmds` because remote
// bytes come from a crashed (possibly memory-smashed) process and cannot be trusted.
// Async-signal-safe (no allocation, no libc beyond strncmp).
static void walkLoadCommands64(const uint8_t *cmds, uint32_t sizeofcmds, uint32_t ncmds, uintptr_t loadAddress,
                               KSMachOSectionQuery *queries, uint32_t queryCount, KSMachOImageGeometry *outGeometry)
{
    memset(outGeometry, 0, sizeof(*outGeometry));

    uintptr_t minAddr = UINTPTR_MAX;
    uintptr_t maxAddr = 0;
    bool foundText = false;
    bool foundLinkedit = false;

    // Walk via uintptr_t (not uint8_t *) so casts to load_command/segment structs don't trip
    // -Wcast-align.
    uintptr_t cmdPtr = (uintptr_t)cmds;
    const uintptr_t cmdsEnd = cmdPtr + sizeofcmds;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (cmdPtr + sizeof(struct load_command) > cmdsEnd) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdsEnd) {
            break;
        }
        // 64-bit load commands are 8-byte aligned. Magnitude alone is not enough: an unaligned
        // cmdsize leaves every later cmdPtr misaligned, and the struct casts below then load
        // 64-bit fields from an odd address (UB, and a trap under -fsanitize=alignment).
        if (lc->cmdsize % 8 != 0) {
            break;
        }

        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;

            // __TEXT gives the slide, which converts vmaddrs to runtime addresses, and its
            // vmsize is the image size in-process reports record.
            if (!foundText && strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0) {
                outGeometry->slide = loadAddress - (uintptr_t)seg->vmaddr;
                outGeometry->textSize = (uintptr_t)seg->vmsize;
                outGeometry->textVMAddr = seg->vmaddr;
                foundText = true;
            }

            // __LINKEDIT gives the segment base for symbol lookups.
            if (!foundLinkedit && strncmp(seg->segname, SEG_LINKEDIT, sizeof(seg->segname)) == 0) {
                outGeometry->segmentBase = (uintptr_t)(seg->vmaddr - seg->fileoff);
                foundLinkedit = true;
            }

            // Match named sections inside this segment. nsects is untrusted (remote bytes),
            // so the bound is checked in integer space before any pointer arithmetic uses it
            // (sects + nsects on a hostile count would be out-of-bounds arithmetic, formal UB).
            if (queryCount > 0) {
                const struct section_64 *sects =
                    (const struct section_64 *)(cmdPtr + sizeof(struct segment_command_64));
                if ((uint64_t)seg->nsects * sizeof(struct section_64) <=
                    lc->cmdsize - sizeof(struct segment_command_64)) {
                    for (uint32_t q = 0; q < queryCount; q++) {
                        if (queries[q].found || strncmp(seg->segname, queries[q].segName, sizeof(seg->segname)) != 0) {
                            continue;
                        }
                        for (uint32_t s = 0; s < seg->nsects; s++) {
                            if (strncmp(sects[s].sectname, queries[q].sectName, sizeof(sects[s].sectname)) == 0) {
                                queries[q].addr = (uintptr_t)sects[s].addr;  // slid after the loop
                                queries[q].size = (uintptr_t)sects[s].size;
                                queries[q].found = true;
                                break;
                            }
                        }
                    }
                }
            }

            // Store segments with actual file content (exclude __PAGEZERO)
            if (seg->vmsize > 0 && seg->filesize > 0) {
                uintptr_t segStart = (uintptr_t)seg->vmaddr;
                uintptr_t segEnd = segStart + (uintptr_t)seg->vmsize;
                if (segStart < minAddr) minAddr = segStart;
                if (segEnd > maxAddr) maxAddr = segEnd;
                if (outGeometry->segmentCount < KSBIC_MAX_SEGMENTS_PER_IMAGE) {
                    outGeometry->segments[outGeometry->segmentCount].start = segStart;
                    outGeometry->segments[outGeometry->segmentCount].end = segEnd;
                    outGeometry->segmentCount++;
                }
            }
        }
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *ucmd = (const struct uuid_command *)cmdPtr;
            outGeometry->uuid = ucmd->uuid;
        }
        // LC_ID_DYLIB carries the version triple reports record for the image.
        if (lc->cmd == LC_ID_DYLIB && lc->cmdsize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dcmd = (const struct dylib_command *)cmdPtr;
            outGeometry->dylibVersion = dcmd->dylib.current_version;
        }
        cmdPtr += lc->cmdsize;
    }

    // Apply the slide now that __TEXT has been seen.
    const uintptr_t slide = outGeometry->slide;
    for (uint8_t i = 0; i < outGeometry->segmentCount; i++) {
        outGeometry->segments[i].start += slide;
        outGeometry->segments[i].end += slide;
    }
    for (uint32_t q = 0; q < queryCount; q++) {
        if (queries[q].found) {
            queries[q].addr += slide;
        }
    }
    outGeometry->startAddress = (minAddr == UINTPTR_MAX) ? 0 : (minAddr + slide);
    outGeometry->endAddress = (maxAddr == 0) ? 0 : (maxAddr + slide);
}

// The 32-bit sibling of walkLoadCommands64, for MH_MAGIC images (arm64_32 on watchOS).
// Keep the two in lockstep: same bounds discipline, same geometry, same query handling.
// Async-signal-safe (no allocation, no libc beyond strncmp).
static void walkLoadCommands32(const uint8_t *cmds, uint32_t sizeofcmds, uint32_t ncmds, uintptr_t loadAddress,
                               KSMachOSectionQuery *queries, uint32_t queryCount, KSMachOImageGeometry *outGeometry)
{
    memset(outGeometry, 0, sizeof(*outGeometry));

    uintptr_t minAddr = UINTPTR_MAX;
    uintptr_t maxAddr = 0;
    bool foundText = false;
    bool foundLinkedit = false;

    uintptr_t cmdPtr = (uintptr_t)cmds;
    const uintptr_t cmdsEnd = cmdPtr + sizeofcmds;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (cmdPtr + sizeof(struct load_command) > cmdsEnd) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmdsize < sizeof(struct load_command) || cmdPtr + lc->cmdsize > cmdsEnd) {
            break;
        }
        // 32-bit load commands are 4-byte aligned; see the 64-bit walker for why magnitude
        // alone is not enough.
        if (lc->cmdsize % 4 != 0) {
            break;
        }

        if (lc->cmd == LC_SEGMENT && lc->cmdsize >= sizeof(struct segment_command)) {
            const struct segment_command *seg = (const struct segment_command *)cmdPtr;

            // __TEXT gives the slide, which converts vmaddrs to runtime addresses, and its
            // vmsize is the image size in-process reports record.
            if (!foundText && strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0) {
                outGeometry->slide = loadAddress - (uintptr_t)seg->vmaddr;
                outGeometry->textSize = (uintptr_t)seg->vmsize;
                outGeometry->textVMAddr = seg->vmaddr;
                foundText = true;
            }

            // __LINKEDIT gives the segment base for symbol lookups.
            if (!foundLinkedit && strncmp(seg->segname, SEG_LINKEDIT, sizeof(seg->segname)) == 0) {
                outGeometry->segmentBase = (uintptr_t)(seg->vmaddr - seg->fileoff);
                foundLinkedit = true;
            }

            // Match named sections inside this segment; nsects is untrusted, same as the
            // 64-bit walker.
            if (queryCount > 0) {
                const struct section *sects = (const struct section *)(cmdPtr + sizeof(struct segment_command));
                if ((uint64_t)seg->nsects * sizeof(struct section) <= lc->cmdsize - sizeof(struct segment_command)) {
                    for (uint32_t q = 0; q < queryCount; q++) {
                        if (queries[q].found || strncmp(seg->segname, queries[q].segName, sizeof(seg->segname)) != 0) {
                            continue;
                        }
                        for (uint32_t s = 0; s < seg->nsects; s++) {
                            if (strncmp(sects[s].sectname, queries[q].sectName, sizeof(sects[s].sectname)) == 0) {
                                queries[q].addr = (uintptr_t)sects[s].addr;  // slid after the loop
                                queries[q].size = (uintptr_t)sects[s].size;
                                queries[q].found = true;
                                break;
                            }
                        }
                    }
                }
            }

            // Store segments with actual file content (exclude __PAGEZERO)
            if (seg->vmsize > 0 && seg->filesize > 0) {
                uintptr_t segStart = (uintptr_t)seg->vmaddr;
                uintptr_t segEnd = segStart + (uintptr_t)seg->vmsize;
                if (segStart < minAddr) minAddr = segStart;
                if (segEnd > maxAddr) maxAddr = segEnd;
                if (outGeometry->segmentCount < KSBIC_MAX_SEGMENTS_PER_IMAGE) {
                    outGeometry->segments[outGeometry->segmentCount].start = segStart;
                    outGeometry->segments[outGeometry->segmentCount].end = segEnd;
                    outGeometry->segmentCount++;
                }
            }
        }
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *ucmd = (const struct uuid_command *)cmdPtr;
            outGeometry->uuid = ucmd->uuid;
        }
        // LC_ID_DYLIB carries the version triple reports record for the image.
        if (lc->cmd == LC_ID_DYLIB && lc->cmdsize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dcmd = (const struct dylib_command *)cmdPtr;
            outGeometry->dylibVersion = dcmd->dylib.current_version;
        }
        cmdPtr += lc->cmdsize;
    }

    // Apply the slide now that __TEXT has been seen.
    const uintptr_t slide = outGeometry->slide;
    for (uint8_t i = 0; i < outGeometry->segmentCount; i++) {
        outGeometry->segments[i].start += slide;
        outGeometry->segments[i].end += slide;
    }
    for (uint32_t q = 0; q < queryCount; q++) {
        if (queries[q].found) {
            queries[q].addr += slide;
        }
    }
    outGeometry->startAddress = (minAddr == UINTPTR_MAX) ? 0 : (minAddr + slide);
    outGeometry->endAddress = (maxAddr == 0) ? 0 : (maxAddr + slide);
}

// Walk either flavor of header into geometry. Returns false when the magic is neither
// MH_MAGIC_64 nor MH_MAGIC (a corrupt or byte-swapped header).
static bool walkImageGeometry(const struct mach_header *header, KSMachOSectionQuery *queries, uint32_t queryCount,
                              KSMachOImageGeometry *outGeometry)
{
    const uintptr_t loadAddr = (uintptr_t)header;
    if (header->magic == MH_MAGIC_64) {
        const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
        walkLoadCommands64((const uint8_t *)(header64 + 1), header64->sizeofcmds, header64->ncmds, loadAddr, queries,
                           queryCount, outGeometry);
        return true;
    }
    if (header->magic == MH_MAGIC) {
        walkLoadCommands32((const uint8_t *)(header + 1), header->sizeofcmds, header->ncmds, loadAddr, queries,
                           queryCount, outGeometry);
        return true;
    }
    return false;
}

// Test seam: run the load-command walker over a (possibly synthetic) header and report the
// recovered geometry. Lets tests exercise the 32-bit walker, which real images on a 64-bit
// test host never reach. A non-NULL segName/sectName also runs one section query.
bool ksbic_testcode_walkImageGeometry(const struct mach_header *header, const char *segName, const char *sectName,
                                      uintptr_t *outSlide, uintptr_t *outSegmentBase, uint8_t *outSegmentCount,
                                      bool *outHasUUID, uintptr_t *outSectionAddr)
{
    KSMachOSectionQuery query = { .segName = segName, .sectName = sectName };
    const bool hasQuery = segName != NULL && sectName != NULL;
    KSMachOImageGeometry geometry;
    if (!walkImageGeometry(header, hasQuery ? &query : NULL, hasQuery ? 1 : 0, &geometry)) {
        return false;
    }
    if (outSlide) *outSlide = geometry.slide;
    if (outSegmentBase) *outSegmentBase = geometry.segmentBase;
    if (outSegmentCount) *outSegmentCount = geometry.segmentCount;
    if (outHasUUID) *outHasUUID = geometry.uuid != NULL;
    if (outSectionAddr) *outSectionAddr = query.found ? query.addr : 0;
    return true;
}

intptr_t ksbic_getImageSlide(const struct mach_header *header)
{
    if (header == NULL) {
        return 0;
    }
    KSMachOImageGeometry geometry;
    if (!walkImageGeometry(header, NULL, 0, &geometry)) {
        return 0;
    }
    return (intptr_t)geometry.slide;
}

// Cache unwind section pointers for a live (in-process) image using getsectiondata().
// getsectiondata() correctly handles images in the dyld shared cache and is
// async-signal-safe on Apple platforms (its only non-trivial call is strncmp,
// which is async-signal-safe on Apple platforms).
// Returns true if the entry has valid segments.
static bool populateUnwindSections(const struct mach_header *header, const char *name, KSBinaryImageRange *entry)
{
    // Only the trace log below reads name, and that compiles out below TRACE. Marking the
    // parameter unused instead would then fail the verbose build, which does read it.
    (void)name;

    entry->unwindInfo.header = header;
    entry->unwindInfo.slide = entry->slide;

    unsigned long unwindSectionSize = 0;
    entry->unwindInfo.unwindInfo =
        getsectiondata((const mach_header_t *)header, SEG_TEXT, "__unwind_info", &unwindSectionSize);
    entry->unwindInfo.unwindInfoSize = (size_t)unwindSectionSize;
    entry->unwindInfo.hasCompactUnwind = (entry->unwindInfo.unwindInfo != NULL && unwindSectionSize > 0);

    unsigned long ehFrameSize = 0;
    entry->unwindInfo.ehFrame = getsectiondata((const mach_header_t *)header, SEG_TEXT, "__eh_frame", &ehFrameSize);
    entry->unwindInfo.ehFrameSize = (size_t)ehFrameSize;
    entry->unwindInfo.hasEhFrame = (entry->unwindInfo.ehFrame != NULL && ehFrameSize > 0);

    KSLOG_TRACE("Cached image %s: unwind=%p(%zu) eh_frame=%p(%zu)", name ? name : "<unknown>",
                entry->unwindInfo.unwindInfo, entry->unwindInfo.unwindInfoSize, entry->unwindInfo.ehFrame,
                entry->unwindInfo.ehFrameSize);

    return (entry->segmentCount > 0);
}

// Populate a cache entry with image info including segment ranges.
// Returns true if the image has valid segments, false otherwise.
static bool populateCacheEntry(const struct mach_header *header, const char *name, KSBinaryImageRange *entry)
{
    *entry = (KSBinaryImageRange) {
        .header = header,
        .name = name,
    };

    if (header == NULL) {
        return false;
    }

    KSMachOImageGeometry geometry;
    if (!walkImageGeometry(header, NULL, 0, &geometry)) {
        return false;
    }

    entry->slide = geometry.slide;
    entry->segmentBase = geometry.segmentBase;
    entry->startAddress = geometry.startAddress;
    entry->endAddress = geometry.endAddress;
    entry->segmentCount = geometry.segmentCount;
    memcpy(entry->segments, geometry.segments, sizeof(entry->segments));
    // The walked buffer is the live mapped header, so the LC_UUID bytes are readable here.
    entry->hasUUID = geometry.uuid != NULL;
    if (entry->hasUUID) {
        memcpy(entry->uuid, geometry.uuid, sizeof(entry->uuid));
    }

    // 32-bit images have no unwind sections to find (compact unwind and eh_frame are
    // 64-bit-only here); populateUnwindSections simply finds nothing for them.
    return populateUnwindSections(header, name, entry);
}

// The simulator's own dyld, NULL anywhere else. Kept apart from the cache, whose entries a flush drops
// and a holder locks away, and complete, so that a miss can answer from it without parsing the image.
static _Atomic(const KSBinaryImageRange *) g_simulatorDyld = NULL;

// Linear scan through dyld images to find one containing the address.
// If outEntry is provided, populates it with full image info for caching.
static const struct mach_header *linearScanForAddress(uintptr_t address, KSBinaryImageRange *outEntry)
{
    // The simulator's dyld goes before the list, not after it like the host's. A thread sampled inside
    // a dlopen has dozens of frames in it, and can be suspended while its notifier holds the cache,
    // which sends every one of them here. After the list, each would cost a scan of every image.
    const KSBinaryImageRange *simulatorDyld = atomic_load(&g_simulatorDyld);
    if (simulatorDyld != NULL && addressInCachedSegments(simulatorDyld, address)) {
        if (outEntry) {
            *outEntry = *simulatorDyld;
        }
        return simulatorDyld->header;
    }

    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);

    KSBinaryImageRange tempEntry = { 0 };
    for (uint32_t i = 0; images != NULL && i < count; i++) {
        const struct mach_header *header = images[i].imageLoadAddress;
        if (header == NULL) {
            continue;
        }

        // Populate entry with segment info
        if (!populateCacheEntry(header, images[i].imageFilePath, &tempEntry)) {
            continue;
        }

        // Check if address is in any segment of this image
        // This is critical for dyld shared cache where segments from different images can be interleaved
        if (addressInCachedSegments(&tempEntry, address)) {
            if (outEntry) {
                *outEntry = tempEntry;
            }
            return header;
        }
    }

    // dyld is not in its own infoArray. ksbic_init caches it, but a flush empties the cache, so
    // the miss path has to be able to find it again or dyld frames go unresolved for the run.
    const struct mach_header *dyld = ksbic_getDyldHeader();
    if (dyld != NULL && populateCacheEntry(dyld, ksbic_getDyldPath(), &tempEntry) &&
        addressInCachedSegments(&tempEntry, address)) {
        if (outEntry) {
            *outEntry = tempEntry;
        }
        return dyld;
    }

    return NULL;
}

// How dyld publishes its image list. Two generations are in our support range and they differ in
// where the change stamp lands:
//
// dyld-1378 (macOS 15 era), ExternallyViewableState::addImages / removeImages, same on load and
// unload: infoArray = NULL; the NEW infoArrayChangeTimestamp (last line of activateAtlas); rebuild
// the vector in place; infoArrayCount; the same stamp again; infoArray. infoArray and the stamp are
// std::atomic inside dyld (release stores); infoArrayCount is a plain store.
//
// dyld-941 (macOS 12 / iOS 15, the deployment floor), DebuggerSupport.cpp: on an add, infoArray =
// NULL; push_back (which can reallocate and free the old buffer); infoArrayCount; the stamp;
// infoArray. On a removal, infoArray = NULL; erase; infoArrayCount; infoArray; the UUID array; the
// stamp LAST.
//
// So the stamp brackets the count and the pointer on neither generation, and no single order of
// loads is right for both: count-before-pointer accepts the old count with dyld-1378's new
// pointer, pointer-before-count accepts dyld-941's new count with the old (possibly freed) pointer.
// ksbic_getImages therefore reads all three fields twice and accepts only an identical pair with a
// non-NULL pointer. Entries ARE removed on unload (dlclose of a pure C/C++ dylib the app loaded
// itself), so a reader that pairs a pointer with a count from a different version walks off the
// end or misses entries. The struct lives in dyld's own image and is always mapped: no syscall,
// safe in a handler.
//
// What stays open, all accepted: dyld-1378 rewrites the array in place (it frees the buffer only
// when the list outgrows it), so a rebuild landing inside a handler's walk can shift or tear an
// entry under it; a handler already walking an image when dyld unmaps it; and, on arm64, a plain
// count store becoming visible before the release store that precedes it in dyld's sequence, so
// that both snapshots see a count from the next version with this version's pointer. Each needs
// the event to land in the nanoseconds between a check and its use, and no reader-side order
// closes the last one.

// Atomic so test-only `ksbic_resetCache` can NULL the pointer without racing
// concurrent readers (getImages, getAppHeader, etc.). The pointer itself is
// the only thing that races; the dyld struct it points to is managed by dyld.
static _Atomic(struct dyld_all_image_infos *) g_all_image_infos = NULL;

// The real struct from task_info, kept so a test can swap in a fake and then restore.
static struct dyld_all_image_infos *g_realAllImageInfos = NULL;
// Test seam: when non-NULL, ksbic_init uses this instead of task_info.
static _Atomic(struct dyld_all_image_infos *) g_allImageInfosOverride = NULL;
// Test seam: called after each of ksbic_getImages' four loads with the step index (0..3), so a
// test can play a dyld rebuild between two loads. One NULL check per load otherwise.
typedef void (*ksbic_imageListLoadHook)(int step);
static _Atomic(ksbic_imageListLoadHook) g_imageListLoadHook = NULL;
static inline void imageListLoadStep(int step)
{
    ksbic_imageListLoadHook hook = atomic_load_explicit(&g_imageListLoadHook, memory_order_relaxed);
    if (hook != NULL) {
        hook(step);
    }
}

// Attempts before ksbic_getImages gives up on a list that keeps changing under it.
#ifndef KSBIC_IMAGE_LIST_READ_ATTEMPTS
#define KSBIC_IMAGE_LIST_READ_ATTEMPTS 3
#endif

// Original dyld notifier that we chain to after our processing
static dyld_image_notifier g_original_notifier = NULL;

// User-registered callbacks (atomic for thread safety)
static _Atomic(ksbic_imageCallback) g_image_added_callback = NULL;
static _Atomic(ksbic_imageRemovedCallback) g_image_removed_callback = NULL;

void ksbic_registerForImageAdded(ksbic_imageCallback callback) { atomic_store(&g_image_added_callback, callback); }

void ksbic_registerForImageRemoved(ksbic_imageRemovedCallback callback)
{
    atomic_store(&g_image_removed_callback, callback);
}

// Forward declaration for use in dyld notifier
static int32_t findByHeader(const KSBinaryImageRangeCache *cache, const struct mach_header *header);

/**
 * The body of our dyld image notifier. Runs on the thread doing the dlopen or dlclose, under
 * dyld's loader lock, so it must never wait on the cache.
 *
 * Additions pre-populate the cache so unwind info is there without a miss in a handler.
 *
 * Removals evict. dyld announces a removal (RuntimeState::notifyUnload) before it unmaps the
 * image and frees the Loader whose path backs imageFilePath (removeLoaders), so at this point
 * the image is still mapped and every pointer we cached into it is about to dangle. Most
 * images are never unloaded (shared cache, ObjC or Swift content, anything the main executable
 * links), but a plain C or C++ dylib the app dlopened itself is, and a plugin host crashing on a
 * call into a closed plugin is exactly the report that would walk the stale entry.
 */
static void handleImageNotification(enum dyld_image_mode mode, uint32_t infoCount, const struct dyld_image_info info[])
{
    if (mode == dyld_image_removing) {
        KSLOG_DEBUG("dyld notifier: %u images removing", infoCount);

        KSBinaryImageRangeCache *cache = acquireCache();
        if (cache != NULL) {
            for (uint32_t i = 0; i < infoCount; i++) {
                int32_t idx = findByHeader(cache, info[i].imageLoadAddress);
                if (idx >= 0) {
                    removeCacheEntry(cache, idx);
                }
            }
            atomic_store(&g_cache_ptr, cache);
        } else {
            // A holder may have the stale entry in hand, or add it before releasing. Flushing on
            // the next acquire trades one cold cache for that race.
            atomic_store(&g_flushPending, true);
        }

        ksbic_imageRemovedCallback callback = atomic_load(&g_image_removed_callback);
        if (callback != NULL) {
            for (uint32_t i = 0; i < infoCount; i++) {
                callback(info[i].imageLoadAddress);
            }
        }
        return;
    }

    if (mode == dyld_image_adding) {
        KSLOG_DEBUG("dyld notifier: %u images added", infoCount);

        // Pre-populate cache so data is available immediately during crash handling.
        KSBinaryImageRangeCache *cache = acquireCache();
        if (cache != NULL) {
            // No capacity guard on the loop: the replacement below must run even when the cache is
            // full, and insertSortedCacheEntry already refuses to grow past the limit.
            for (uint32_t i = 0; i < infoCount; i++) {
                const struct mach_header *header = info[i].imageLoadAddress;
                const char *name = info[i].imageFilePath;

                // dyld only announces newly mapped images, so whatever is already here for this
                // header is either a stale entry for the previous image at that address or an
                // identical one a miss inserted after dyld published the new list. Replace it either way.
                int32_t existing = findByHeader(cache, header);
                if (existing >= 0) {
                    removeCacheEntry(cache, existing);
                }

                KSBinaryImageRange newEntry;
                if (populateCacheEntry(header, name, &newEntry)) {
                    insertSortedCacheEntry(cache, &newEntry);
                }
            }
            atomic_store(&g_cache_ptr, cache);
        }

        ksbic_imageCallback callback = atomic_load(&g_image_added_callback);
        if (callback != NULL) {
            for (uint32_t i = 0; i < infoCount; i++) {
                const struct mach_header *header = info[i].imageLoadAddress;
                intptr_t slide = ksbic_getImageSlide(header);
                callback(header, slide);
            }
        }
    }
}

static void ksbic_dyld_image_notifier(enum dyld_image_mode mode, uint32_t infoCount,
                                      const struct dyld_image_info info[])
{
    handleImageNotification(mode, infoCount, info);

    // Chain to the original notifier if one was installed
    dyld_image_notifier original = g_original_notifier;
    if (original != NULL) {
        original(mode, infoCount, info);
    }
}

#if TARGET_OS_SIMULATOR
// What g_simulatorDyld points to. The first init fills it before it publishes the pointer. Lookups read
// it without a lock, so nothing may write to it after that: a later init keeps it as it is.
static KSBinaryImageRange g_simulatorDyldStorage;

// Finds dyld_sim by walking the process's memory regions. It is mapped by the host's dyld, which puts it
// in infoArray in dyld-1241 and earlier, and not in dyld-1284 and later. Asking dyld for it would take
// dyld's locks, which is not allowed here (.github/instructions/dyld.instructions.md).
//
// Runs at init only. It makes one kernel call per region, and dyld_sim is among the first few dozen.
static const struct mach_header *findSimulatorDyld(const struct mach_header *hostDyld)
{
    vm_address_t address = 0;
    while (true) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (vm_region_64(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count,
                         &object) != KERN_SUCCESS) {
            return NULL;
        }

        const vm_prot_t readExecute = VM_PROT_READ | VM_PROT_EXECUTE;
        const mach_header_t *candidate = (const mach_header_t *)address;
        mach_header_t header;
        // Any region can come up here, so the header is copied out rather than read in place. Once it
        // says MH_DYLINKER the region is a mapped image and its load commands can be read directly.
        if ((info.protection & readExecute) == readExecute && (const struct mach_header *)candidate != hostDyld &&
            ksmem_copySafely(candidate, &header, sizeof(header)) && header.magic == MH_MAGIC_64 &&
            header.filetype == MH_DYLINKER && sizeof(header) + header.sizeofcmds <= size) {
            const struct build_version_command *build =
                (const struct build_version_command *)ksmacho_getCommandByTypeFromHeader(candidate, LC_BUILD_VERSION);
            // The host's dyld is built for macOS, so a second mapping of it is not mistaken for this one.
            if (build != NULL && build->platform != PLATFORM_MACOS) {
                return (const struct mach_header *)candidate;
            }
        }
        address += size;
    }
}

static void prepareSimulatorDyld(const struct mach_header *hostDyld)
{
    if (atomic_load(&g_simulatorDyld) != NULL) {
        return;
    }
    const struct mach_header *header = findSimulatorDyld(hostDyld);
    if (header == NULL) {
        return;
    }

    // A host that lists it gives its full path. The image itself does not help: its LC_ID_DYLINKER
    // says /usr/lib/dyld, the same as the host's.
    const char *path = NULL;
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    for (uint32_t i = 0; images != NULL && i < count && path == NULL; i++) {
        if (images[i].imageLoadAddress == header) {
            path = images[i].imageFilePath;
        }
    }

    if (populateCacheEntry(header, path != NULL ? path : "/usr/lib/dyld_sim", &g_simulatorDyldStorage)) {
        atomic_store(&g_simulatorDyld, &g_simulatorDyldStorage);
    }
}
#endif

void ksbic_init(void)
{
    KSLOG_DEBUG("Initializing binary image cache");

    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_allImageInfosOverride, memory_order_relaxed);
    if (allInfo == NULL) {
        struct task_dyld_info dyld_info;
        mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
        kern_return_t err = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyld_info, &count);
        if (err != KERN_SUCCESS) {
            KSLOG_ERROR("Failed to acquire TASK_DYLD_INFO. We won't have access to binary images.");
            return;
        }
        allInfo = (struct dyld_all_image_infos *)dyld_info.all_image_info_addr;
        g_realAllImageInfos = allInfo;
    }
    atomic_store_explicit(&g_all_image_infos, allInfo, memory_order_relaxed);

    // Initialize the address range cache
    g_cache_storage.count = 0;
    atomic_store(&g_flushPending, false);

    // Cache the first image: the main executable, almost certainly in every backtrace. In a simulator with
    // an older host and runtime it is dyld_sim.
    uint32_t imageCount = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&imageCount);
    if (images != NULL && imageCount > 0 && images[0].imageLoadAddress != NULL) {
        KSBinaryImageRange mainEntry;
        if (populateCacheEntry(images[0].imageLoadAddress, images[0].imageFilePath, &mainEntry)) {
            insertSortedCacheEntry(&g_cache_storage, &mainEntry);
        }
    }

    // Cache dyld's own image: it is not in the infoArray.
    if (allInfo->dyldImageLoadAddress != NULL) {
        KSBinaryImageRange dyldEntry;
        if (populateCacheEntry(allInfo->dyldImageLoadAddress, ksbic_getDyldPath(), &dyldEntry)) {
            insertSortedCacheEntry(&g_cache_storage, &dyldEntry);
        }
    }

#if TARGET_OS_SIMULATOR
    prepareSimulatorDyld(allInfo->dyldImageLoadAddress);
    const KSBinaryImageRange *simulatorDyld = atomic_load(&g_simulatorDyld);
    if (simulatorDyld != NULL && findByHeader(&g_cache_storage, simulatorDyld->header) < 0) {
        insertSortedCacheEntry(&g_cache_storage, simulatorDyld);
    }
#endif

    atomic_store(&g_cache_ptr, &g_cache_storage);

    // Install our dyld image notifier to track image loading/unloading.
    // Save the original notifier so we can chain to it.
    // Only install if not already installed (avoid caching our own notifier on re-init).
    if (allInfo->notification != ksbic_dyld_image_notifier) {
        g_original_notifier = allInfo->notification;
        allInfo->notification = ksbic_dyld_image_notifier;
        KSLOG_DEBUG("Installed dyld image notifier (original=%p)", (void *)g_original_notifier);
    }
}

const ks_dyld_image_info *ksbic_getImages(uint32_t *count)
{
    if (count) {
        *count = 0;
    }
    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_all_image_infos, memory_order_relaxed);
    if (allInfo == NULL) {
        KSLOG_ERROR("Cannot access binary images");
        return NULL;
    }
    // Read the three fields twice and accept only an identical pair with a non-NULL pointer. See the
    // comment at g_all_image_infos: the stamp's position in dyld's write sequence differs between
    // dyld generations, so no single load order brackets the count and the pointer on every
    // supported OS. A rebuild landing inside either read NULLs the pointer or changes the count, and
    // the two snapshots differ. Six loads, no syscall, safe in a handler.
    for (int attempt = 0; attempt < KSBIC_IMAGE_LIST_READ_ATTEMPTS; attempt++) {
        uint64_t stamp1 = __atomic_load_n(&allInfo->infoArrayChangeTimestamp, __ATOMIC_ACQUIRE);
        imageListLoadStep(0);
        const struct dyld_image_info *images1 = __atomic_load_n(&allInfo->infoArray, __ATOMIC_ACQUIRE);
        imageListLoadStep(1);
        uint32_t count1 = __atomic_load_n(&allInfo->infoArrayCount, __ATOMIC_ACQUIRE);
        imageListLoadStep(2);
        uint64_t stamp2 = __atomic_load_n(&allInfo->infoArrayChangeTimestamp, __ATOMIC_ACQUIRE);
        imageListLoadStep(3);
        const struct dyld_image_info *images2 = __atomic_load_n(&allInfo->infoArray, __ATOMIC_ACQUIRE);
        imageListLoadStep(4);
        uint32_t count2 = __atomic_load_n(&allInfo->infoArrayCount, __ATOMIC_ACQUIRE);
        imageListLoadStep(5);
        if (images1 != NULL && images1 == images2 && count1 == count2 && stamp1 == stamp2) {
            if (count) {
                *count = count1;
            }
            return (ks_dyld_image_info *)images1;
        }
    }
    // NULL means dyld is mid-rebuild ("come back later" per dyld_images.h); differing snapshots on
    // every attempt mean it kept rebuilding. Either way the caller gets no list, as before.
    KSLOG_ERROR("dyld_all_image_infos->infoArray is being modified; no image list available");
    return NULL;
}

const struct mach_header *ksbic_getAppHeader(void)
{
    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_all_image_infos, memory_order_relaxed);
    if (allInfo == NULL) {
        return NULL;
    }
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    if (images == NULL || count == 0) {
        return NULL;
    }
    return images[0].imageLoadAddress;
}

const struct mach_header *ksbic_getDyldHeader(void)
{
    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_all_image_infos, memory_order_relaxed);
    if (allInfo == NULL) {
        return NULL;
    }
    return allInfo->dyldImageLoadAddress;
}

const char *ksbic_getDyldPath(void)
{
    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_all_image_infos, memory_order_relaxed);
    if (allInfo != NULL && allInfo->dyldPath != NULL) {
        return allInfo->dyldPath;
    }
    // dyldPath requires version 15 of the struct (macOS 10.12, iOS 10.0).
    // Fall back to the well-known path on older systems.
    return "/usr/lib/dyld";
}

const struct mach_header *ksbic_getSimulatorDyldHeader(void)
{
    const KSBinaryImageRange *simulatorDyld = atomic_load(&g_simulatorDyld);
    return simulatorDyld != NULL ? simulatorDyld->header : NULL;
}

const char *ksbic_getSimulatorDyldPath(void)
{
    const KSBinaryImageRange *simulatorDyld = atomic_load(&g_simulatorDyld);
    return simulatorDyld != NULL ? simulatorDyld->name : NULL;
}

// For testing purposes only. Used with extern in test files.
// Test seam: lower (or restore) the cache's effective capacity so the cache-full branch becomes
// reachable. Pass 0 to restore the compile-time capacity.
//
// Also trims what is already cached down to the new capacity, because that branch is reached
// only on a cache MISS against a full cache: merely capping growth would leave the pre-populated
// entries in place and every real address would still be answered from them. Trimming keeps the
// remaining entries sorted, so lookups against them behave normally.
void ksbic_testcode_setMaxCacheEntries(uint32_t maxEntries)
{
    // Clamped, not just defaulted: the backing array is fixed at KSBIC_MAX_CACHE_ENTRIES, and
    // the readers treat this value as the array's capacity. A larger one would let
    // insertSortedCacheEntry run count off the end of g_cache_storage.entries.
    uint32_t newMax = maxEntries == 0 ? KSBIC_MAX_CACHE_ENTRIES : maxEntries;
    if (newMax > KSBIC_MAX_CACHE_ENTRIES) {
        newMax = KSBIC_MAX_CACHE_ENTRIES;
    }
    atomic_store_explicit(&g_maxCacheEntries, newMax, memory_order_relaxed);

    KSBinaryImageRangeCache *cache = acquireCache();
    if (cache != NULL) {
        if (cache->count > newMax) {
            cache->count = newMax;
        }
        atomic_store(&g_cache_ptr, cache);
    }
}

// Test seam: point the cache at a fake dyld_all_image_infos. NULL clears the override and
// restores the real struct; the test re-inits afterwards.
void ksbic_testcode_setAllImageInfos(struct dyld_all_image_infos *infos)
{
    atomic_store_explicit(&g_allImageInfosOverride, infos, memory_order_relaxed);
    atomic_store_explicit(&g_all_image_infos, infos != NULL ? infos : g_realAllImageInfos, memory_order_relaxed);
}

// Test seam: see g_imageListLoadHook.
void ksbic_testcode_setImageListLoadHook(ksbic_imageListLoadHook hook)
{
    atomic_store_explicit(&g_imageListLoadHook, hook, memory_order_relaxed);
}

// Test seam: drive the notifier body directly. Never chains to dyld's own notifier, which
// would tell dyld about images it has never heard of.
void ksbic_testcode_notify(enum dyld_image_mode mode, uint32_t infoCount, const struct dyld_image_info *info)
{
    handleImageNotification(mode, infoCount, info);
}

// Test seams: hold the cache the way a handler does, so a test can land a notification while it
// is busy. The holder is a file static because the test cannot see the cache type.
static KSBinaryImageRangeCache *g_heldCache = NULL;
void ksbic_testcode_holdCache(void) { g_heldCache = acquireCache(); }
void ksbic_testcode_releaseCache(void)
{
    if (g_heldCache != NULL) {
        atomic_store(&g_cache_ptr, g_heldCache);
        g_heldCache = NULL;
    }
}

uint32_t ksbic_testcode_cacheCount(void)
{
    KSBinaryImageRangeCache *cache = acquireCache();
    if (cache == NULL) {
        return 0;
    }
    uint32_t count = cache->count;
    atomic_store(&g_cache_ptr, cache);
    return count;
}

void ksbic_resetCache(void)
{
    // Restore the original dyld notifier before resetting
    struct dyld_all_image_infos *allInfo = atomic_load_explicit(&g_all_image_infos, memory_order_relaxed);
    if (allInfo != NULL && allInfo->notification == ksbic_dyld_image_notifier) {
        allInfo->notification = g_original_notifier;
    }
    g_original_notifier = NULL;
    atomic_store_explicit(&g_all_image_infos, NULL, memory_order_relaxed);
    // Lets the next init write the entry again, so nothing may be looking up images during a reset.
    atomic_store(&g_simulatorDyld, NULL);

    // Acquire exclusive access to the cache before resetting
    KSBinaryImageRangeCache *cache = acquireCache();
    if (cache != NULL) {
        cache->count = 0;
        atomic_store(&g_cache_ptr, cache);
    } else {
        // Cache is in use by another thread - reset storage directly
        // and restore pointer (the other thread will see stale data but
        // that's acceptable for a reset operation)
        g_cache_storage.count = 0;
        atomic_store(&g_flushPending, false);
        atomic_store(&g_cache_ptr, &g_cache_storage);
    }
}

const struct mach_header *ksbic_findImageForAddress(uintptr_t address, uintptr_t *outSlide, const char **outName)
{
    return ksbic_getImageDetailsForAddress(address, outSlide, NULL, outName);
}

const struct mach_header *ksbic_getImageDetailsForAddress(uintptr_t address, uintptr_t *outSlide,
                                                          uintptr_t *outSegmentBase, const char **outName)
{
    // Try to acquire exclusive access to the cache
    KSBinaryImageRangeCache *cache = acquireCache();

    if (cache != NULL) {
        // SUCCESS: We have exclusive access to the cache

        int32_t idx = findEntryForAddress(cache->entries, cache->count, sizeof(cache->entries[0]), address);
        if (idx >= 0) {
            // Cache hit - found the image
            const KSBinaryImageRange *entry = &cache->entries[idx];
            if (outSlide) *outSlide = entry->slide;
            if (outSegmentBase) *outSegmentBase = entry->segmentBase;
            if (outName) *outName = entry->name;
            const struct mach_header *result = entry->header;

            // Release the cache
            atomic_store(&g_cache_ptr, cache);
            return result;
        }

        // Cache miss - do linear scan
        KSBinaryImageRange newEntry;
        const struct mach_header *header = linearScanForAddress(address, &newEntry);

        if (header != NULL && cache->count < maxCacheEntries()) {
            // Add to cache maintaining sorted order
            insertSortedCacheEntry(cache, &newEntry);
        }

        if (header != NULL) {
            if (outSlide) *outSlide = newEntry.slide;
            if (outSegmentBase) *outSegmentBase = newEntry.segmentBase;
            if (outName) *outName = newEntry.name;
        } else {
            if (outSlide) *outSlide = 0;
            if (outSegmentBase) *outSegmentBase = 0;
            if (outName) *outName = NULL;
        }

        // Release the cache
        atomic_store(&g_cache_ptr, cache);
        return header;
    } else {
        // FAILED: Cache is in use by another caller
        // Fall back to linear scan without caching
        KSBinaryImageRange entry;
        const struct mach_header *header = linearScanForAddress(address, &entry);

        if (header != NULL) {
            if (outSlide) *outSlide = entry.slide;
            if (outSegmentBase) *outSegmentBase = entry.segmentBase;
            if (outName) *outName = entry.name;
        } else {
            if (outSlide) *outSlide = 0;
            if (outSegmentBase) *outSegmentBase = 0;
            if (outName) *outName = NULL;
        }
        return header;
    }
}

// Find cache entry by header pointer. Returns index or -1 if not found.
static int32_t findByHeader(const KSBinaryImageRangeCache *cache, const struct mach_header *header)
{
    for (uint32_t i = 0; i < cache->count; i++) {
        if (cache->entries[i].header == header) {
            return (int32_t)i;
        }
    }
    return -1;
}

bool ksbic_getUnwindInfoForHeader(const struct mach_header *header, KSBinaryImageUnwindInfo *outInfo)
{
    if (header == NULL) {
        return false;
    }

    KSBinaryImageRangeCache *cache = acquireCache();

    if (cache != NULL) {
        int32_t idx = findByHeader(cache, header);
        if (idx >= 0) {
            if (outInfo) {
                *outInfo = cache->entries[idx].unwindInfo;
            }
            atomic_store(&g_cache_ptr, cache);
            return true;
        }

        atomic_store(&g_cache_ptr, cache);
    }

    // A miss answers from the header but does not insert. Only dyld's list and dyld's notifier put
    // images in the cache: a header the caller holds may be an image dyld has already announced
    // as removed, and an entry inserted here would outlive its unmap with nothing left to evict it.
    KSBinaryImageRange entry;
    if (populateCacheEntry(header, NULL, &entry)) {
        if (outInfo) {
            *outInfo = entry.unwindInfo;
        }
        return true;
    }
    return false;
}

bool ksbic_getUnwindInfoForAddress(uintptr_t address, KSBinaryImageUnwindInfo *outInfo)
{
    KSBinaryImageRangeCache *cache = acquireCache();

    if (cache != NULL) {
        int32_t idx = findEntryForAddress(cache->entries, cache->count, sizeof(cache->entries[0]), address);
        if (idx >= 0) {
            if (outInfo) {
                *outInfo = cache->entries[idx].unwindInfo;
            }
            atomic_store(&g_cache_ptr, cache);
            return true;
        }

        // Cache miss: populate and add
        // Answering the lookup and caching the answer are separate concerns, as in
        // ksbic_getImageDetailsForAddress above: a full cache must still fill *outInfo, because
        // callers key off the return value alone. tryCompactUnwindForPC reads an uninitialized
        // KSBinaryImageUnwindInfo the moment this returns true without writing it, then unwinds
        // through a garbage section pointer inside the crash handler.
        KSBinaryImageRange newEntry;
        const struct mach_header *header = linearScanForAddress(address, &newEntry);
        if (header != NULL) {
            if (cache->count < maxCacheEntries()) {
                insertSortedCacheEntry(cache, &newEntry);
            }
            if (outInfo) {
                *outInfo = newEntry.unwindInfo;
            }
        }

        atomic_store(&g_cache_ptr, cache);
        return header != NULL;
    } else {
        // Cache busy: fall back to uncached population
        KSBinaryImageRange entry;
        if (linearScanForAddress(address, &entry) != NULL) {
            if (outInfo) {
                *outInfo = entry.unwindInfo;
            }
            return true;
        }
        return false;
    }
}

// Copies out of the entry rather than handing back a pointer into it: entries move when a lower
// address is inserted into the sorted array, so a pointer into an entry is as unstable as one
// into the image.
static bool copyEntryUUID(const KSBinaryImageRange *entry, uint8_t *outUUID)
{
    if (!entry->hasUUID) {
        return false;
    }
    memcpy(outUUID, entry->uuid, sizeof(entry->uuid));
    return true;
}

bool ksbic_copyUUIDForHeader(const struct mach_header *header, uint8_t *outUUID)
{
    if (header == NULL) {
        return false;
    }

    KSBinaryImageRangeCache *cache = acquireCache();

    if (cache != NULL) {
        int32_t idx = findByHeader(cache, header);
        if (idx >= 0) {
            bool found = copyEntryUUID(&cache->entries[idx], outUUID);
            atomic_store(&g_cache_ptr, cache);
            return found;
        }

        atomic_store(&g_cache_ptr, cache);
    }

    // A miss answers from the header but does not insert; see ksbic_getUnwindInfoForHeader.
    KSBinaryImageRange entry;
    if (populateCacheEntry(header, NULL, &entry)) {
        return copyEntryUUID(&entry, outUUID);
    }
    return false;
}

// MARK: - Image Sets (another task's images, or a snapshot of this one's)

// One set entry: the shared geometry plus, for remote sets, the source-task coordinates of the
// unwind sections. Remote sections are copied out of the task lazily on the first lookup that
// hits this image: a backtrace touches a few dozen of the hundreds of images in a process, so
// eager copying would pin several MB of section bytes up front.
typedef struct {
    KSBinaryImageRange range;
    task_t sourceTask;           // MACH_PORT_NULL for local entries (sections already mapped)
    uintptr_t remoteUnwindAddr;  // slid, in sourceTask's address space
    uintptr_t remoteUnwindSize;
    uintptr_t remoteEhAddr;
    uintptr_t remoteEhSize;
    // Resolved independently (each true once its lazy copy ran; both always true for local
    // entries): compact unwind almost always decides a frame, so the often-huge __eh_frame
    // is only copied when a DWARF lookup requests it.
    bool unwindInfoResolved;
    bool ehFrameResolved;
} KSBinaryImageSetEntry;

// A set owns its entries inline via a flexible array. Entries are sorted by start address at
// creation for binary-search lookups. Queried from a single thread (the lazy section copy
// mutates entries), so it needs no locking or the atomic-swap dance the live cache uses. Copied
// section buffers are owned by the set and freed on destroy.
struct KSBinaryImageSet {
    uint32_t count;
    uint32_t ownedCount;              // number of entries in ownedBuffers
    void **ownedBuffers;              // section-byte copies owned by this set, or NULL when none
    KSBinaryImageSetEntry entries[];  // flexible array member, must stay last
};

static int compareSetEntriesByStart(const void *a, const void *b)
{
    const KSBinaryImageSetEntry *ea = (const KSBinaryImageSetEntry *)a;
    const KSBinaryImageSetEntry *eb = (const KSBinaryImageSetEntry *)b;
    if (ea->range.startAddress != eb->range.startAddress) {
        return ea->range.startAddress < eb->range.startAddress ? -1 : 1;
    }
    return 0;
}

// Copy a section's bytes out of `task` into a newly malloc'd buffer. Returns NULL on failure or an
// implausible size. The caller owns the returned buffer.
static void *copySectionFromTask(task_t task, uintptr_t runtimeAddr, uintptr_t size)
{
    const uintptr_t maxSectionSize = 128u * 1024 * 1024;  // generous; real unwind sections are far smaller
    if (size == 0 || size > maxSectionSize) {
        return NULL;
    }
    void *buffer = malloc(size);
    if (buffer == NULL) {
        return NULL;
    }
    if (!ksmem_copySafelyFromTask(task, (const void *)runtimeAddr, buffer, (int)size)) {
        free(buffer);
        return NULL;
    }
    return buffer;
}

// Copy a (64-bit) Mach-O header and its load commands out of `task`. Returns the malloc'd
// load-command buffer (caller frees) or NULL on failure, garbage sizes, or a 32-bit image.
static uint8_t *copyLoadCommandsFromTask(task_t task, uintptr_t loadAddress, struct mach_header_64 *outHeader)
{
    if (!ksmem_copySafelyFromTask(task, (const void *)loadAddress, outHeader, sizeof(*outHeader)) ||
        outHeader->magic != MH_MAGIC_64) {
        return NULL;
    }

    // Sanity-bound the load-command region before allocating, in case the header is garbage.
    const uint32_t maxCmdsSize = 1u << 20;  // 1 MiB; real load-command regions are a few KiB.
    if (outHeader->sizeofcmds == 0 || outHeader->sizeofcmds > maxCmdsSize) {
        return NULL;
    }
    uint8_t *cmds = malloc(outHeader->sizeofcmds);
    if (cmds == NULL) {
        return NULL;
    }
    if (!ksmem_copySafelyFromTask(task, (const void *)(loadAddress + sizeof(struct mach_header_64)), cmds,
                                  (int)outHeader->sizeofcmds)) {
        free(cmds);
        return NULL;
    }
    return cmds;
}

bool ksbic_fillTaskImage(task_t task, uintptr_t loadAddress, KSBinaryImage *outImage)
{
    if (outImage == NULL) {
        return false;
    }
    struct mach_header_64 header;
    uint8_t *cmds = copyLoadCommandsFromTask(task, loadAddress, &header);
    if (cmds == NULL) {
        return false;
    }
    KSMachOImageGeometry geometry;
    walkLoadCommands64(cmds, header.sizeofcmds, header.ncmds, loadAddress, NULL, 0, &geometry);
    free(cmds);
    if (geometry.textSize == 0) {
        return false;
    }

    outImage->address = loadAddress;
    outImage->vmAddress = geometry.textVMAddr;
    outImage->vmAddressSlide = (uint64_t)geometry.slide;
    outImage->size = geometry.textSize;
    // Reports carry the version as a triple; the load command packs it as xxxx.yy.zz in a
    // single 32-bit field, unpacked exactly as ksdl_binaryImageForHeader does in-process.
    outImage->majorVersion = geometry.dylibVersion >> 16;
    outImage->minorVersion = (geometry.dylibVersion >> 8) & 0xff;
    outImage->revisionVersion = geometry.dylibVersion & 0xff;
    return true;
}

bool ksbic_findSectionInTaskImage(task_t task, uintptr_t loadAddress, const char *segName, const char *sectName,
                                  uintptr_t *outRuntimeAddr, uintptr_t *outSize)
{
    struct mach_header_64 header;
    uint8_t *cmds = copyLoadCommandsFromTask(task, loadAddress, &header);
    if (cmds == NULL) {
        return false;
    }

    KSMachOSectionQuery query = { .segName = segName, .sectName = sectName };
    KSMachOImageGeometry geometry;
    walkLoadCommands64(cmds, header.sizeofcmds, header.ncmds, loadAddress, &query, 1, &geometry);
    free(cmds);

    if (!query.found) {
        return false;
    }
    if (outRuntimeAddr != NULL) {
        *outRuntimeAddr = query.addr;
    }
    if (outSize != NULL) {
        *outSize = query.size;
    }
    return true;
}

// Read and parse one image's Mach-O header from a (possibly remote) task, recovering the geometry
// the unwinder needs: slide, segment ranges, and the __unwind_info/__eh_frame section coordinates.
// Copies load commands out of `task` instead of dereferencing a mapped header, so it works against
// another process. 64-bit only. Not async-signal-safe (allocates).
//
// The section bytes themselves are NOT copied here; the entry records their coordinates in the
// source task, and the first set lookup that hits this image copies them (see
// resolveSetEntrySections).
static bool populateEntryFromTask(task_t task, uintptr_t loadAddress, const char *name, KSBinaryImageSetEntry *entry)
{
    *entry = (KSBinaryImageSetEntry) {
        .range = { .header = (const struct mach_header *)loadAddress, .name = name },
        .sourceTask = task,
    };

    struct mach_header_64 header;
    uint8_t *cmds = copyLoadCommandsFromTask(task, loadAddress, &header);
    if (cmds == NULL) {
        // Unreadable, garbage, or a 32-bit image (unsupported when reading another task).
        return false;
    }

    KSMachOSectionQuery queries[] = {
        { .segName = SEG_TEXT, .sectName = "__unwind_info" },
        { .segName = SEG_TEXT, .sectName = "__eh_frame" },
    };
    KSMachOImageGeometry geometry;
    walkLoadCommands64(cmds, header.sizeofcmds, header.ncmds, loadAddress, queries, 2, &geometry);
    free(cmds);
    // Note: geometry.uuid would point into the freed cmds buffer, so it is deliberately unused.

    if (geometry.segmentCount == 0) {
        return false;
    }

    entry->range.slide = geometry.slide;
    entry->range.segmentBase = geometry.segmentBase;
    entry->range.startAddress = geometry.startAddress;
    entry->range.endAddress = geometry.endAddress;
    entry->range.segmentCount = geometry.segmentCount;
    memcpy(entry->range.segments, geometry.segments, sizeof(entry->range.segments));
    entry->range.unwindInfo.header = (const struct mach_header *)loadAddress;
    entry->range.unwindInfo.slide = geometry.slide;

    entry->remoteUnwindAddr = queries[0].addr;
    entry->remoteUnwindSize = queries[0].size;
    entry->remoteEhAddr = queries[1].addr;
    entry->remoteEhSize = queries[1].size;
    return true;
}

/** True when a section recorded from @c entry's header actually lies inside that image.
 *
 * The address and size come from an untrusted section_64 in a possibly memory-smashed process,
 * and copySectionFromTask sizes a malloc from them before any read can reject them. The image's
 * own segment span is the natural bound. When the span is unknown (no segments were recovered)
 * this defers to copySectionFromTask's absolute cap rather than refusing outright.
 */
static bool sectionLiesWithinImage(const KSBinaryImageSetEntry *entry, uintptr_t addr, uintptr_t size)
{
    const uintptr_t start = entry->range.startAddress;
    const uintptr_t end = entry->range.endAddress;
    if (start == 0 || end <= start) {
        return true;
    }
    if (addr < start || addr >= end) {
        return false;
    }
    // Subtraction rather than addr + size, which can wrap on a hostile size.
    return size <= (uintptr_t)(end - addr);
}

// Lazily copy the requested unwind sections of a remote entry out of its source task. A failed
// or absent copy leaves that section's fields empty (unwindable via frame pointers only), and
// is not retried.
static void resolveSetEntrySections(KSBinaryImageSet *set, KSBinaryImageSetEntry *entry, uint32_t wantedSections)
{
    if ((wantedSections & KSBinaryImageUnwindSectionCompactUnwind) && !entry->unwindInfoResolved) {
        entry->unwindInfoResolved = true;
        if (entry->remoteUnwindSize > 0 &&
            sectionLiesWithinImage(entry, entry->remoteUnwindAddr, entry->remoteUnwindSize)) {
            void *copy = copySectionFromTask(entry->sourceTask, entry->remoteUnwindAddr, entry->remoteUnwindSize);
            if (copy != NULL) {
                set->ownedBuffers[set->ownedCount++] = copy;
                entry->range.unwindInfo.unwindInfo = copy;
                entry->range.unwindInfo.unwindInfoSize = (size_t)entry->remoteUnwindSize;
                entry->range.unwindInfo.hasCompactUnwind = true;
            }
        }
    }
    if ((wantedSections & KSBinaryImageUnwindSectionEhFrame) && !entry->ehFrameResolved) {
        entry->ehFrameResolved = true;
        if (entry->remoteEhSize > 0 && sectionLiesWithinImage(entry, entry->remoteEhAddr, entry->remoteEhSize)) {
            void *copy = copySectionFromTask(entry->sourceTask, entry->remoteEhAddr, entry->remoteEhSize);
            if (copy != NULL) {
                set->ownedBuffers[set->ownedCount++] = copy;
                entry->range.unwindInfo.ehFrame = copy;
                entry->range.unwindInfo.ehFrameSize = (size_t)entry->remoteEhSize;
                // Records where the copy lives versus the target so the DWARF unwinder resolves
                // pc-relative pointers back into the target's address space.
                entry->range.unwindInfo.ehFrameRuntimeDelta = entry->remoteEhAddr - (uintptr_t)copy;
                entry->range.unwindInfo.hasEhFrame = true;
            }
        }
    }
}

KSBinaryImageSet *ksbic_createSetFromTaskImages(task_t task, const KSBinaryImageDescriptor *images, uint32_t count)
{
    KSBinaryImageSet *set = malloc(sizeof(KSBinaryImageSet) + (size_t)count * sizeof(KSBinaryImageSetEntry));
    if (set == NULL) {
        return NULL;
    }
    set->count = 0;
    set->ownedCount = 0;
    // Each image contributes at most two copied buffers (unwind_info + eh_frame).
    set->ownedBuffers = count > 0 ? malloc((size_t)count * 2 * sizeof(void *)) : NULL;
    if (count > 0 && set->ownedBuffers == NULL) {
        free(set);
        return NULL;
    }

    uint32_t n = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (populateEntryFromTask(task, images[i].loadAddress, images[i].name, &set->entries[n])) {
            n++;
        }
    }
    set->count = n;
    qsort(set->entries, n, sizeof(*set->entries), compareSetEntriesByStart);
    return set;
}

void ksbic_destroySet(KSBinaryImageSet *set)
{
    if (set == NULL) {
        return;
    }
    for (uint32_t i = 0; i < set->ownedCount; i++) {
        free(set->ownedBuffers[i]);
    }
    free(set->ownedBuffers);
    free(set);
}

bool ksbic_getUnwindInfoForAddressInSet(const KSBinaryImageSet *set, uintptr_t address, uint32_t wantedSections,
                                        KSBinaryImageUnwindInfo *outInfo)
{
    if (set == NULL) {
        return false;
    }

    // Set entries lead with a KSBinaryImageRange, so the shared range lookup works on them.
    int32_t idx = findEntryForAddress(set->entries, set->count, sizeof(set->entries[0]), address);
    if (idx < 0) {
        return false;
    }

    // The set is logically read-only; the lazy section copy below is a cache fill, which is
    // why sets are documented as single-thread only.
    KSBinaryImageSetEntry *entry = (KSBinaryImageSetEntry *)&set->entries[idx];
    resolveSetEntrySections((KSBinaryImageSet *)set, entry, wantedSections);
    if (outInfo != NULL) {
        *outInfo = entry->range.unwindInfo;
    }
    return true;
}
