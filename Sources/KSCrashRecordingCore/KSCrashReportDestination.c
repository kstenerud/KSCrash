//
//  KSCrashReportDestination.c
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

#include "KSCrashReportDestination.h"

#include <stdlib.h>
#include <string.h>

// ============================================================================
#pragma mark - File -
// ============================================================================

static bool fileOpen(void *context)
{
    KSCrashReportFile *file = (KSCrashReportFile *)context;
    file->created = file->path != NULL &&
                    ksfu_openBufferedWriter(&file->writer, file->path, file->buffer, (int)sizeof(file->buffer));
    return file->created;
}

static bool fileWrite(const char *data, int length, void *context)
{
    return ksfu_writeBufferedWriter(&((KSCrashReportFile *)context)->writer, data, length);
}

static bool fileFlush(void *context) { return ksfu_flushBufferedWriter(&((KSCrashReportFile *)context)->writer); }

static void fileClose(void *context)
{
    KSCrashReportFile *file = (KSCrashReportFile *)context;
    // A file that never opened has no writer to close.
    if (file->created) {
        ksfu_closeBufferedWriter(&file->writer);
    }
}

KSCrashReportDestination kscrd_fileDestination(KSCrashReportFile *file)
{
    return (KSCrashReportDestination) {
        .open = fileOpen, .write = fileWrite, .flush = fileFlush, .close = fileClose, .context = file
    };
}

// ============================================================================
#pragma mark - Memory -
// ============================================================================

static bool memoryOpen(void *context) { return !((KSCrashReportMemory *)context)->failed; }

static bool memoryWrite(const char *data, int length, void *context)
{
    KSCrashReportMemory *memory = (KSCrashReportMemory *)context;
    if (memory->failed || length < 0) {
        return false;
    }
    size_t needed = memory->length + (size_t)length;
    if (needed > memory->capacity) {
        size_t capacity = memory->capacity == 0 ? 16 * 1024 : memory->capacity;
        while (capacity < needed) {
            capacity *= 2;
        }
        char *grown = realloc(memory->bytes, capacity);
        if (grown == NULL) {
            // The bytes so far stay the owner's to free; nothing more is taken.
            memory->failed = true;
            return false;
        }
        memory->bytes = grown;
        memory->capacity = capacity;
    }
    memcpy(memory->bytes + memory->length, data, (size_t)length);
    memory->length = needed;
    return true;
}

// Every byte is already where it is kept.
static bool memoryFlush(void *context) { return !((KSCrashReportMemory *)context)->failed; }

static void memoryClose(__unused void *context) {}

KSCrashReportDestination kscrd_memoryDestination(KSCrashReportMemory *memory)
{
    return (KSCrashReportDestination) {
        .open = memoryOpen, .write = memoryWrite, .flush = memoryFlush, .close = memoryClose, .context = memory
    };
}
