//
//  KSCrashReportDestination.h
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

#ifndef HDR_KSCrashReportDestination_h
#define HDR_KSCrashReportDestination_h

#include <stdbool.h>
#include <stddef.h>

#include "KSCrashNamespace.h"
#include "KSFileUtils.h"

#ifdef __cplusplus
extern "C" {
#endif

/** Where the bytes of a report go.
 *
 * The report writer produces bytes and hands them to a destination; what becomes of them is
 * the destination's business. Whether writing a report is async-signal-safe depends on the
 * destination it is written to.
 */
typedef struct KSCrashReportDestination {
    /** Makes the destination ready to take a report. Called once, before the first write.
     *
     * @param context This destination's `context`.
     *
     * @return false when it cannot take one, in which case nothing is written or closed.
     */
    bool (*open)(void *context);

    /** Takes the next bytes of the report.
     *
     * @param data The bytes.
     * @param length How many.
     * @param context This destination's `context`.
     *
     * @return false when the bytes could not be taken.
     */
    bool (*write)(const char *data, int length, void *context);

    /** Pushes the bytes taken so far to where they are kept, so that a crash part way through
     * a report leaves them behind.
     *
     * @param context This destination's `context`.
     *
     * @return false when they could not be pushed.
     */
    bool (*flush)(void *context);

    /** Ends the report: nothing more is written to this destination.
     *
     * @param context This destination's `context`.
     */
    void (*close)(void *context);

    /** Handed back to every function above. */
    void *context;
} KSCrashReportDestination;

/** A report written to a file.
 *
 * Zero it and set `path` before use; the rest is the destination's own. `created` says whether
 * the file was created, so it is false for a report that never reached the disk.
 */
typedef struct KSCrashReportFile {
    const char *path;
    bool created;
    KSBufferedWriter writer;
    char buffer[1024];
} KSCrashReportFile;

/** A report collected in memory.
 *
 * Zero it before use. The bytes are heap memory the owner of this struct frees. `failed` is
 * set when the memory could not be grown, in which case the bytes are not a whole report.
 */
typedef struct KSCrashReportMemory {
    char *bytes;
    size_t length;
    size_t capacity;
    bool failed;
} KSCrashReportMemory;

/** A destination that writes a new file. Async-signal-safe.
 *
 * @param file The file, which outlives the destination. Its `path` is read when the
 *             destination is opened.
 *
 * @return The destination.
 */
KSCrashReportDestination kscrd_fileDestination(KSCrashReportFile *file);

/** A destination that collects the report in heap memory. Not async-signal-safe.
 *
 * @param memory Receives the report, and outlives the destination.
 *
 * @return The destination.
 */
KSCrashReportDestination kscrd_memoryDestination(KSCrashReportMemory *memory);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashReportDestination_h
