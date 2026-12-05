//
//  KSCrashReportC.h
//
//  Created by Karl Stenerud on 2012-01-28.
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

/* Writes a crash report to disk.
 */

#ifndef HDR_KSCrashReport_h
#define HDR_KSCrashReport_h

#include <stdbool.h>

#import "KSCrashMonitorContext.h"
#include "KSCrashNamespace.h"
#include "KSCrashReportDestination.h"
#import "KSCrashReportWriter.h"
#include "KSCrashReportWriterCallbacks.h"

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
#pragma mark - Configuration -
// ============================================================================

/** Configure whether to introspect any interesting memory locations.
 *  This can find things like strings or Objective-C classes.
 *
 * @param shouldIntrospectMemory If true, introspect memory.
 */
void kscrashreport_setIntrospectMemory(bool shouldIntrospectMemory);

/** Specify which objective-c classes should not be introspected.
 *
 * @param doNotIntrospectClasses Array of class names.
 * @param length Length of the array.
 */
void kscrashreport_setDoNotIntrospectClasses(const char **doNotIntrospectClasses, int length);

/** Set the function to call when writing the user section of the report.
 *  This allows the user to add more fields to the user section at the time of the crash.
 *  Note: Only async-safe functions are allowed in the callback.
 *
 * @param userSectionWriteCallback The user section write callback.
 */
void kscrashreport_setIsWritingReportCallback(const KSCrashIsWritingReportCallback userSectionWriteCallback);

/** Configure compact binary image mode.
 *
 *  When enabled, the `binary_images` array is filtered to only include
 *  images referenced by backtrace frames.
 *
 * @param enabled If true, enable compact binary image reporting.
 */
void kscrashreport_setCompactBinaryImages(bool enabled);

// ============================================================================
#pragma mark - Main API -
// ============================================================================

/** Outcome of kscrashreport_writeStandardReport. */
typedef enum {
    /** The report file was created and written to the end. Errors after creation are not detected. */
    KSCrashReportWriteStatusOK = 0,

    /** The report's destination could not be opened (a file could not be created), so nothing
     *  was written. */
    KSCrashReportWriteStatusNotCreated,
} KSCrashReportWriteStatus;

/** Write a standard crash report to a file.
 *
 * @param monitorContext Contextual information about the crash and environment.
 *                       The caller must fill this out before passing it in.
 *
 * @param path The file to write to.
 *
 * @return The outcome of the write (see KSCrashReportWriteStatus).
 */
KSCrashReportWriteStatus kscrashreport_writeStandardReport(struct KSCrash_MonitorContext *const monitorContext,
                                                           const char *path);

/** Write a standard crash report to a destination: open it, write the report, close it.
 *
 * As async-signal-safe as the destination is.
 *
 * @param monitorContext Contextual information about the event and environment.
 *                       The caller must fill this out before passing it in.
 *
 * @param destination Where the report's bytes go.
 *
 * @return KSCrashReportWriteStatusNotCreated when the destination could not be opened, in
 *         which case nothing was written.
 */
KSCrashReportWriteStatus kscrashreport_writeStandardReportTo(struct KSCrash_MonitorContext *const monitorContext,
                                                             const KSCrashReportDestination *destination);

/** Write a report holding only its identity to a destination: the `report` section, and an
 * error section holding the error type. Nothing about the process or the system is captured.
 *
 * @param reportID The report's id.
 *
 * @param monitorID Who is writing the report (`report.monitor_id`).
 *
 * @param errorType The report's error type (`crash.error.type`).
 *
 * @param destination Where the report's bytes go.
 *
 * @return KSCrashReportWriteStatusNotCreated when the destination could not be opened, in
 *         which case nothing was written.
 */
KSCrashReportWriteStatus kscrashreport_writeIdentityReportTo(const char *reportID, const char *monitorID,
                                                             const char *errorType,
                                                             const KSCrashReportDestination *destination);

/** Write a minimal crash report to a file.
 *
 * @param monitorContext Contextual information about the crash and environment.
 *                       The caller must fill this out before passing it in.
 *
 * @param path The file to write to.
 *
 * @param reportID The id to stamp into report.id: the rewritten file's
 *                 identity, the id its filename already carries, never the
 *                 recrash context's own event id.
 */
void kscrashreport_writeRecrashReport(const struct KSCrash_MonitorContext *const monitorContext, const char *path,
                                      const char *reportID);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashReport_h
