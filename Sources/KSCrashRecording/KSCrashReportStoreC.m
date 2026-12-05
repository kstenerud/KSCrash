//
//  KSCrashReportStoreC.m
//
//  Created by Karl Stenerud on 2012-02-05.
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

#include <assert.h>
#include <copyfile.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "KSCrashC.h"
#include "KSCrashMonitor.h"
#include "KSCrashMonitorRegistry.h"
#include "KSCrashReportRunId.h"
#include "KSCrashReportStoreC+Private.h"
#include "KSFileUtils.h"
#include "KSID.h"
#include "KSLogger.h"
#import "KSString.h"

#import <Foundation/Foundation.h>
#import "KSCrashReportFields.h"
#import "KSCrashReportFixer.h"
#import "KSJSONCodecObjC.h"

// The report filename grammar is declared with the store's public constants.
// The name carries order only (a string sort is oldest first); the UUID
// inside the file is the identity.
#define KSCRS_REPORT_FILENAME_SUFFIX "." KSCRS_REPORT_FILENAME_EXTENSION
// A report copied in across volumes is staged under its destination name plus this suffix, which
// is never a report name, then renamed into place.
#define KSCRS_REPORT_STAGING_SUFFIX ".incoming"
// kscrs_addUserReport and kscrs_finalizeReport write a report to its name plus this suffix and
// rename it into place, holding g_mutex from opening that file until it is renamed or removed. A
// report written at crash time goes under its final name directly, outside the lock.
#define KSCRS_REPORT_WRITE_SUFFIX ".tmp"
#define KSCRS_REPORT_NAME_LENGTH \
    (KSCRS_REPORT_NAME_DIGITS + 1 + KSCRS_REPORT_ID_LENGTH + (int)(sizeof(KSCRS_REPORT_FILENAME_SUFFIX) - 1))

// The last name prefix minted by this process. Names are strictly increasing
// within a process even when the clock's resolution would repeat, so the
// write order is the sort order. Minted from the crash handler without
// g_mutex: threads are suspended there, so whoever holds the lock may never
// resume. Must stay lock-free for that same reason.
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "report name prefix is minted in the crash handler");
static _Atomic(uint64_t) g_lastReportNs;
static pthread_mutex_t g_mutex = PTHREAD_MUTEX_INITIALIZER;

// The stitch config used by the no-config readers (readReportAtPath,
// readReportByPathAndID, finalizeReport). Set explicitly via
// kscrs_setStitchConfig — typically by kscrash_install. Constructing a
// KSCrashReportStore does NOT touch this; only the install (or a test that
// opts in) decides whose paths the stitching uses.
static bool g_hasStitchConfig = false;
static KSCrashReportStoreCConfiguration g_stitchConfig;

void kscrs_setStitchConfig(const KSCrashReportStoreCConfiguration *const configuration)
{
    pthread_mutex_lock(&g_mutex);
    if (g_hasStitchConfig) {
        KSCrashReportStoreCConfiguration_Release(&g_stitchConfig);
        g_hasStitchConfig = false;
    }
    if (configuration != NULL) {
        g_stitchConfig = KSCrashReportStoreCConfiguration_Copy(configuration);
        g_hasStitchConfig = true;
    }
    pthread_mutex_unlock(&g_mutex);
}

static uint64_t nextReportNs(void)
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_REALTIME);
    uint64_t last = atomic_load(&g_lastReportNs);
    for (;;) {
        uint64_t next = now > last ? now : last + 1;
        if (atomic_compare_exchange_weak(&g_lastReportNs, &last, next)) {
            return next;
        }
    }
}

static void getCrashReportPath(uint64_t wallClockNs, const char *reportID, char *pathBuffer,
                               const KSCrashReportStoreCConfiguration *const config)
{
    // Composed by hand: this runs in the crash handler, where snprintf is
    // off-limits (Apple's libc routes it through locale locks).
    char padded[KSCRS_REPORT_NAME_DIGITS + 1];
    char digits[KSCRS_REPORT_NAME_DIGITS + 1];
    size_t digitCount = ksstring_uint64ToDecimal(wallClockNs, digits, sizeof(digits));
    size_t padCount = KSCRS_REPORT_NAME_DIGITS - digitCount;
    memset(padded, '0', padCount);
    memcpy(padded + padCount, digits, digitCount + 1);

    strlcpy(pathBuffer, config->reportsPath, KSCRS_MAX_PATH_LENGTH);
    strlcat(pathBuffer, "/", KSCRS_MAX_PATH_LENGTH);
    strlcat(pathBuffer, padded, KSCRS_MAX_PATH_LENGTH);
    strlcat(pathBuffer, "-", KSCRS_MAX_PATH_LENGTH);
    strlcat(pathBuffer, reportID, KSCRS_MAX_PATH_LENGTH);
    strlcat(pathBuffer, KSCRS_REPORT_FILENAME_SUFFIX, KSCRS_MAX_PATH_LENGTH);
}

/** Whether a directory entry is a report file; on success its id is copied out. */
bool kscrs_parseReportFilename(const char *filename, char *reportID)
{
    if (strlen(filename) != KSCRS_REPORT_NAME_LENGTH || filename[KSCRS_REPORT_NAME_DIGITS] != '-' ||
        strncmp(filename + KSCRS_REPORT_NAME_DIGITS + 1 + KSCRS_REPORT_ID_LENGTH, KSCRS_REPORT_FILENAME_SUFFIX,
                sizeof(KSCRS_REPORT_FILENAME_SUFFIX)) != 0) {
        return false;
    }
    for (int i = 0; i < KSCRS_REPORT_NAME_DIGITS; i++) {
        if (filename[i] < '0' || filename[i] > '9') {
            return false;
        }
    }
    memcpy(reportID, filename + KSCRS_REPORT_NAME_DIGITS + 1, KSCRS_REPORT_ID_LENGTH);
    reportID[KSCRS_REPORT_ID_LENGTH] = '\0';
    return ksid_isValid(reportID);
}

typedef struct {
    char name[KSCRS_REPORT_NAME_LENGTH + 1];
} ReportName;

static int compareReportNames(const void *a, const void *b)
{
    const ReportName *nameA = a;
    const ReportName *nameB = b;
    return strncmp(nameA->name, nameB->name, sizeof(nameA->name));
}

/** The report filenames in the store, oldest first. Returns the count (an
 * absent directory is 0) and hands back a malloc'd array the caller frees,
 * or -1 when the directory cannot be enumerated (a partial listing must not
 * read as complete). Not for the crash handler.
 */
static int listReportNames(ReportName **namesOut, const KSCrashReportStoreCConfiguration *const config)
{
    *namesOut = NULL;
    DIR *dir = opendir(config->reportsPath);
    if (dir == NULL) {
        if (errno == ENOENT) {
            return 0;
        }
        KSLOG_ERROR(@"Could not open directory %s", config->reportsPath);
        return -1;
    }
    int count = 0;
    int capacity = 0;
    ReportName *names = NULL;
    for (;;) {
        errno = 0;
        struct dirent *ent = readdir(dir);
        if (ent == NULL) {
            if (errno != 0) {
                KSLOG_ERROR(@"Could not enumerate directory %s", config->reportsPath);
                closedir(dir);
                free(names);
                return -1;
            }
            break;
        }
        char reportID[KSID_SIZE];
        if (!kscrs_parseReportFilename(ent->d_name, reportID)) {
            continue;
        }
        if (count == capacity) {
            capacity = capacity == 0 ? 16 : capacity * 2;
            ReportName *grown = realloc(names, sizeof(ReportName) * (size_t)capacity);
            if (grown == NULL) {
                closedir(dir);
                free(names);
                return -1;
            }
            names = grown;
        }
        strlcpy(names[count].name, ent->d_name, sizeof(names[count].name));
        count++;
    }
    closedir(dir);
    if (count > 0) {
        qsort(names, (size_t)count, sizeof(ReportName), compareReportNames);
    }
    *namesOut = names;
    return count;
}

/** The path of the report with this id, by scanning the store's directory.
 * false when no such report exists or the store cannot be enumerated.
 * `scanCompleteOut` (optional) is false only when enumeration itself failed,
 * so false with a complete scan proves the report is absent.
 * A single readdir pass: id-addressed operations run once per pending report,
 * so this deliberately skips listReportNames's sort and allocation.
 */
static bool findReportPath(const char *reportID, char *pathBuffer, const KSCrashReportStoreCConfiguration *const config,
                           bool *scanCompleteOut)
{
    if (scanCompleteOut != NULL) {
        *scanCompleteOut = true;
    }
    if (!ksid_isValid(reportID)) {
        return false;
    }
    DIR *dir = opendir(config->reportsPath);
    if (dir == NULL) {
        if (errno != ENOENT) {
            KSLOG_ERROR(@"Could not open directory %s", config->reportsPath);
            if (scanCompleteOut != NULL) {
                *scanCompleteOut = false;
            }
        }
        return false;
    }
    bool found = false;
    for (;;) {
        errno = 0;
        struct dirent *ent = readdir(dir);
        if (ent == NULL) {
            if (errno != 0) {
                KSLOG_ERROR(@"Could not enumerate directory %s", config->reportsPath);
                if (scanCompleteOut != NULL) {
                    *scanCompleteOut = false;
                }
            }
            break;
        }
        char candidate[KSID_SIZE];
        if (kscrs_parseReportFilename(ent->d_name, candidate) && strncmp(candidate, reportID, KSID_SIZE) == 0) {
            found = snprintf(pathBuffer, KSCRS_MAX_PATH_LENGTH, "%s/%s", config->reportsPath, ent->d_name) <
                    KSCRS_MAX_PATH_LENGTH;
            break;
        }
    }
    closedir(dir);
    return found;
}

static int getReportCount(const KSCrashReportStoreCConfiguration *const config)
{
    ReportName *names = NULL;
    int count = listReportNames(&names, config);
    free(names);
    return count;
}

// Pure path builder (no directory creation): the single place the per-report sidecar path
// format lives. Used by the writer-side helpers (which mkdir first) and the read/stitch/delete
// paths (which must not create directories).
static bool buildReportSidecarFilePath(const char *sidecarsBasePath, const char *monitorId, const char *reportID,
                                       char *pathBuffer, size_t pathBufferLength)
{
    if (sidecarsBasePath == NULL || monitorId == NULL || reportID == NULL || pathBuffer == NULL ||
        pathBufferLength == 0) {
        return false;
    }
    return snprintf(pathBuffer, pathBufferLength, "%s/%s/%s.ksscr", sidecarsBasePath, monitorId, reportID) <
           (int)pathBufferLength;
}

static bool getReportSidecarFilePath(const char *sidecarsBasePath, const char *monitorId, const char *name,
                                     const char *extension, char *pathBuffer, size_t pathBufferLength)
{
    if (sidecarsBasePath == NULL || monitorId == NULL || name == NULL || extension == NULL || pathBuffer == NULL ||
        pathBufferLength == 0) {
        return false;
    }
    char monitorDir[KSCRS_MAX_PATH_LENGTH];
    if (snprintf(monitorDir, sizeof(monitorDir), "%s/%s", sidecarsBasePath, monitorId) >= (int)sizeof(monitorDir)) {
        return false;
    }
    ksfu_makePath(monitorDir);
    if (snprintf(pathBuffer, pathBufferLength, "%s/%s.%s", monitorDir, name, extension) >= (int)pathBufferLength) {
        return false;
    }
    return true;
}

static bool getReportSidecarFilePathForReport(const char *sidecarsBasePath, const char *monitorId, const char *reportID,
                                              char *pathBuffer, size_t pathBufferLength)
{
    if (!ksid_isValid(reportID)) {
        return false;
    }
    return getReportSidecarFilePath(sidecarsBasePath, monitorId, reportID, "ksscr", pathBuffer, pathBufferLength);
}

// Pure path builder (no directory creation): the single place the run sidecar path format
// lives. Used by the writer-side helpers (which mkdir first) and the read/stitch paths.
static bool buildRunSidecarFilePath(const char *runSidecarsPath, const char *runID, const char *monitorId,
                                    char *pathBuffer, size_t pathBufferLength)
{
    if (runSidecarsPath == NULL || runID == NULL || runID[0] == '\0' || monitorId == NULL || pathBuffer == NULL ||
        pathBufferLength == 0) {
        return false;
    }
    return snprintf(pathBuffer, pathBufferLength, "%s/%s/%s.ksscr", runSidecarsPath, runID, monitorId) <
           (int)pathBufferLength;
}

static bool getRunSidecarFilePath(const char *runSidecarsPath, const char *monitorId, char *pathBuffer,
                                  size_t pathBufferLength)
{
    if (runSidecarsPath == NULL || monitorId == NULL || pathBuffer == NULL || pathBufferLength == 0) {
        return false;
    }
    const char *runID = kscrash_getRunID();
    if (runID == NULL || runID[0] == '\0') {
        return false;
    }
    char runDir[KSCRS_MAX_PATH_LENGTH];
    if (snprintf(runDir, sizeof(runDir), "%s/%s", runSidecarsPath, runID) >= (int)sizeof(runDir)) {
        return false;
    }
    ksfu_makePath(runDir);
    return buildRunSidecarFilePath(runSidecarsPath, runID, monitorId, pathBuffer, pathBufferLength);
}

static void deleteReportSidecarsForReport(const char *reportID, const KSCrashReportStoreCConfiguration *const config)
{
    if (config->reportSidecarsPath == NULL) {
        return;
    }
    DIR *dir = opendir(config->reportSidecarsPath);
    if (dir == NULL) {
        return;
    }
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (ent->d_name[0] == '.') {
            continue;
        }
        char sidecarPath[KSCRS_MAX_PATH_LENGTH];
        if (buildReportSidecarFilePath(config->reportSidecarsPath, ent->d_name, reportID, sidecarPath,
                                       sizeof(sidecarPath))) {
            ksfu_removeFile(sidecarPath, false, NULL);
        }
    }
    closedir(dir);
}

// Sized to the monitor registry so a stitch pass can never be truncated: every registered monitor
// fits. The sidecar loops still guard the bound, since they count directory entries.
#define KSCRS_MAX_STITCHES KSCRASH_MONITOR_API_COUNT

// Order monitors by priority ascending, so a higher-priority monitor stitches last and wins on any
// overlapping keys. Ties break on monitor id for a stable order regardless of directory listing order.
// Compares copies, not registry pointers: the stitch loops copy each monitor by value so a monitor
// removed concurrently (kscm_removeMonitor) can't leave a dangling registry pointer held across the
// whole readdir/sort/stitch walk.
static int compareMonitorPriority(const void *a, const void *b)
{
    const KSCrashStitchableMonitor *ma = (const KSCrashStitchableMonitor *)a;
    const KSCrashStitchableMonitor *mb = (const KSCrashStitchableMonitor *)b;
    if (ma->api.priority != mb->api.priority) {
        return ma->api.priority < mb->api.priority ? -1 : 1;
    }
    return strncmp(ma->monitorId, mb->monitorId, KSCRASH_MONITOR_ID_MAX_LENGTH);
}

// Apply one monitor's stitch, returning the (possibly replaced) report.
static NSDictionary *applyStitch(NSDictionary *report, const KSCrashStitchableMonitor *monitor, const char *sidecarPath,
                                 KSCrashSidecarScope scope, bool *stitchFailed)
{
    const KSCrashMonitorAPI *api = &monitor->api;
    CFDictionaryRef stitched = NULL;
    @try {
        stitched = api->createStitchedReport((__bridge CFDictionaryRef)report, sidecarPath, scope, api->context);
    } @catch (NSException *exception) {
        // The walk runs under the store mutex; an exception unwinding through the C frames
        // above would leave it locked forever. Contain the callback and count it as a
        // stitch failure instead.
        KSLOG_ERROR(@"Stitch callback for %s threw %@: %@", monitor->monitorId, exception.name, exception.reason);
        stitched = NULL;
    }
    if (stitched != NULL) {
        return (__bridge_transfer NSDictionary *)stitched;
    }
    if (scope == KSCrashSidecarScopeFinal) {
        // No sidecar was read, so there is nothing a retry could get past: a
        // NULL here is a monitor with nothing to say (one written to the
        // contract that always handed it a path, say), not a failure. Treating
        // it as one would block finalization of every report, and the watchdog
        // deletes a recovered hang report whose finalization fails.
        return report;
    }
    if (stitchFailed != NULL) {
        *stitchFailed = true;
    }
    return report;
}

// Resolve one sidecar directory entry to its monitor, or NULL when the entry doesn't name a
// registered monitor with a stitchable sidecar. `reportID` is only meaningful for the report scope.
// `monitorId` receives the id the monitor was looked up by.
typedef const KSCrashMonitorAPI *(*SidecarMonitorForEntryFunc)(const struct dirent *ent,
                                                               const KSCrashReportStoreCConfiguration *config,
                                                               const char *reportID, char *monitorId,
                                                               size_t monitorIdSize);

// Report-scope entries are monitor directory names. Whether the monitor has a sidecar for
// this particular report is decided where the path is built, in the stitch loop.
static const KSCrashMonitorAPI *reportSidecarMonitorForEntry(const struct dirent *ent,
                                                             __unused const KSCrashReportStoreCConfiguration *config,
                                                             __unused const char *reportID, char *monitorId,
                                                             size_t monitorIdSize)
{
    const KSCrashMonitorAPI *api = kscm_getMonitor(ent->d_name);
    if (api == NULL || api->createStitchedReport == NULL) {
        return NULL;
    }
    strlcpy(monitorId, ent->d_name, monitorIdSize);
    return api;
}

// Run-scope entries are `<monitorId>.ksscr` files inside the run's directory.
static const KSCrashMonitorAPI *runSidecarMonitorForEntry(const struct dirent *ent,
                                                          __unused const KSCrashReportStoreCConfiguration *config,
                                                          __unused const char *reportID, char *monitorId,
                                                          size_t monitorIdSize)
{
    // Strip .ksscr extension to get monitorId
    const char *dot = strrchr(ent->d_name, '.');
    if (dot == NULL || strncmp(dot, ".ksscr", sizeof(".ksscr")) != 0) {
        return NULL;
    }
    size_t nameLen = (size_t)(dot - ent->d_name);
    if (nameLen == 0 || nameLen >= monitorIdSize) {
        return NULL;
    }
    memcpy(monitorId, ent->d_name, nameLen);
    monitorId[nameLen] = '\0';

    const KSCrashMonitorAPI *api = kscm_getMonitor(monitorId);
    if (api == NULL || api->createStitchedReport == NULL) {
        return NULL;
    }
    return api;
}

// Shared stitch skeleton for both sidecar scopes. Takes ownership of `dir` (always closes it),
// collects each entry's monitor via `monitorForEntry`, sorts by priority, and applies the
// stitches. `reportID` drives the report scope's sidecar paths, `runID` the run scope's.
static NSDictionary *stitchSidecarsIntoReport(NSDictionary *report, DIR *dir, KSCrashSidecarScope scope,
                                              const KSCrashReportStoreCConfiguration *const config,
                                              const char *reportID, const char *runID,
                                              SidecarMonitorForEntryFunc monitorForEntry, bool *stitchFailed)
{
    // Copy each matching monitor by value so the walk never holds registry pointers across the
    // readdir/sort/stitch phases (a concurrently removed monitor would leave them dangling).
    KSCrashStitchableMonitor monitors[KSCRS_MAX_STITCHES];
    size_t count = 0;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (ent->d_name[0] == '.') {
            continue;
        }
        char monitorId[KSCRASH_MONITOR_ID_MAX_LENGTH];
        const KSCrashMonitorAPI *api = monitorForEntry(ent, config, reportID, monitorId, sizeof(monitorId));
        if (api == NULL) {
            continue;
        }
        if (count >= KSCRS_MAX_STITCHES) {
            KSLOG_WARN(@"More than %d %s sidecars to stitch; skipping the rest", KSCRS_MAX_STITCHES,
                       scope == KSCrashSidecarScopeReport ? "report" : "run");
            // Dropped sidecars mean an incomplete report; flag it so the write-back is
            // aborted and the report can be retried instead of silently losing data.
            if (stitchFailed != NULL) {
                *stitchFailed = true;
            }
            break;
        }
        monitors[count].api = *api;
        strlcpy(monitors[count].monitorId, monitorId, sizeof(monitors[count].monitorId));
        count++;
    }
    closedir(dir);

    qsort(monitors, count, sizeof(*monitors), compareMonitorPriority);
    NSDictionary *result = report;
    for (size_t i = 0; i < count; i++) {
        const KSCrashStitchableMonitor *monitor = &monitors[i];
        const char *monitorId = monitor->monitorId;
        char sidecarPath[KSCRS_MAX_PATH_LENGTH];
        bool builtPath =
            scope == KSCrashSidecarScopeReport
                ? buildReportSidecarFilePath(config->reportSidecarsPath, monitorId, reportID, sidecarPath,
                                             sizeof(sidecarPath))
                : buildRunSidecarFilePath(config->runSidecarsPath, runID, monitorId, sidecarPath, sizeof(sidecarPath));
        if (!builtPath) {
            continue;
        }
        // A monitor with no sidecar for this report has nothing to stitch; absence is not a
        // stitch failure. (Run-scope entries were listed from the run's own directory, so the
        // file exists there by construction; the check is cheap either way.)
        if (access(sidecarPath, F_OK) != 0) {
            continue;
        }
        result = applyStitch(result, monitor, sidecarPath, scope, stitchFailed);
    }
    return result;
}

// The final pass: after all sidecar stitching, every registered monitor implementing
// createStitchedReport gets one call with no sidecar, in (priority, id) order. The last
// chance to modify a report before it is handed out; a monitor draws on the report itself
// (e.g. the corpse monitor's embedded snapshot). Monitors with nothing to add return the
// input retained, the unhandled-scope convention.
static NSDictionary *stitchFinalPassIntoReport(NSDictionary *report, bool *stitchFailed)
{
    KSCrashStitchableMonitor monitors[KSCRS_MAX_STITCHES];
    size_t count = kscm_copyStitchableMonitors(monitors, KSCRS_MAX_STITCHES);
    qsort(monitors, count, sizeof(*monitors), compareMonitorPriority);
    NSDictionary *result = report;
    for (size_t i = 0; i < count; i++) {
        result = applyStitch(result, &monitors[i], NULL, KSCrashSidecarScopeFinal, stitchFailed);
    }
    return result;
}

static NSDictionary *stitchReportSidecarsIntoReport(NSDictionary *report, const char *reportID,
                                                    const KSCrashReportStoreCConfiguration *const config,
                                                    bool *stitchFailed)
{
    if (config->reportSidecarsPath == NULL) {
        return report;
    }
    DIR *dir = opendir(config->reportSidecarsPath);
    if (dir == NULL) {
        // ENOENT is expected when no report sidecars exist yet
        if (errno != ENOENT && stitchFailed != NULL) {
            *stitchFailed = true;
        }
        return report;
    }
    return stitchSidecarsIntoReport(report, dir, KSCrashSidecarScopeReport, config, reportID, NULL,
                                    reportSidecarMonitorForEntry, stitchFailed);
}

static NSDictionary *stitchRunSidecarsIntoReport(NSDictionary *report,
                                                 const KSCrashReportStoreCConfiguration *const config,
                                                 bool *stitchFailed)
{
    if (config->runSidecarsPath == NULL) {
        return report;
    }

    // Extract run_id directly from the decoded dict
    id reportSection = report[KSCrashField_Report];
    if (![reportSection isKindOfClass:[NSDictionary class]]) {
        return report;
    }
    NSString *runIdStr = reportSection[KSCrashField_RunID];
    if (![runIdStr isKindOfClass:[NSString class]] || runIdStr.length == 0) {
        return report;
    }
    // Defense-in-depth: reject non-UUID run_ids to prevent path traversal
    uuid_t unused;
    if (uuid_parse(runIdStr.UTF8String, unused) != 0) {
        return report;
    }

    char runDir[KSCRS_MAX_PATH_LENGTH];
    if (snprintf(runDir, sizeof(runDir), "%s/%s", config->runSidecarsPath, runIdStr.UTF8String) >=
        (int)sizeof(runDir)) {
        return report;
    }

    DIR *dir = opendir(runDir);
    if (dir == NULL) {
        // ENOENT is expected when no run sidecars exist for this run_id
        if (errno != ENOENT && stitchFailed != NULL) {
            *stitchFailed = true;
        }
        return report;
    }
    return stitchSidecarsIntoReport(report, dir, KSCrashSidecarScopeRun, config, NULL, runIdStr.UTF8String,
                                    runSidecarMonitorForEntry, stitchFailed);
}

// UUID: 8-4-4-4-12 hex digits with hyphens = 36 chars
#define KSCRS_UUID_STRING_LENGTH 36

// Run ids that keep a run's on-disk data alive via a still-queued report: the
// current run, plus one per report (a report references its run's sidecars and
// its .sessions, which the report stitch reads for session_id).
static NSSet<NSString *> *reportReferencedRunIDs(const KSCrashReportStoreCConfiguration *const config)
{
    NSMutableSet<NSString *> *runIDs = [NSMutableSet setWithObject:@(kscrash_getRunID())];
    DIR *dir = opendir(config->reportsPath);
    if (dir == NULL) {
        // Can't read the reports dir (e.g. fd exhaustion): return nil so the
        // caller aborts rather than treating every reported run as an orphan.
        return nil;
    }
    for (;;) {
        errno = 0;
        struct dirent *ent = readdir(dir);
        if (ent == NULL) {
            // readdir returns NULL for both end-of-directory and error; a
            // nonzero errno means a real failure, so abort rather than reclaim
            // on a partial listing.
            if (errno != 0) {
                closedir(dir);
                return nil;
            }
            break;
        }
        // Only a report-named file references a run; artifacts such as
        // "<report>.json.tmp" are not reports and never abort the pass.
        char reportID[KSID_SIZE];
        if (!kscrs_parseReportFilename(ent->d_name, reportID)) {
            continue;
        }
        char reportPath[KSCRS_MAX_PATH_LENGTH];
        if (snprintf(reportPath, sizeof(reportPath), "%s/%s", config->reportsPath, ent->d_name) >=
            (int)sizeof(reportPath)) {
            continue;
        }
        char runID[KSCRS_UUID_STRING_LENGTH + 1];
        KSCrashRunIdResult result = kscrs_extractRunIdFromReportFile(reportPath, runID, sizeof(runID));
        if (result == KSCrashRunIdResultReadError) {
            // Couldn't read a queued report: abort rather than risk reclaiming
            // run data it still references.
            closedir(dir);
            return nil;
        }
        if (result == KSCrashRunIdResultFound) {
            [runIDs addObject:@(runID)];
        }
    }
    closedir(dir);
    return runIDs;
}

// Run ids referenced by the .run summaries still on disk (a summary keeps its
// .sessions and run sidecars alive for the send-time merge and metadata
// stitch). run_id is a top-level summary key. Returns nil when a queued
// summary cannot be READ (a transient I/O failure must not be mistaken for
// absence), mirroring reportReferencedRunIDs: the caller then skips the pass.
// A summary that reads but does not DECODE, or decodes without a usable
// run_id, is deterministic garbage: the writer always emits run_id and a
// crash between O_TRUNC and the write during persist fails the strict
// decode, so nothing the store wrote can look like this. It can never
// reference, deliver, or surface anything, and nothing else ever removes
// it, so it is deleted here.
static NSSet<NSString *> *summaryReferencedRunIDs(const char *runSummariesPath)
{
    NSMutableSet<NSString *> *runIDs = [NSMutableSet set];
    NSString *dir = @(runSummariesPath);
    NSError *listError = nil;
    NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:&listError];
    if (entries == nil) {
        // A missing directory means no summaries were ever recorded; any other
        // listing failure hides live references.
        BOOL missing =
            [listError.domain isEqualToString:NSCocoaErrorDomain] && listError.code == NSFileReadNoSuchFileError;
        return missing ? runIDs : nil;
    }
    for (NSString *entry in entries) {
        if (![entry.pathExtension.lowercaseString isEqualToString:@"run"]) {
            continue;
        }
        NSString *path = [dir stringByAppendingPathComponent:entry];
        NSError *readError = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
        if (data == nil) {
            // Deleted since the listing (a concurrent send) references nothing;
            // any other read failure hides live references.
            BOOL missing =
                [readError.domain isEqualToString:NSCocoaErrorDomain] && readError.code == NSFileReadNoSuchFileError;
            if (missing) {
                continue;
            }
            return nil;
        }
        // Strict decode: a torn file fails here and joins the garbage branch.
        id json = [KSJSONCodec decode:data options:KSJSONDecodeOptionNone error:nil];
        id runID = [json isKindOfClass:[NSDictionary class]] ? json[KSCrashRunSummaryField_RunID] : nil;
        // Usable means what the send's listing accepts: a UUID. Anything else
        // is never listed, so nothing else would ever remove it.
        uuid_t parsed;
        if ([runID isKindOfClass:[NSString class]] && uuid_parse([runID UTF8String], parsed) == 0) {
            [runIDs addObject:runID];
        } else {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
    }
    return runIDs;
}

// Whether an unreferenced run's data is younger than the retention window,
// measured from its newest write: a run directory's own mtime is its start
// (APFS touches it only when an entry is created or removed), and a run can
// outlive the window before it ever crashes. An unknown age keeps the data:
// stat can fail for reasons that say nothing about age (data protection while
// the device is locked, or the entry going away under us), and deleting a
// run's data early is the exact loss the window exists to prevent, so only a
// positive "this is old enough" answer may delete.
static bool isWithinRetention(NSString *path, bool isDirectory, double retentionSeconds)
{
    if (retentionSeconds <= 0) {
        return false;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    time_t newest = 0;
    bool haveAge = false;
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithObject:path];
    if (isDirectory) {
        for (NSString *entry in [fm contentsOfDirectoryAtPath:path error:nil]) {
            [paths addObject:[path stringByAppendingPathComponent:entry]];
        }
    }
    for (NSString *candidate in paths) {
        struct stat st;
        if (stat(candidate.fileSystemRepresentation, &st) != 0) {
            return true;
        }
        if (!haveAge || st.st_mtimespec.tv_sec > newest) {
            newest = st.st_mtimespec.tv_sec;
            haveAge = true;
        }
    }
    return !haveAge || difftime(time(NULL), newest) < retentionSeconds;
}

// Reclaim on-disk data for runs nothing references any more. Idempotent: it
// recomputes the reference sets each call, so it can run at the end of any send
// flow. RunSidecars and .sessions are both kept while a report OR a summary
// references the run: reports stitch run sidecars and session ids at delivery,
// and a pending summary needs its .sessions for the record merge and its
// UserInfo run sidecar for the metadata stitch. Unreferenced is not the same
// as orphaned: a report for the run may still be waiting in a crash
// extension's store, so both kinds of data are kept until they age past the
// retention window.
static void reclaimOrphanedRunData(const KSCrashReportStoreCConfiguration *const config)
{
    @autoreleasepool {
        // Before install there is no current run id, and the previous run's
        // data is not yet referenced by anything (its .run is persisted BY
        // install). Nothing can be judged orphaned yet, so a reclaim from a
        // standalone pre-install store must be a no-op.
        const char *currentRunID = kscrash_getRunID();
        if (currentRunID == NULL || currentRunID[0] == '\0') {
            return;
        }
        NSSet<NSString *> *reportRefs = reportReferencedRunIDs(config);
        if (reportRefs == nil) {
            // Couldn't enumerate reports; skip rather than orphan live run data.
            return;
        }
        NSSet<NSString *> *summaryRefs =
            config->runSummariesPath != NULL ? summaryReferencedRunIDs(config->runSummariesPath) : [NSSet set];
        if (summaryRefs == nil) {
            // Couldn't read a queued summary; skip rather than orphan live run data.
            return;
        }
        NSMutableSet<NSString *> *refs = [reportRefs mutableCopy];
        [refs unionSet:summaryRefs];
        NSFileManager *fm = [NSFileManager defaultManager];
        const double retention = config->runSidecarRetentionSeconds;

        if (config->runSidecarsPath != NULL) {
            NSString *dir = @(config->runSidecarsPath);
            for (NSString *entry in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                if (![entry hasPrefix:@"."] && ![refs containsObject:entry]) {
                    NSString *runDir = [dir stringByAppendingPathComponent:entry];
                    if (isWithinRetention(runDir, true, retention)) {
                        continue;
                    }
                    [fm removeItemAtPath:runDir error:nil];
                }
            }
        }

        if (config->runSummariesPath != NULL) {
            NSString *dir = @(config->runSummariesPath);
            for (NSString *entry in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                if (![entry.pathExtension.lowercaseString isEqualToString:@KSCRS_SESSIONS_FILENAME_EXTENSION]) {
                    continue;
                }
                if (![refs containsObject:entry.stringByDeletingPathExtension]) {
                    NSString *path = [dir stringByAppendingPathComponent:entry];
                    if (isWithinRetention(path, false, retention)) {
                        continue;
                    }
                    [fm removeItemAtPath:path error:nil];
                }
            }
        }
    }
}

static bool deleteReportAtPath(const char *path, const char *reportID,
                               const KSCrashReportStoreCConfiguration *const config)
{
    int removeErrno = 0;
    bool removed = ksfu_removeFile(path, true, &removeErrno);
    // A report that still exists will be re-sent, and that delivery needs
    // its sidecars for the on-read stitch; delete them only once the report
    // file is gone (removed now, or already absent).
    if (removed || removeErrno == ENOENT) {
        deleteReportSidecarsForReport(reportID, config);
    }
    // Orphaned run-data cleanup is deferred to kscrs_reclaimAbandonedFiles,
    // which the send flows run, not on the startup path.
    return removed;
}

static bool deleteReportWithID(const char *reportID, const KSCrashReportStoreCConfiguration *const config)
{
    char path[KSCRS_MAX_PATH_LENGTH];
    bool scanComplete = false;
    if (findReportPath(reportID, path, config, &scanComplete)) {
        return deleteReportAtPath(path, reportID, config);
    }
    // Sidecars are deletable orphans only when a complete scan proves the
    // report file is gone. A failed scan says nothing about its existence,
    // and a still-present report needs its sidecars for delivery.
    if (scanComplete) {
        deleteReportSidecarsForReport(reportID, config);
    }
    return false;
}

// The same cap is enforced at take-in by Store.prune(claims:) in Store+TakeIn.swift, which also
// skips reports another send has claimed and reports from the current run. At launch neither
// exists, so both pick the same victims. A change to the cap policy belongs in both. This one
// stays even though take-in prunes too: it is the only bound for an app without report sources,
// and for one that crash-loops before it ever sends.
static void pruneReports(const KSCrashReportStoreCConfiguration *const config)
{
    if (config->maxReportCount <= 0) {
        return;
    }
    ReportName *names = NULL;
    int count = listReportNames(&names, config);
    // Names sort oldest first, so the excess is the head of the list. The
    // listing already holds each victim's filename; deleting by path keeps
    // this a single directory scan on the startup path.
    //
    // The delete result is deliberately ignored: a delete fails for transient
    // reasons (data protection before first unlock, a file briefly held open)
    // and the next prune retries it. Walking further down the list to make up
    // the shortfall would delete NEWER reports because an older one was
    // momentarily locked, trading fresher crash data for a cap the next prune
    // reaches anyway. The store sits over its cap until then.
    for (int i = 0; i < count - config->maxReportCount; i++) {
        char reportID[KSID_SIZE];
        char path[KSCRS_MAX_PATH_LENGTH];
        if (kscrs_parseReportFilename(names[i].name, reportID) &&
            snprintf(path, sizeof(path), "%s/%s", config->reportsPath, names[i].name) < (int)sizeof(path)) {
            deleteReportAtPath(path, reportID, config);
        }
    }
    free(names);
}

// Public API

KSCrashInstallErrorCode kscrs_initialize(const KSCrashReportStoreCConfiguration *const configuration)
{
    KSCrashInstallErrorCode result = KSCrashInstallErrorNone;
    // The caller reads errno to say why, and logging and the unlock may each change it.
    int failure = 0;
    pthread_mutex_lock(&g_mutex);
    if (ksfu_makePath(configuration->reportsPath) == false) {
        failure = errno;
        KSLOG_ERROR(@"Could not create path: %s", configuration->reportsPath);
        result = KSCrashInstallErrorCouldNotCreatePath;
    } else {
        if (configuration->reportSidecarsPath != NULL) {
            ksfu_makePath(configuration->reportSidecarsPath);
        }
        if (configuration->runSidecarsPath != NULL) {
            ksfu_makePath(configuration->runSidecarsPath);
        }
        pruneReports(configuration);
    }
    pthread_mutex_unlock(&g_mutex);
    if (result != KSCrashInstallErrorNone) {
        errno = failure;
    }
    return result;
}

void kscrs_getNextCrashReport(const char *reportID, char *crashReportPathBuffer,
                              const KSCrashReportStoreCConfiguration *const configuration)
{
    // Deliberately outside g_mutex: this runs in the crash handler. The
    // atomic prefix is what keeps concurrent names distinct and ordered.
    getCrashReportPath(nextReportNs(), reportID, crashReportPathBuffer, configuration);
}

int kscrs_getReportCount(const KSCrashReportStoreCConfiguration *const configuration)
{
    pthread_mutex_lock(&g_mutex);
    int count = getReportCount(configuration);
    pthread_mutex_unlock(&g_mutex);
    return count;
}

static bool isReportFinalized(NSDictionary *dict)
{
    id section = dict[KSCrashField_Report];
    if (![section isKindOfClass:[NSDictionary class]]) {
        return false;
    }
    id val = section[KSCrashField_Finalized];
    return [val isKindOfClass:[NSNumber class]] && [val boolValue];
}

static void setReadStatus(KSCrashReportReadStatus *status, KSCrashReportReadStatus value)
{
    if (status != NULL) {
        *status = value;
    }
}

static char *readReportAtPath(const char *path, const char *reportID,
                              const KSCrashReportStoreCConfiguration *const config, KSCrashReportReadStatus *status)
{
    @autoreleasepool {
        char *rawReport;
        int rawLength = 0;
        if (!ksfu_readEntireFile(path, &rawReport, &rawLength, KSCRS_MAX_REPORT_SIZE)) {
            KSLOG_ERROR(@"Failed to load report at path: %s", path);
            setReadStatus(status, KSCrashReportReadStatusUnreadable);
            return NULL;
        }

        // Decode once at the top.
        // objc_precise_lifetime: rawReport is accessed again in the finalized-report
        // fast path below, so jsonData (which owns it via freeWhenDone:YES) must not
        // be released early by the optimizer.
        __attribute__((objc_precise_lifetime)) NSData *jsonData = [NSData dataWithBytesNoCopy:rawReport
                                                                                       length:(NSUInteger)rawLength
                                                                                 freeWhenDone:YES];
        // IgnoreNull: a report holds no nulls, so one found in an older or foreign
        // report resolves to absence rather than reaching a consumer.
        NSMutableDictionary *dict =
            [KSJSONCodec decode:jsonData
                        options:KSJSONDecodeOptionIgnoreNullInArray | KSJSONDecodeOptionIgnoreNullInObject |
                                KSJSONDecodeOptionKeepPartialObject
                          error:nil];
        if (![dict isKindOfClass:[NSDictionary class]]) {
            KSLOG_ERROR(@"Failed to decode report at path: %s", path);
            setReadStatus(status, KSCrashReportReadStatusUndecodable);
            return NULL;
        }

        // Fixup (timestamp conversion) always runs, even on finalized reports.
        NSDictionary *report = kscrf_fixupReportDict(dict);

        // Finalized reports already went through stitching, so skip it.
        if (!isReportFinalized(report)) {
            if (config != NULL) {
                // Run sidecars first so per-report data can override per-run data
                report = stitchRunSidecarsIntoReport(report, config, NULL);
                if (reportID != NULL) {
                    report = stitchReportSidecarsIntoReport(report, reportID, config, NULL);
                }
            }
            report = stitchFinalPassIntoReport(report, NULL);
        }

        // Encode once at the bottom
        NSData *encoded = [KSJSONCodec encode:report options:KSJSONEncodeOptionNone error:nil];
        if (!encoded) {
            KSLOG_ERROR(@"Failed to encode report at path: %s", path);
            setReadStatus(status, KSCrashReportReadStatusUnreadable);
            return NULL;
        }
        char *result = (char *)malloc(encoded.length + 1);
        if (!result) {
            setReadStatus(status, KSCrashReportReadStatusUnreadable);
            return NULL;
        }
        memcpy(result, encoded.bytes, encoded.length);
        result[encoded.length] = '\0';
        setReadStatus(status, KSCrashReportReadStatusOK);
        return result;
    }
}

char *kscrs_readReportAtPath(const char *path)
{
    pthread_mutex_lock(&g_mutex);
    const KSCrashReportStoreCConfiguration *config = g_hasStitchConfig ? &g_stitchConfig : NULL;
    char *result = readReportAtPath(path, NULL, config, NULL);
    pthread_mutex_unlock(&g_mutex);
    return result;
}

char *kscrs_readReportByPathAndID(const char *path, const char *reportID)
{
    pthread_mutex_lock(&g_mutex);
    const KSCrashReportStoreCConfiguration *config = g_hasStitchConfig ? &g_stitchConfig : NULL;
    char *result = readReportAtPath(path, reportID, config, NULL);
    pthread_mutex_unlock(&g_mutex);
    return result;
}

bool kscrs_finalizeReport(const char *reportPath, const char *reportID)
{
    if (reportPath == NULL || reportPath[0] == '\0' || !ksid_isValid(reportID)) {
        return false;
    }

    // Hold g_mutex for the entire read → stitch → write-back → sidecar
    // cleanup sequence so that a concurrent deletion cannot create a
    // window where the write-back resurrects a deleted report.
    pthread_mutex_lock(&g_mutex);

    if (!g_hasStitchConfig) {
        pthread_mutex_unlock(&g_mutex);
        return false;
    }

    @autoreleasepool {
        char *rawReport;
        int rawLength = 0;
        if (!ksfu_readEntireFile(reportPath, &rawReport, &rawLength, KSCRS_MAX_REPORT_SIZE)) {
            pthread_mutex_unlock(&g_mutex);
            return false;
        }

        // Decode once. IgnoreNull as in readReportAtPath: a report holds no nulls.
        NSData *jsonData = [NSData dataWithBytesNoCopy:rawReport length:(NSUInteger)rawLength freeWhenDone:YES];
        NSMutableDictionary *dict =
            [KSJSONCodec decode:jsonData
                        options:KSJSONDecodeOptionIgnoreNullInArray | KSJSONDecodeOptionIgnoreNullInObject |
                                KSJSONDecodeOptionKeepPartialObject
                          error:nil];
        if (![dict isKindOfClass:[NSDictionary class]]) {
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        // Already finalized, nothing to do
        if (isReportFinalized(dict)) {
            pthread_mutex_unlock(&g_mutex);
            return true;
        }

        // Fixup
        NSDictionary *report = kscrf_fixupReportDict(dict);
        bool stitchFailed = false;
        report = stitchRunSidecarsIntoReport(report, &g_stitchConfig, &stitchFailed);
        report = stitchReportSidecarsIntoReport(report, reportID, &g_stitchConfig, &stitchFailed);
        report = stitchFinalPassIntoReport(report, &stitchFailed);
        if (stitchFailed) {
            KSLOG_ERROR(@"Stitching failed for report %s, skipping finalization to allow retry on next read", reportID);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }

        // Set finalized flag directly on the dict
        NSMutableDictionary *finalDict;
        if ([report isKindOfClass:[NSMutableDictionary class]]) {
            finalDict = (NSMutableDictionary *)report;
        } else {
            finalDict = [report mutableCopy];
        }
        NSMutableDictionary *reportSection = finalDict[KSCrashField_Report];
        if ([reportSection isKindOfClass:[NSDictionary class]] &&
            ![reportSection isKindOfClass:[NSMutableDictionary class]]) {
            reportSection = [reportSection mutableCopy];
        } else if (![reportSection isKindOfClass:[NSDictionary class]]) {
            reportSection = [NSMutableDictionary dictionary];
        }
        reportSection[KSCrashField_Finalized] = @YES;
        finalDict[KSCrashField_Report] = reportSection;

        // Encode once
        NSData *encoded = [KSJSONCodec encode:finalDict options:KSJSONEncodeOptionNone error:nil];
        if (!encoded) {
            KSLOG_ERROR(@"Failed to encode finalized report");
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        // The stitch can grow a report past what every reader reads back. Leave the report as
        // it was written and fail: a caller that keeps it has it stitched at delivery instead,
        // and one that deletes a report it could not finalize loses it, as it would have lost
        // a finalized copy no reader can read.
        if (encoded.length > KSCRS_MAX_REPORT_SIZE) {
            KSLOG_ERROR(@"Finalized report would be %lu bytes, more than the store reads back; leaving it unfinalized",
                        (unsigned long)encoded.length);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }

        // Atomic write: write to .tmp then rename
        char tmpPath[KSCRS_MAX_PATH_LENGTH];
        int written = snprintf(tmpPath, sizeof(tmpPath), "%s" KSCRS_REPORT_WRITE_SUFFIX, reportPath);
        if (written < 0 || written >= (int)sizeof(tmpPath)) {
            KSLOG_ERROR(@"Report path too long for temp file: %s", reportPath);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        int fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) {
            KSLOG_ERROR(@"Failed to open temp file for finalization: %s (%s)", tmpPath, strerror(errno));
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        bool writeOk = ksfu_writeBytesToFD(fd, (const char *)encoded.bytes, (int)encoded.length);
        close(fd);

        if (!writeOk) {
            KSLOG_ERROR(@"Failed to write finalized report to %s", tmpPath);
            unlink(tmpPath);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }

        if (rename(tmpPath, reportPath) != 0) {
            KSLOG_ERROR(@"Failed to rename finalized report %s -> %s: %s", tmpPath, reportPath, strerror(errno));
            unlink(tmpPath);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }

        // Sidecars are not deleted here — they sit inert on disk (reads
        // skip stitching for finalized reports) and get cleaned up when
        // the report itself is deleted after consumption.

        pthread_mutex_unlock(&g_mutex);
        return true;
    }
}

char *kscrs_readReport(const char *reportID, const KSCrashReportStoreCConfiguration *const configuration,
                       KSCrashReportReadStatus *status)
{
    pthread_mutex_lock(&g_mutex);
    char path[KSCRS_MAX_PATH_LENGTH];
    char *result = NULL;
    if (findReportPath(reportID, path, configuration, NULL)) {
        result = readReportAtPath(path, reportID, configuration, status);
    } else {
        setReadStatus(status, KSCrashReportReadStatusUnreadable);
    }
    pthread_mutex_unlock(&g_mutex);
    return result;
}

char *kscrs_copyReportRunID(const char *reportID, const KSCrashReportStoreCConfiguration *const configuration)
{
    // g_mutex: kscrs_addUserReport writes the report path in place, so an
    // unlocked peek could read a half-written report.
    pthread_mutex_lock(&g_mutex);
    char path[KSCRS_MAX_PATH_LENGTH];
    char *result = NULL;
    if (findReportPath(reportID, path, configuration, NULL)) {
        // The extractor stops at report.run_id, so a report torn mid-write
        // still answers with its run.
        char runID[KSCRS_UUID_STRING_LENGTH + 1];
        if (kscrs_extractRunIdFromReportFile(path, runID, sizeof(runID)) == KSCrashRunIdResultFound) {
            result = strdup(runID);
        }
    }
    pthread_mutex_unlock(&g_mutex);
    return result;
}

typedef enum {
    PayloadStatusInjected,     // the returned data carries report.id == reportID
    PayloadStatusNotAnObject,  // decodable JSON but not an object: stored as given, never delivered
    PayloadStatusRejected,     // does not decode, or could not be re-encoded: the add must fail
} PayloadStatus;

/** The payload with report.id set to `reportID`. A payload that does not
 * open a JSON object is NotAnObject (stored as given, never delivered). One
 * that does must decode whole: a corrupt tail is Rejected rather than
 * re-encoded as its prefix, and an object that cannot be re-encoded is
 * Rejected rather than stored with a report.id not matching the filename.
 */
static NSData *payloadWithInjectedID(const char *report, int reportLength, const char *reportID,
                                     PayloadStatus *statusOut)
{
    @autoreleasepool {
        *statusOut = PayloadStatusNotAnObject;
        int first = 0;
        while (first < reportLength && isspace((unsigned char)report[first])) {
            first++;
        }
        if (first >= reportLength || report[first] != '{') {
            return nil;
        }
        *statusOut = PayloadStatusRejected;
        NSData *data = [NSData dataWithBytesNoCopy:(void *)report length:(NSUInteger)reportLength freeWhenDone:NO];
        NSError *error = nil;
        // Nulls stay: the payload is stored as the caller wrote it, id aside.
        NSMutableDictionary *dict = [KSJSONCodec decode:data options:KSJSONDecodeOptionNone error:&error];
        if (error != nil || ![dict isKindOfClass:[NSDictionary class]]) {
            return nil;
        }
        NSMutableDictionary *root = [dict isKindOfClass:[NSMutableDictionary class]] ? dict : [dict mutableCopy];
        id section = root[KSCrashField_Report];
        NSMutableDictionary *reportSection =
            [section isKindOfClass:[NSDictionary class]] ? [section mutableCopy] : [NSMutableDictionary dictionary];
        reportSection[KSCrashField_ID] = @(reportID);
        root[KSCrashField_Report] = reportSection;
        NSData *encoded = [KSJSONCodec encode:root options:KSJSONEncodeOptionNone error:nil];
        if (encoded != nil) {
            *statusOut = PayloadStatusInjected;
        }
        return encoded;
    }
}

bool kscrs_addUserReport(const char *report, int reportLength,
                         const KSCrashReportStoreCConfiguration *const configuration, char reportIDOut[KSID_SIZE])
{
    if (report == NULL || reportLength < 0 || reportIDOut == NULL) {
        return false;
    }
    pthread_mutex_lock(&g_mutex);
    // The report's own id is its identity when it carries a valid one;
    // otherwise one is minted and written into the payload, so the file's
    // report.id always matches its name.
    NSData *payload = nil;
    PayloadStatus payloadStatus = PayloadStatusRejected;
    if (kscrs_extractReportIdFromReportBytes(report, reportLength, reportIDOut, KSID_SIZE) != KSCrashRunIdResultFound) {
        ksid_generate(reportIDOut);
        payload = payloadWithInjectedID(report, reportLength, reportIDOut, &payloadStatus);
        if (payloadStatus == PayloadStatusRejected) {
            KSLOG_ERROR(@"Report payload does not decode whole; not storing the report");
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
    } else {
        // The extractor accepts any case, but the store's grammar (filenames,
        // listing) is lowercase; canonicalize and rewrite the payload so
        // report.id matches the filename. The rewrite is also the whole-decode
        // check an object payload must pass, id or no id.
        uuid_t parsed;
        if (uuid_parse(reportIDOut, parsed) != 0) {
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        uuid_unparse_lower(parsed, reportIDOut);
        payload = payloadWithInjectedID(report, reportLength, reportIDOut, &payloadStatus);
        if (payloadStatus == PayloadStatusRejected) {
            KSLOG_ERROR(@"Report payload does not decode whole; not storing the report");
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
    }
    const char *bytes = payload != nil ? payload.bytes : report;
    int length = payload != nil ? (int)payload.length : reportLength;
    // Every reader stops at KSCRS_MAX_REPORT_SIZE, so a larger file could be listed but never
    // read: refuse it here, on the bytes actually written, rather than store it.
    if ((size_t)length > KSCRS_MAX_REPORT_SIZE) {
        KSLOG_ERROR(@"Report is %d bytes, more than the store reads back; not storing the report", length);
        pthread_mutex_unlock(&g_mutex);
        return false;
    }
    char crashReportPath[KSCRS_MAX_PATH_LENGTH];
    // The id is the identity: re-adding an id already in the store overwrites
    // that report's file, so one id can never mean two files and a re-add is
    // idempotent. Only otherwise does the report get a fresh timestamped name.
    bool scanComplete = false;
    if (!findReportPath(reportIDOut, crashReportPath, configuration, &scanComplete)) {
        // Only a complete scan proves the id is absent. A failed one says
        // nothing, and minting a fresh name on it would file a second report
        // under an id already stored, outliving the transient failure that
        // caused it: refuse the add instead.
        if (!scanComplete) {
            KSLOG_ERROR(@"Could not enumerate %s; not storing the report", configuration->reportsPath);
            pthread_mutex_unlock(&g_mutex);
            return false;
        }
        getCrashReportPath(nextReportNs(), reportIDOut, crashReportPath, configuration);
    }
    // Write beside the target and rename over it, so a failed write on a
    // re-add cannot truncate the report already stored under that id.
    char tmpPath[KSCRS_MAX_PATH_LENGTH];
    int tmpLength = snprintf(tmpPath, sizeof(tmpPath), "%s" KSCRS_REPORT_WRITE_SUFFIX, crashReportPath);
    if (tmpLength < 0 || tmpLength >= (int)sizeof(tmpPath)) {
        KSLOG_ERROR(@"Report path too long for temp file: %s", crashReportPath);
        pthread_mutex_unlock(&g_mutex);
        return false;
    }
    bool written = false;
    int fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        KSLOG_ERROR(@"Could not open file %s: %s", tmpPath, strerror(errno));
    } else {
        written = ksfu_writeBytesToFD(fd, bytes, length);
        close(fd);
        if (written && rename(tmpPath, crashReportPath) != 0) {
            KSLOG_ERROR(@"Could not rename %s to %s: %s", tmpPath, crashReportPath, strerror(errno));
            written = false;
        }
        if (!written) {
            KSLOG_ERROR(@"Could not write report to %s", crashReportPath);
            unlink(tmpPath);
        }
    }
    pthread_mutex_unlock(&g_mutex);
    return written;
}

void kscrs_deleteAllReports(const KSCrashReportStoreCConfiguration *const configuration)
{
    pthread_mutex_lock(&g_mutex);
    ksfu_deleteContentsOfPath(configuration->reportsPath);
    if (configuration->reportSidecarsPath != NULL) {
        ksfu_deleteContentsOfPath(configuration->reportSidecarsPath);
    }
    // Run data (sidecars, .sessions) is shared with queued summaries and the
    // live run; orphaned run-data cleanup is deferred to
    // kscrs_reclaimAbandonedFiles, which the send flows run.
    pthread_mutex_unlock(&g_mutex);
}

bool kscrs_deleteReportWithID(const char *reportID, const KSCrashReportStoreCConfiguration *const configuration)
{
    pthread_mutex_lock(&g_mutex);
    bool removed = deleteReportWithID(reportID, configuration);
    pthread_mutex_unlock(&g_mutex);
    return removed;
}

bool kscrs_getReportSidecarFilePath(const char *monitorId, const char *name, const char *extension, char *pathBuffer,
                                    size_t pathBufferLength,
                                    const KSCrashReportStoreCConfiguration *const configuration)
{
    return getReportSidecarFilePath(configuration->reportSidecarsPath, monitorId, name, extension, pathBuffer,
                                    pathBufferLength);
}

bool kscrs_getReportSidecarFilePathForReport(const char *monitorId, const char *reportID, char *pathBuffer,
                                             size_t pathBufferLength,
                                             const KSCrashReportStoreCConfiguration *const configuration)
{
    return getReportSidecarFilePathForReport(configuration->reportSidecarsPath, monitorId, reportID, pathBuffer,
                                             pathBufferLength);
}

bool kscrs_getRunSidecarFilePath(const char *monitorId, char *pathBuffer, size_t pathBufferLength,
                                 const KSCrashReportStoreCConfiguration *const configuration)
{
    return getRunSidecarFilePath(configuration->runSidecarsPath, monitorId, pathBuffer, pathBufferLength);
}

bool kscrs_getRunSidecarFilePathForRunID(const char *monitorId, const char *runID, char *pathBuffer,
                                         size_t pathBufferLength,
                                         const KSCrashReportStoreCConfiguration *const configuration)
{
    if (configuration == NULL || monitorId == NULL || runID == NULL || runID[0] == '\0' || pathBuffer == NULL ||
        pathBufferLength == 0) {
        return false;
    }
    const char *runSidecarsPath = configuration->runSidecarsPath;
    if (runSidecarsPath == NULL) {
        return false;
    }
    // Reject non-UUID runIDs to prevent path traversal.
    uuid_t parsed;
    if (uuid_parse(runID, parsed) != 0) {
        return false;
    }
    return buildRunSidecarFilePath(runSidecarsPath, runID, monitorId, pathBuffer, pathBufferLength);
}

bool kscrs_getSummarySidecarFilePath(const char *runID, const char *extension, char *pathBuffer,
                                     size_t pathBufferLength,
                                     const KSCrashReportStoreCConfiguration *const configuration)
{
    if (configuration == NULL || runID == NULL || runID[0] == '\0' || extension == NULL || extension[0] == '\0' ||
        pathBuffer == NULL || pathBufferLength == 0) {
        return false;
    }
    const char *runSummariesPath = configuration->runSummariesPath;
    if (runSummariesPath == NULL) {
        return false;
    }
    // Reject non-UUID runIDs to prevent path traversal.
    uuid_t parsed;
    if (uuid_parse(runID, parsed) != 0) {
        return false;
    }
    // Path building only: read paths (the delivery stitches) must not mutate
    // disk. The session writer's call site creates the directory before
    // writing.
    if (snprintf(pathBuffer, pathBufferLength, "%s/%s.%s", runSummariesPath, runID, extension) >=
        (int)pathBufferLength) {
        return false;
    }
    return true;
}

// Whether name is a report name followed by suffix. Only such a name is the store's own
// temporary file; anything else in the reports directory is not the store's to remove.
static bool isReportNameWithSuffix(const char *name, size_t length, const char *suffix, size_t suffixLength)
{
    if (length != (size_t)KSCRS_REPORT_NAME_LENGTH + suffixLength ||
        strncmp(name + KSCRS_REPORT_NAME_LENGTH, suffix, suffixLength) != 0) {
        return false;
    }
    char reportName[KSCRS_REPORT_NAME_LENGTH + 1];
    memcpy(reportName, name, KSCRS_REPORT_NAME_LENGTH);
    reportName[KSCRS_REPORT_NAME_LENGTH] = '\0';
    char reportID[KSID_SIZE];
    return kscrs_parseReportFilename(reportName, reportID);
}

// Removes every file in the reports directory named a report name plus suffix. The caller
// guarantees no write that uses that suffix is in flight, so every such file is abandoned.
static void removeAbandonedFiles(const KSCrashReportStoreCConfiguration *const config, const char *suffix,
                                 size_t suffixLength)
{
    if (config->reportsPath == NULL) {
        return;
    }
    DIR *dir = opendir(config->reportsPath);
    if (dir == NULL) {
        return;
    }
    @autoreleasepool {
        // Every name is read before any is removed: removing entries while a directory is being
        // read is unspecified and can skip some.
        NSMutableArray<NSString *> *abandoned = [NSMutableArray array];
        struct dirent *ent;
        while ((ent = readdir(dir)) != NULL) {
            size_t length = strnlen(ent->d_name, sizeof(ent->d_name));
            if (!isReportNameWithSuffix(ent->d_name, length, suffix, suffixLength)) {
                continue;
            }
            char path[KSCRS_MAX_PATH_LENGTH];
            if (snprintf(path, sizeof(path), "%s/%s", config->reportsPath, ent->d_name) < (int)sizeof(path)) {
                [abandoned addObject:@(path)];
            }
        }
        closedir(dir);
        for (NSString *path in abandoned) {
            const char *cPath = path.fileSystemRepresentation;
            if (unlink(cPath) != 0) {
                int error = errno;
                if (error != ENOENT) {
                    KSLOG_ERROR(@"Could not remove abandoned file %s: %s", cPath, strerror(error));
                }
            }
        }
    }
}

// Run at the start of a take-in rather than at initialize, which is on the app's startup path, or
// in the reclaim, which would have to hold the take-in claim and so make a concurrent send skip
// its sources. A leftover is not a report name, so nothing reads it while it waits, and only an app
// that takes reports in can leave one. Not under g_mutex: the copies it removes are written
// outside the lock too, and the caller's claim keeps every other take-in out.
void kscrs_removeAbandonedTakeIns(const KSCrashReportStoreCConfiguration *const configuration)
{
    if (configuration == NULL) {
        return;
    }
    removeAbandonedFiles(configuration, KSCRS_REPORT_STAGING_SUFFIX, sizeof(KSCRS_REPORT_STAGING_SUFFIX) - 1);
}

void kscrs_reclaimAbandonedFiles(const KSCrashReportStoreCConfiguration *const configuration)
{
    if (configuration == NULL) {
        return;
    }
    pthread_mutex_lock(&g_mutex);
    // Under g_mutex no report write is in flight: kscrs_addUserReport and kscrs_finalizeReport
    // hold it for their temporary file's whole life. Swept apart from the run data reclaim, which
    // skips when it has no run id or cannot list the reports: an abandoned write needs neither.
    removeAbandonedFiles(configuration, KSCRS_REPORT_WRITE_SUFFIX, sizeof(KSCRS_REPORT_WRITE_SUFFIX) - 1);
    reclaimOrphanedRunData(configuration);
    pthread_mutex_unlock(&g_mutex);
}

// Renames sourcePath to destinationPath, never filing a second report under reportID. Under
// g_mutex, so the lister and the pruner never see a half-placed report. The id is looked up under
// the same lock as the rename: kscrs_addUserReport files a report under its own id while holding
// it, and RENAME_EXCL protects only the full name, so a report added under the same id with
// another timestamp would otherwise leave two files for one id, each listed and sent. The lookup
// is a directory scan because the other file's timestamp, and so its name, is not known here.
static KSCrashReportTakeInResult renameReportIn(const char *sourcePath, const char *destinationPath,
                                                const char *reportID,
                                                const KSCrashReportStoreCConfiguration *const configuration,
                                                int *errnoOut)
{
    pthread_mutex_lock(&g_mutex);
    char existingPath[KSCRS_MAX_PATH_LENGTH];
    bool scanComplete = false;
    if (findReportPath(reportID, existingPath, configuration, &scanComplete)) {
        pthread_mutex_unlock(&g_mutex);
        *errnoOut = EEXIST;
        return KSCrashReportTakeInResultExists;
    }
    if (!scanComplete) {
        // Only a complete scan proves the id is absent, so placing on a failed one could file a
        // second report under an id already stored.
        pthread_mutex_unlock(&g_mutex);
        *errnoOut = EIO;
        return KSCrashReportTakeInResultFailed;
    }
    int rc = renamex_np(sourcePath, destinationPath, RENAME_EXCL);
    *errnoOut = rc == 0 ? 0 : errno;
    pthread_mutex_unlock(&g_mutex);
    if (rc == 0) {
        return KSCrashReportTakeInResultTaken;
    }
    return *errnoOut == EEXIST ? KSCrashReportTakeInResultExists : KSCrashReportTakeInResultFailed;
}

// Copies sourcePath to stagingPath and flushes it. Not under g_mutex: the app's own threads
// take that lock to write user reports and finalize hangs, and a whole report's copy and
// flush must not hold them up.
static bool copyToStaging(const char *sourcePath, const char *stagingPath)
{
    unlink(stagingPath);
    if (copyfile(sourcePath, stagingPath, NULL, COPYFILE_DATA | COPYFILE_EXCL) != 0) {
        KSLOG_ERROR(@"Could not copy report %s to %s: %s", sourcePath, stagingPath, strerror(errno));
        return false;
    }
    int fd = open(stagingPath, O_RDONLY);
    bool flushed = fd >= 0 && fsync(fd) == 0;
    if (!flushed) {
        KSLOG_ERROR(@"Could not flush staged report %s: %s", stagingPath, strerror(errno));
    }
    if (fd >= 0) {
        close(fd);
    }
    return flushed;
}

KSCrashReportTakeInResult kscrs_takeInReport(const char *sourcePath, const char *reportID, uint64_t wallClockNs,
                                             const KSCrashReportStoreCConfiguration *const configuration)
{
    // The same id rule the lister applies: a report named with anything else is never listed,
    // pruned or deleted, and an id holding a path separator would name a file outside Reports.
    if (sourcePath == NULL || configuration == NULL || configuration->reportsPath == NULL || !ksid_isValid(reportID)) {
        return KSCrashReportTakeInResultFailed;
    }
    // Only a regular file becomes a report. Filed under a report name, a symlink would have the
    // store read whatever it points to, and a directory could never be read or removed, so it
    // would hold a place under the cap for good. lstat, so a link is judged as a link.
    struct stat sourceStat;
    if (lstat(sourcePath, &sourceStat) != 0 || !S_ISREG(sourceStat.st_mode)) {
        KSLOG_ERROR(@"Not taking in %s: it is not a regular file", sourcePath);
        return KSCrashReportTakeInResultFailed;
    }
    // Composed here rather than by the caller so the filename grammar has one home. Not a
    // crash path, so snprintf is allowed, and it reports truncation where strlcat would not.
    char destinationPath[KSCRS_MAX_PATH_LENGTH];
    if (snprintf(destinationPath, sizeof(destinationPath), "%s/%0*" PRIu64 "-%s%s", configuration->reportsPath,
                 KSCRS_REPORT_NAME_DIGITS, wallClockNs, reportID,
                 KSCRS_REPORT_FILENAME_SUFFIX) >= (int)sizeof(destinationPath)) {
        return KSCrashReportTakeInResultFailed;
    }

    int error = 0;
    KSCrashReportTakeInResult result = renameReportIn(sourcePath, destinationPath, reportID, configuration, &error);
    if (result == KSCrashReportTakeInResultFailed && error != EXDEV) {
        // Not copied: a caller that cannot move its file is usually one that cannot remove it
        // either, and a copy it can never remove would be taken in again after every delivery.
        KSLOG_ERROR(@"Could not take in report %s: %s", sourcePath, strerror(error));
        return result;
    }
    if (result == KSCrashReportTakeInResultFailed) {
        // Across volumes a rename is impossible, so the file is copied next to its destination
        // and renamed into place from there. The staging name is not a report name, so the lister
        // never sees a partial copy, and kscrs_removeAbandonedTakeIns removes one a crash leaves behind. The
        // source stays where it is; its owner removes it once told the report was taken.
        char stagingPath[KSCRS_MAX_PATH_LENGTH];
        if (snprintf(stagingPath, sizeof(stagingPath), "%s%s", destinationPath, KSCRS_REPORT_STAGING_SUFFIX) >=
            (int)sizeof(stagingPath)) {
            // Never unlink a truncated staging path: at the length limit it is the destination.
            KSLOG_ERROR(@"Could not take in report %s: its staging path is too long", sourcePath);
            return KSCrashReportTakeInResultFailed;
        }
        if (!copyToStaging(sourcePath, stagingPath)) {
            unlink(stagingPath);
            return KSCrashReportTakeInResultFailed;
        }
        result = renameReportIn(stagingPath, destinationPath, reportID, configuration, &error);
        if (result != KSCrashReportTakeInResultTaken) {
            if (result == KSCrashReportTakeInResultFailed) {
                KSLOG_ERROR(@"Could not take in staged report %s: %s", stagingPath, strerror(error));
            }
            unlink(stagingPath);
            return result;
        }
    }
    if (result == KSCrashReportTakeInResultTaken) {
        // A renamed file keeps its own protection rather than taking Reports' class D, so a report
        // written elsewhere could not be read before the first unlock after a reboot. Not under
        // g_mutex: a report deleted in between only makes this a no-op.
        ksfu_setDataProtectionAtPath(destinationPath, KSFUDataProtectionNone);
        // The caller may drop its copy once told the report was taken, so the rename that put the
        // report in place must reach the disk first. Unconfirmed, the caller keeps any copy it
        // still has. A moved file has none, so nothing changes for it. A copied file or a report
        // handed over in memory does: if this send delivers and deletes the report before the
        // caller offers it again, the next take-in stores and sends it a second time. That is
        // chosen over the alternative, telling the caller it was taken, where a power loss before
        // the directory reaches disk could undo the rename after the caller dropped its copy and
        // lose the report. The duplicate carries the same report.id, so a receiver can drop it.
        int dirFD = open(configuration->reportsPath, O_RDONLY);
        bool flushed = dirFD >= 0 && fsync(dirFD) == 0;
        if (!flushed) {
            KSLOG_ERROR(@"Could not flush %s after taking in a report: %s", configuration->reportsPath,
                        strerror(errno));
            result = KSCrashReportTakeInResultFailed;
        }
        if (dirFD >= 0) {
            close(dirFD);
        }
    }
    return result;
}

void kscrs_deleteReportsWithIDs(const char *const *reportIDs, int count,
                                const KSCrashReportStoreCConfiguration *const configuration)
{
    if (reportIDs == NULL || count <= 0 || configuration == NULL) {
        return;
    }
    // One listing for the whole batch: each name is matched against the ids, and deleted by the
    // name already listed rather than found again by a scan per id. The victims are kept at the
    // front of the listing.
    pthread_mutex_lock(&g_mutex);
    ReportName *names = NULL;
    int listed = listReportNames(&names, configuration);
    int victims = 0;
    for (int i = 0; i < listed; i++) {
        char reportID[KSID_SIZE];
        if (!kscrs_parseReportFilename(names[i].name, reportID)) {
            continue;
        }
        for (int j = 0; j < count; j++) {
            if (reportIDs[j] != NULL && strncmp(reportIDs[j], reportID, KSID_SIZE) == 0) {
                names[victims++] = names[i];
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_mutex);

    // Each deletion takes the lock on its own: the app's threads take g_mutex to add a report, and
    // a batch after a large backlog is hundreds of file and sidecar removals, so holding it for
    // all of them would stall those threads for the whole prune. A victim cannot change in
    // between in a way that matters: the caller has claimed it, so no send deletes it, and a
    // report re-added under its id keeps this name.
    for (int i = 0; i < victims; i++) {
        char reportID[KSID_SIZE];
        char path[KSCRS_MAX_PATH_LENGTH];
        if (!kscrs_parseReportFilename(names[i].name, reportID) ||
            snprintf(path, sizeof(path), "%s/%s", configuration->reportsPath, names[i].name) >= (int)sizeof(path)) {
            continue;
        }
        pthread_mutex_lock(&g_mutex);
        deleteReportAtPath(path, reportID, configuration);
        pthread_mutex_unlock(&g_mutex);
    }
    free(names);
}

