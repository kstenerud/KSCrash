//
//  KSCrashC.c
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

#include "KSCrashC.h"

#include "KSBinaryImageCache.h"
#include "KSCompilerDefines.h"
#include "KSCrashExceptionHandlingPlan+Private.h"
#include "KSCrashMonitor.h"
#include "KSCrashMonitorContext.h"
#include "KSCrashMonitorType+Private.h"
#include "KSCrashMonitorType.h"
#include "KSCrashMonitor_CPPException.h"
#include "KSCrashMonitor_Lifecycle.h"
#include "KSCrashMonitor_MachException.h"
#include "KSCrashMonitor_NSException.h"
#include "KSCrashMonitor_Resource.h"
#include "KSCrashMonitor_Signal.h"
#include "KSCrashMonitor_System.h"
#include "KSCrashMonitor_Termination.h"
#include "KSCrashMonitor_User.h"
#include "KSCrashMonitor_UserInfo.h"
#include "KSCrashMonitor_Watchdog.h"
#include "KSCrashMonitor_Zombie.h"
#include "KSCrashReportC.h"
#include "KSCrashReportFields.h"
#include "KSCrashReportFixer.h"
#include "KSCrashReportStoreC+Private.h"
#include "KSCrashRunContext.h"
#include "KSDynamicLinker.h"
#include "KSFileUtils.h"
#include "KSID.h"
#include "KSMemory.h"
#include "KSObjC.h"
#include "KSStackCursor_SelfThread.h"
#include "KSString.h"
#include "KSSystemCapabilities.h"
#include "KSThreadCache.h"

// #define KSLogger_LocalLevel TRACE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "KSLogger.h"

#define KSC_MAX_APP_NAME_LENGTH 100
#define KSC_UUID_STRING_LENGTH 36
#define KSC_RUN_ID_FILE_MODE 0644

// KSCrashCConfiguration is filled by Objective-C and Swift and read here as C;
// its layout only agrees while the monitor mask has NSUInteger's width.
_Static_assert(sizeof(KSCrashMonitorType) == sizeof(unsigned long), "KSCrashMonitorType must be NSUInteger-wide in C");

static const struct KSCrashMonitorMapping {
    KSCrashMonitorType type;
    KSCrashMonitorAPI *(*getAPI)(void);
} g_monitorMappings[] = {
// A platform without the mechanism gets no monitor for it, rather than an empty table registered
// in its place.
#if KSCRASH_HAS_MACH
    { KSCrashMonitorTypeMachException, kscm_machexception_getAPI },
#endif
#if KSCRASH_HAS_SIGNAL
    { KSCrashMonitorTypeSignal, kscm_signal_getAPI },
#endif
    { KSCrashMonitorTypeCPPException, kscm_cppexception_getAPI },
    { KSCrashMonitorTypeNSException, kscm_nsexception_getAPI },
    { KSCrashMonitorTypeUserReported, kscm_user_getAPI },
    { KSCrashMonitorTypeSystem, kscm_system_getAPI },
    { KSCrashMonitorTypeTermination, kscm_termination_getAPI },
    { KSCrashMonitorTypeApplicationState, kscm_lifecycle_getAPI },
    { KSCrashMonitorTypeZombie, kscm_zombie_getAPI },
    { KSCrashMonitorTypeHang, kscm_watchdog_getAPI },
    { KSCrashMonitorTypeUserInfo, kscm_userinfo_getAPI },
    { KSCrashMonitorTypeResource, kscm_resource_getAPI }
};

static const size_t g_monitorMappingCount = sizeof(g_monitorMappings) / sizeof(g_monitorMappings[0]);

// ============================================================================
#pragma mark - Globals -
// ============================================================================

/** True if KSCrash has been installed. */
static atomic_bool g_installed = false;
/** Whether the report call takes reports. It opens once the store and the pipeline are ready,
 *  before any monitor starts, so a monitor that reports from its own start-up (a MetricKit
 *  diagnostic delivered while the install goes on) is not refused. A reporter-only install never
 *  opens it: its store publishes only corpse captures. */
static atomic_bool g_acceptsReports = false;

/** Why the install failed, with code KSCrashInstallErrorNone while none has. A failed install is
 *  final: what fails one is the configuration or the device, and neither changes by asking again,
 *  so a later call returns the same failure rather than spend the app's launch time failing again.
 *  Written only by an install call, which its callers already run one at a time. Its strings are
 *  copies that nothing frees, since the failure is kept for the life of the process.
 */
static KSCrashInstallFailure g_installFailure = { .code = KSCrashInstallErrorNone };

/** How many install calls have returned g_installFailure: 0 while none has failed, 1 once the
 *  failing call has, and one more for each call after it. Atomic, and set to 1 only once
 *  g_installFailure is whole, because any thread may ask why the install failed: this is what
 *  keeps it from reading the failure while the failing call is still filling it in. The count
 *  lives here and not in g_installFailure, which no later call writes.
 */
static atomic_int g_installFailureCallCount = 0;

// Extension mode only: where a finished report is renamed to once written. The store itself
// writes into a staging directory below it, so a report is never visible to the app's ingest
// while this process is still writing it. NULL in a normal install, where the store's own
// Reports directory is the published one.
static const char *g_publishedReportsPath = NULL;

static bool g_shouldAddConsoleLogToReport = false;
static bool g_shouldPrintPreviousLog = false;
static char g_consoleLogPath[KSFU_MAX_PATH_LENGTH];
static KSCrashReportStoreCConfiguration g_reportStoreConfig;
static KSCrashWillWriteReportCallback g_willWriteReportCallback;
static KSCrashIsWritingReportCallback g_isWritingReportCallback;
static KSCrashDidWriteReportCallback g_didWriteReportCallback;
static KSCrashMonitorAPI g_plugins[KSC_MAX_PLUGINS];
static int g_pluginCount = 0;

// Run ID: a UUID generated once during kscrash_install(). In a normal app it is read-only after
// that, so it stays safe to access from crash handlers. It lives in a named section so a crash
// extension can locate it in a process corpse and load the crashed run's id
// into its own g_runIDSection (see kscrash_loadRunIDFromCorpse), stamping its report with the same id.
// The payload carries the namespace identifier because the section name can't (Mach-O section
// names are capped at 16 bytes): with two namespaced KSCrash copies in one app, both carry a
// __ks_runid section, and the loader must pick the copy matching its own namespace.
typedef struct {
    char namespaceID[64];
    char runID[KSC_UUID_STRING_LENGTH + 1];
} KSRunIDSectionPayload;

static KSRunIDSectionPayload g_runIDSection __attribute__((section("__DATA,__ks_runid"))) = {
    .namespaceID = KSCRASH_NS_STRING("KSCrash"),
};

// Previous run's ID, read from Data/last_run_id during install.
// Used by the Lifecycle monitor to find the previous sidecar.
static char g_lastRunID[KSC_UUID_STRING_LENGTH + 1];

// ============================================================================
#pragma mark - Utility -
// ============================================================================

/** Generate a new run ID, read the previous run's ID from disk, and persist the new one.
 *  After this call both g_runIDSection.runID and g_lastRunID are available.
 *
 *  @param fd last_run_id, open for reading and writing, or -1 if it could not be opened. Closed
 *         here.
 *  @param path last_run_id's path, for the log.
 */
static void rotateRunID(int fd, const char *path)
{
    uuid_t uuid;
    uuid_generate(uuid);
    uuid_unparse_lower(uuid, g_runIDSection.runID);

    g_lastRunID[0] = '\0';
    if (fd < 0) {
        return;
    }

    ssize_t n = read(fd, g_lastRunID, KSC_UUID_STRING_LENGTH);
    if (n == KSC_UUID_STRING_LENGTH) {
        g_lastRunID[KSC_UUID_STRING_LENGTH] = '\0';
        // Reject non-UUID values to prevent path traversal via crafted file.
        uuid_t parsed;
        if (uuid_parse(g_lastRunID, parsed) != 0) {
            KSLOG_ERROR("last_run_id is not a valid UUID, ignoring");
            g_lastRunID[0] = '\0';
        }
    } else if (n < 0) {
        KSLOG_ERROR("Failed to read last_run_id: %s", strerror(errno));
        g_lastRunID[0] = '\0';
    } else if (n > 0) {
        KSLOG_ERROR("last_run_id has unexpected length %zd (expected %d), ignoring", n, KSC_UUID_STRING_LENGTH);
        g_lastRunID[0] = '\0';
    }
    // n == 0: empty file (first run), g_lastRunID already cleared above.

    // Always attempt to write the new run ID, even if truncate/seek fail.
    // A partial failure here leaves a malformed file that UUID validation
    // will reject on next launch — better than leaving a stale ID that
    // points to the wrong sidecar.
    if (ftruncate(fd, 0) != 0) {
        KSLOG_ERROR("Failed to truncate %s: %s", path, strerror(errno));
    }
    if (lseek(fd, 0, SEEK_SET) == (off_t)-1) {
        KSLOG_ERROR("Failed to seek in %s: %s", path, strerror(errno));
    }
    if (!ksfu_writeBytesToFD(fd, g_runIDSection.runID, KSC_UUID_STRING_LENGTH)) {
        KSLOG_ERROR("Failed to write new run ID to %s", path);
    }
    close(fd);
}

// Published once by install, and NULL before that. The string is never freed, so a pointer a reader
// took stays valid for the life of the process.
static _Atomic(const char *) g_deviceID = NULL;

/** readOrCreateDeviceID on a file already open for reading and writing.
 *
 *  @param fd The open device ID file, positioned at its start. The caller closes it.
 *  @param path The file's path, for logging and for keeping it out of backups.
 *  @param outDeviceID Receives the ID, as readOrCreateDeviceID fills it.
 *  @return true if the ID is the one the file holds.
 */
static bool readOrCreateDeviceIDInFile(int fd, const char *path, char outDeviceID[KSID_SIZE])
{
    bool isStored = false;
    ssize_t bytesRead = read(fd, outDeviceID, KSID_LENGTH);
    if (bytesRead < 0) {
        // The file may hold a good ID this read could not get at, so it is left alone.
        KSLOG_ERROR("Could not read %s: %s", path, strerror(errno));
        ksid_generate(outDeviceID);
        return false;
    }
    if (bytesRead == KSID_LENGTH) {
        outDeviceID[KSID_LENGTH] = '\0';
        isStored = ksid_isValid(outDeviceID);
    }
    if (!isStored) {
        ksid_generate(outDeviceID);
        if (ftruncate(fd, 0) == 0 && lseek(fd, 0, SEEK_SET) != (off_t)-1 &&
            ksfu_writeBytesToFD(fd, outDeviceID, KSID_LENGTH)) {
            isStored = true;
            // A backup restored onto another device would give both devices this ID.
            (void)ksfu_excludeFromBackupAtPath(path);
        } else {
            KSLOG_ERROR("Failed to write %s", path);
        }
    }
    return isStored;
}

/** Reads the device ID from the file at path, or stores a new one there when it holds no valid ID.
 *
 *  @param path The device ID file.
 *  @param outDeviceID Receives the ID. It is filled even when the file cannot be read or written,
 *                     with an ID for this run only: unmatched, but not shared by every device of the
 *                     same model.
 *  @return true if the ID is the one the file holds.
 */
static bool readOrCreateDeviceID(const char *path, char outDeviceID[KSID_SIZE])
{
    int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, KSC_RUN_ID_FILE_MODE);
    if (fd < 0) {
        KSLOG_ERROR("Could not open %s: %s", path, strerror(errno));
        ksid_generate(outDeviceID);
        return false;
    }
    bool isStored = readOrCreateDeviceIDInFile(fd, path, outDeviceID);
    close(fd);
    return isStored;
}

/** Publishes the device ID kept in Data/device_id, which stays for as long as the app is installed.
 *  Must be called after the Data directory exists, and before the monitors are enabled.
 */
static void loadDeviceID(const char *installPath)
{
    char deviceID[KSID_SIZE];
    char path[KSFU_MAX_PATH_LENGTH];
    if (snprintf(path, sizeof(path), "%s/" KSCRS_DEFAULT_DATA_FOLDER "/device_id", installPath) >= (int)sizeof(path)) {
        KSLOG_ERROR("device_id path too long");
        ksid_generate(deviceID);
    } else {
        (void)readOrCreateDeviceID(path, deviceID);
    }
    const char *published = strdup(deviceID);
    if (published != NULL) {
        atomic_store_explicit(&g_deviceID, published, memory_order_release);
    }
}

const char *kscrash_getDeviceID(void)
{
    const char *deviceID = atomic_load_explicit(&g_deviceID, memory_order_acquire);
    return deviceID != NULL ? deviceID : "";
}

static void printPreviousLog(const char *filePath)
{
    char *data;
    int length;
    if (ksfu_readEntireFile(filePath, &data, &length, 0)) {
        printf("\nvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv Previous Log vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv\n\n");
        printf("%s\n", data);
        free(data);
        printf("^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^\n\n");
        fflush(stdout);
    }
}

// ============================================================================
#pragma mark - Callback Adapters -
// ============================================================================

// ============================================================================
#pragma mark - Callbacks -
// ============================================================================

/** A destination that passes bytes on to another one, and refuses the write that would make the
 * report larger than the store reads back (KSCRS_MAX_REPORT_SIZE). A report the store cannot read
 * is never delivered, so a completed report over the limit is not stored at all.
 */
typedef struct {
    KSCrashReportDestination inner;
    size_t written;
} CappedDestination;

static bool cappedOpen(void *context)
{
    CappedDestination *capped = context;
    return capped->inner.open(capped->inner.context);
}

static bool cappedWrite(const char *data, int length, void *context)
{
    CappedDestination *capped = context;
    // `written` never passes the limit, so the subtraction cannot wrap.
    if (length < 0 || (size_t)length > KSCRS_MAX_REPORT_SIZE - capped->written) {
        KSLOG_ERROR("A completed report is larger than the store reads back (%zu bytes); not storing it",
                    (size_t)KSCRS_MAX_REPORT_SIZE);
        return false;
    }
    capped->written += (size_t)length;
    return capped->inner.write(data, length, capped->inner.context);
}

static bool cappedFlush(void *context)
{
    CappedDestination *capped = context;
    return capped->inner.flush(capped->inner.context);
}

static void cappedClose(void *context)
{
    CappedDestination *capped = context;
    capped->inner.close(capped->inner.context);
}

/** Wraps a destination so that a report written to it stays within the store's readable size.
 *
 * @param capped Storage for the wrapper, which outlives the returned destination.
 *
 * @param inner The destination the bytes go to.
 *
 * @return The wrapping destination.
 */
static KSCrashReportDestination cappedDestination(CappedDestination *capped, KSCrashReportDestination inner)
{
    *capped = (CappedDestination) { .inner = inner, .written = 0 };
    return (KSCrashReportDestination) {
        .open = cappedOpen, .write = cappedWrite, .flush = cappedFlush, .close = cappedClose, .context = capped
    };
}

/** Hands the report built in the event's memory to the event's completion, which writes the
 * finished report to the event's file.
 *
 * @param monitorContext The event, whose report is in its memory.
 *
 * @return true when the finished report is in the file. A file left part written is removed.
 */
static bool completeReportInMemory(KSCrash_MonitorContext *monitorContext)
{
    const KSCrashReportMemory *built = &monitorContext->reportMemory;
    KSCrashReportFile *file = &monitorContext->reportFile;
    CappedDestination capped;
    KSCrashReportDestination fileDestination = cappedDestination(&capped, kscrd_fileDestination(file));
    // The completion opens the file once it has a report to put in it, so a completion that
    // gives up leaves no file behind.
    const bool isComplete = !built->failed && built->length > 0 &&
                            monitorContext->completeReport(built->bytes, built->length, &fileDestination,
                                                           monitorContext->completeReportContext) &&
                            file->created && fileDestination.flush(fileDestination.context);
    fileDestination.close(fileDestination.context);
    if (!isComplete && file->created) {
        ksfu_removeFile(file->path, false, NULL);
        file->created = false;
    }
    return isComplete;
}

/** Called when a crash occurs.
 *
 * This function gets passed as a callback to a crash handler.
 */
static void onExceptionEvent(struct KSCrash_MonitorContext *monitorContext, KSCrash_ReportResult *result)
{
    // Check if the user wants to modify the plan for this crash.
    if (g_willWriteReportCallback) {
        KSCrash_ExceptionHandlingPlan plan = ksexc_monitorContextToPlan(monitorContext);
        g_willWriteReportCallback(&plan, monitorContext);
        ksexc_modifyMonitorContextUsingPlan(monitorContext, &plan);
    }

    // If we shouldn't write a report, then there's nothing left to do here.
    if (!monitorContext->requirements.shouldWriteReport) {
        if (result) {
            result->skipped = true;
        }
        return;
    }

    monitorContext->consoleLogPath = g_shouldAddConsoleLogToReport ? g_consoleLogPath : NULL;

    if (monitorContext->requirements.crashedDuringExceptionHandling && monitorContext->writtenReportPath[0] != '\0') {
        // Rewrite the report the crashed handler was writing, named by its own context
        // rather than by a process-wide record of the last report: with two reports being
        // written at once, that record names whichever finished most recently, which can
        // belong to a handler that is perfectly healthy.
        //
        // The rewritten file keeps its identity: the id is parsed from the path's own
        // filename (async-signal-safe), so it can never pair with another crash's id the
        // way a second id global could.
        const char *interruptedPath = monitorContext->writtenReportPath;
        char recrashReportID[KSID_SIZE] = { 0 };
        const char *filename = strrchr(interruptedPath, '/');
        filename = filename != NULL ? filename + 1 : interruptedPath;
        kscrs_parseReportFilename(filename, recrashReportID);
        kscrashreport_writeRecrashReport(monitorContext, interruptedPath, recrashReportID);
    } else {
        // Memory grows on the heap and a completion is arbitrary code, so an event that needs
        // async safety and asks for them gets no report rather than either in a crash handler.
        if (monitorContext->completeReport != NULL && kscexc_requiresAsyncSafety(monitorContext->requirements)) {
            return;
        }

        // A file with no path of its own gets its place in the store, under the event id
        // minted with the context, which is the report's identity.
        KSCrashReportFile *file = &monitorContext->reportFile;
        const bool isInStore = file->path == NULL;
        if (isInStore) {
            char storePath[KSFU_MAX_PATH_LENGTH];
            kscrs_getNextCrashReport(monitorContext->eventID, storePath, &g_reportStoreConfig);
            strlcpy(monitorContext->writtenReportPath, storePath, sizeof(monitorContext->writtenReportPath));
            file->path = monitorContext->writtenReportPath;
        }

        bool written = kscrashreport_writeStandardReportTo(monitorContext, &monitorContext->reportDestination) ==
                       KSCrashReportWriteStatusOK;
        if (written && monitorContext->completeReport != NULL) {
            written = completeReportInMemory(monitorContext);
        }
        if (monitorContext->reportMemory.bytes != NULL) {
            // Only a report built in memory gets here, which no crash handler asks for.
            free(monitorContext->reportMemory.bytes);
            monitorContext->reportMemory = (KSCrashReportMemory) { 0 };
        }
        if (!written || !file->created) {
            // No file exists, so there is no report to hand back or announce.
            return;
        }
        if (!isInStore) {
            // No store ID for a file outside the store, but report the write in the result so
            // a caller can tell it happened.
            if (result) {
                strlcpy(result->path, file->path, sizeof(result->path));
            }
            return;
        }
        const char *crashReportFilePath = file->path;
        bool published = true;
        if (g_publishedReportsPath != NULL) {
            // Extension mode: the store wrote into its staging directory, out of sight of the
            // app's ingest, which renames whatever it finds in Reports and would otherwise move
            // a file this process is still writing. The file is complete now, so publish it.
            const char *filename = strrchr(crashReportFilePath, '/');
            filename = filename != NULL ? filename + 1 : crashReportFilePath;
            char publishedPath[KSFU_MAX_PATH_LENGTH];
            if (snprintf(publishedPath, sizeof(publishedPath), "%s/%s", g_publishedReportsPath, filename) <
                    (int)sizeof(publishedPath) &&
                rename(crashReportFilePath, publishedPath) == 0) {
                strlcpy(monitorContext->writtenReportPath, publishedPath, sizeof(monitorContext->writtenReportPath));
            } else {
                // The app will never see it, so the caller must not be told it was written;
                // the next extension install sweeps the staging directory.
                KSLOG_ERROR("Could not publish report %s: %s", crashReportFilePath, strerror(errno));
                published = false;
            }
        }

        if (result && published) {
            strlcpy(result->reportId, monitorContext->eventID, sizeof(result->reportId));
            strlcpy(result->path, monitorContext->writtenReportPath, sizeof(result->path));
        }
        if (g_didWriteReportCallback != NULL) {
            KSCrash_ExceptionHandlingPlan plan = ksexc_monitorContextToPlan(monitorContext);
            g_didWriteReportCallback(&plan, monitorContext->eventID);
        }
    }
}

static void onFinalizeReport(__unused struct KSCrash_MonitorContext *monitorContext, const KSCrash_ReportResult *result)
{
    kscrs_finalizeReport(result->path, result->reportId);
}

static bool isBuiltInMonitorTableID(const char *monitorID);

bool kscrash_isBuiltInMonitorID(const char *monitorID)
{
    if (monitorID == NULL) {
        return false;
    }
    // Not a monitor in the table: the profiler writes its reports under this id, and a
    // plugin registered under it would be asked for a section in every one of them. The
    // corpse id is not reserved: the corpse monitor is a plugin the app registers itself,
    // and the registry refuses a second monitor under any id.
    if (strncmp(monitorID, KSCrashExcType_Profile, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
        return true;
    }
    return isBuiltInMonitorTableID(monitorID);
}

static bool isBuiltInMonitorTableID(const char *monitorID)
{
    for (size_t i = 0; i < g_monitorMappingCount; i++) {
        KSCrashMonitorAPI *api = g_monitorMappings[i].getAPI();
        if (api == NULL || api->monitorId == NULL) {
            continue;
        }
        const char *id = api->monitorId(api->context);
        if (id != NULL && strncmp(id, monitorID, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
            return true;
        }
    }
    return false;
}

static void uninstallPluginMonitors(void);

/** Fills in why an install step failed.
 *
 * @param failure The install call's failure, or NULL when the caller keeps none.
 *
 * @param code What failed.
 *
 * @param path The path the failure is about, or NULL. Copied.
 *
 * @param systemError The errno of the system call that failed, or 0.
 *
 * @param monitorID The id of the monitor the failure is about, or NULL. Copied.
 *
 * @return `code`, so a step fails in one statement.
 */
static KSCrashInstallErrorCode failInstall(KSCrashInstallFailure *failure, KSCrashInstallErrorCode code,
                                           const char *path, int systemError, const char *monitorID)
{
    if (failure != NULL) {
        failure->code = code;
        failure->path = path != NULL ? strdup(path) : NULL;
        failure->systemError = systemError;
        failure->monitorID = monitorID != NULL ? strdup(monitorID) : NULL;
    }
    return code;
}

/** Fills in the failure of an install step whose path does not fit its buffer. The failure
 *  keeps the whole path, which is why it is built here and not taken from that buffer.
 *
 * @param failure The install call's failure, or NULL when the caller keeps none.
 *
 * @param directory The directory the path is in.
 *
 * @param name The rest of the path, below `directory`.
 *
 * @return KSCrashInstallErrorPathTooLong.
 */
static KSCrashInstallErrorCode failInstallWithLongPath(KSCrashInstallFailure *failure, const char *directory,
                                                       const char *name)
{
    char *path = NULL;
    if (asprintf(&path, "%s/%s", directory, name) < 0) {
        path = NULL;
    }
    KSCrashInstallErrorCode code = failInstall(failure, KSCrashInstallErrorPathTooLong, path, 0, NULL);
    free(path);
    return code;
}

// false when the plugin count exceeds the cap or the registry refuses one (an id already
// registered, say): nothing stays registered then, and the install fails rather than
// silently dropping the coverage the caller configured. `failure` receives why, and may be NULL.
static bool setPluginMonitors(KSCrashMonitorAPI *apis, int count, KSCrashInstallFailure *failure)
{
    g_pluginCount = 0;
    if (apis == NULL || count <= 0) {
        return true;
    }
    if (count > KSC_MAX_PLUGINS) {
        KSLOG_ERROR("%d plugins exceed the %d cap; failing the install", count, KSC_MAX_PLUGINS);
        failInstall(failure, KSCrashInstallErrorCouldNotRegisterPlugin, NULL, 0, NULL);
        return false;
    }
    for (int i = 0; i < count; i++) {
        g_plugins[i] = apis[i];
        if (!kscm_addPluginMonitor(&g_plugins[i])) {
            const char *id = g_plugins[i].monitorId != NULL ? g_plugins[i].monitorId(g_plugins[i].context) : NULL;
            KSLOG_ERROR("The registry refused plugin \"%s\"; failing the install", id != NULL ? id : "<unset>");
            failInstall(failure, KSCrashInstallErrorCouldNotRegisterPlugin, NULL, 0, id);
            uninstallPluginMonitors();
            return false;
        }
        g_pluginCount++;
    }
    return true;
}

// Undoes setPluginMonitors. The registry's entries hold copies of these tables,
// whose context fields are unretained references owned by the caller: a failed
// install releases them, so the entries must go before they dangle. Only a failed
// install gets here, so asking each plugin for its id again costs a normal run nothing.
static void uninstallPluginMonitors(void)
{
    for (int i = 0; i < g_pluginCount; i++) {
        kscm_removeMonitor(g_plugins[i].monitorId(g_plugins[i].context));
    }
    g_pluginCount = 0;
}

static void setMonitors(KSCrashMonitorType monitorTypes)
{
    // The required set (infrastructure plus UserReported) is always on; see
    // KSCrashMonitorTypeRequired.
    const KSCrashMonitorType effectiveMonitorTypes = monitorTypes | KSCrashMonitorTypeRequired;

    for (size_t i = 0; i < g_monitorMappingCount; i++) {
        KSCrashMonitorAPI *api = g_monitorMappings[i].getAPI();
        if (api != NULL) {
            if (effectiveMonitorTypes & g_monitorMappings[i].type) {
                kscm_addBuiltInMonitor(api);
            } else {
                kscm_removeMonitor(api->monitorId(api->context));
            }
        }
    }
}

// Disables and removes every monitor an install registered, so a failed install leaves nothing
// running and nothing pointing at plugin objects its caller releases.
static void uninstallMonitors(void)
{
    uninstallPluginMonitors();
    for (size_t i = 0; i < g_monitorMappingCount; i++) {
        KSCrashMonitorAPI *api = g_monitorMappings[i].getAPI();
        if (api != NULL) {
            kscm_removeMonitor(api->monitorId(api->context));
        }
    }
}

static void handleConfiguration(KSCrashCConfiguration *configuration)
{
    g_reportStoreConfig = KSCrashReportStoreCConfiguration_Default();
    g_reportStoreConfig.maxReportCount = configuration->maxReportCount;
    g_reportStoreConfig.maxRunSummaryCount = configuration->maxRunSummaryCount;

    kstc_setSearchQueueNames(configuration->enableQueueNameSearch);
    kscrashreport_setIntrospectMemory(configuration->enableMemoryIntrospection);
    if (configuration->doNotIntrospectClasses.strings != NULL) {
        kscrashreport_setDoNotIntrospectClasses(configuration->doNotIntrospectClasses.strings,
                                                configuration->doNotIntrospectClasses.length);
    }

    g_isWritingReportCallback = configuration->isWritingReportCallback;
    kscrashreport_setIsWritingReportCallback(g_isWritingReportCallback);
    kscm_watchdog_setReportsHangs(configuration->enableHangReporting);
    kscm_resource_setReportsCPUExceptions(configuration->enableCPUExceptionReporting);
    kscrashreport_setCompactBinaryImages(configuration->enableCompactBinaryImages);
    kssc_setSwiftAsyncStackTracesEnabled(configuration->enableSwiftAsyncStackTraces);
    g_shouldAddConsoleLogToReport = configuration->addConsoleLogToReport;
    g_shouldPrintPreviousLog = configuration->printPreviousLogOnStartup;
    g_willWriteReportCallback = configuration->willWriteReportCallback;
    g_didWriteReportCallback = configuration->didWriteReportCallback;

    if (configuration->enableSwapCxaThrow) {
        kscm_enableSwapCxaThrow();
    }
}
static bool getReportSidecarFilePathCallback(const char *monitorId, const char *name, const char *extension,
                                             char *pathBuffer, size_t pathBufferLength)
{
    return kscrs_getReportSidecarFilePath(monitorId, name, extension, pathBuffer, pathBufferLength,
                                          &g_reportStoreConfig);
}

static bool getReportSidecarPathCallback(const char *monitorId, const char *reportID, char *pathBuffer,
                                         size_t pathBufferLength)
{
    return kscrs_getReportSidecarFilePathForReport(monitorId, reportID, pathBuffer, pathBufferLength,
                                                   &g_reportStoreConfig);
}

static bool getRunSidecarPathCallback(const char *monitorId, char *pathBuffer, size_t pathBufferLength)
{
    return kscrs_getRunSidecarFilePath(monitorId, pathBuffer, pathBufferLength, &g_reportStoreConfig);
}

static bool getRunSidecarPathForRunIDCallback(const char *monitorId, const char *runID, char *pathBuffer,
                                              size_t pathBufferLength)
{
    return kscrs_getRunSidecarFilePathForRunID(monitorId, runID, pathBuffer, pathBufferLength, &g_reportStoreConfig);
}

static bool getSummarySidecarPathCallback(const char *runID, const char *extension, char *pathBuffer,
                                          size_t pathBufferLength)
{
    // maxRunSummaryCount only gates .run persistence. Sessions are recorded
    // either way so crash reports keep their session id; stale session files
    // are reclaimed at the end of any send flow.
    return kscrs_getSummarySidecarFilePath(runID, extension, pathBuffer, pathBufferLength, &g_reportStoreConfig);
}

/** Sets a path to class D (no protection).
 *
 * @return false if the path exists and its protection could not be set. A path that does not
 *         exist yet is created later, inside a folder that is already class D.
 */
static bool setDataProtectionNone(const char *path)
{
    return ksfu_setDataProtectionAtPath(path, KSFUDataProtectionNone) || access(path, F_OK) != 0;
}

/** Whether `path` reads back as class D. A file system that keeps no classes, like a Mac running
 *  a Mac Catalyst or an iOS app, accepts a class and then reads back its default.
 */
static bool readsBackDataProtectionNone(const char *path)
{
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    bool isNone = ksfu_getDataProtection(fd) == KSFUDataProtectionNone;
    close(fd);
    return isNone;
}

/** Sets the store's folders to class D (no protection), so reports can be written and read before
 *  the first unlock after a reboot. An install from an earlier version created them under the
 *  default class, which they keep although the install path is now class D. Runs is created
 *  later, with the first run summary; a folder that does not exist yet is skipped quietly. The
 *  per-monitor folders under Sidecars last across launches too, and a plugin's report sidecar is
 *  an ordinary file that takes its folder's class, so they are set as well. A run's sidecar
 *  folder is new every run and takes RunSidecars' class.
 *
 * @return false if a folder that exists could not be set.
 */
static bool setStoreDataProtectionNone(void)
{
    bool isComplete = true;
    const char *const directories[] = {
        g_reportStoreConfig.reportsPath,
        g_reportStoreConfig.reportSidecarsPath,
        g_reportStoreConfig.runSidecarsPath,
        g_reportStoreConfig.runSummariesPath,
        g_publishedReportsPath,
    };
    for (size_t i = 0; i < sizeof(directories) / sizeof(directories[0]); i++) {
        if (directories[i] != NULL && !setDataProtectionNone(directories[i])) {
            isComplete = false;
        }
    }

    if (g_reportStoreConfig.reportSidecarsPath == NULL) {
        return isComplete;
    }
    DIR *dir = opendir(g_reportStoreConfig.reportSidecarsPath);
    if (dir == NULL) {
        return isComplete && errno == ENOENT;
    }
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (ent->d_type != DT_DIR || ent->d_name[0] == '.') {
            continue;
        }
        char path[KSFU_MAX_PATH_LENGTH];
        if (snprintf(path, sizeof(path), "%s/%s", g_reportStoreConfig.reportSidecarsPath, ent->d_name) <
                (int)sizeof(path) &&
            !setDataProtectionNone(path)) {
            isComplete = false;
        }
    }
    closedir(dir);
    return isComplete;
}

/** Fill any unset report store paths with their defaults under installPath.
 *  Shared by both install entry points so a store configured either way scans the same layout.
 *  `failure` receives why, when it fails.
 */
static KSCrashInstallErrorCode resolveStoreConfigDefaults(const char *const installPath, KSCrashInstallFailure *failure)
{
    char path[KSFU_MAX_PATH_LENGTH];

    // The store directories live under the install root, by the names the
    // Swift install's Locations derive from the same constants.
    const struct {
        const char *folder;
        const char **field;
    } storeDirectories[] = {
        { KSCRS_DEFAULT_REPORTS_FOLDER, &g_reportStoreConfig.reportsPath },
        { KSCRS_DEFAULT_REPORT_SIDECARS_FOLDER, &g_reportStoreConfig.reportSidecarsPath },
        { KSCRS_DEFAULT_RUN_SIDECARS_FOLDER, &g_reportStoreConfig.runSidecarsPath },
        { KSCRS_DEFAULT_RUNS_FOLDER, &g_reportStoreConfig.runSummariesPath },
    };
    for (size_t i = 0; i < sizeof(storeDirectories) / sizeof(storeDirectories[0]); i++) {
        if (snprintf(path, sizeof(path), "%s/%s", installPath, storeDirectories[i].folder) >= (int)sizeof(path)) {
            KSLOG_ERROR("%s path is too long.", storeDirectories[i].folder);
            return failInstallWithLongPath(failure, installPath, storeDirectories[i].folder);
        }
        *storeDirectories[i].field = strdup(path);
        if (*storeDirectories[i].field == NULL) {
            return failInstall(failure, KSCrashInstallErrorCouldNotInitializeStore, NULL, ENOMEM, NULL);
        }
    }

    return KSCrashInstallErrorNone;
}

// ============================================================================
#pragma mark - API -
// ============================================================================

/** The verdict an install call gets before it runs: already installed, the earlier failure, or
 *  none when this call is the one that installs.
 */
static KSCrashInstallErrorCode earlierInstallResult(void)
{
    if (g_installed) {
        KSLOG_DEBUG("Crash reporter already installed.");
        return KSCrashInstallErrorAlreadyInstalled;
    }
    if (g_installFailure.code != KSCrashInstallErrorNone) {
        int callCount = atomic_fetch_add(&g_installFailureCallCount, 1) + 1;
        KSLOG_ERROR("The install already failed (%d); not trying again (install call %d).", g_installFailure.code,
                    callCount);
    }
    return g_installFailure.code;
}

/** Ends an install call. A failed one is recorded as final, with what its failing step filled
 *  in, and whatever it registered is uninstalled.
 *
 * @param result What the install returned.
 *
 * @param failure What the failing step filled in. Taken over: its strings are kept.
 *
 * @return `result`.
 */
static KSCrashInstallErrorCode finishInstall(KSCrashInstallErrorCode result, KSCrashInstallFailure failure)
{
    if (result != KSCrashInstallErrorNone) {
        uninstallMonitors();
        failure.code = result;
        g_installFailure = failure;
        atomic_store(&g_installFailureCallCount, 1);
    }
    return result;
}

static KSCrashInstallErrorCode install(const char *const installPath, KSCrashCConfiguration *configuration,
                                       KSCrashInstallFailure *failure);
static KSCrashInstallErrorCode installForCorpseReporting(const char *const installPath, KSCrashMonitorAPI *pluginAPIs,
                                                         int pluginCount, KSCrashInstallFailure *failure);

KSCrashInstallErrorCode kscrash_install(const char *const installPath, KSCrashCConfiguration *configuration)
{
    KSLOG_DEBUG("Installing crash reporter.");
    KSCrashInstallErrorCode earlier = earlierInstallResult();
    if (earlier != KSCrashInstallErrorNone) {
        return earlier;
    }
    KSCrashInstallFailure failure = { .code = KSCrashInstallErrorNone };
    KSCrashInstallErrorCode result = install(installPath, configuration, &failure);
    return finishInstall(result, failure);
}

KSCrashInstallErrorCode kscrash_installForCorpseReporting(const char *const installPath, KSCrashMonitorAPI *pluginAPIs,
                                                          int pluginCount)
{
    KSLOG_DEBUG("Installing crash reporter in extension (reporter-only) mode.");
    KSCrashInstallErrorCode earlier = earlierInstallResult();
    if (earlier != KSCrashInstallErrorNone) {
        return earlier;
    }
    KSCrashInstallFailure failure = { .code = KSCrashInstallErrorNone };
    KSCrashInstallErrorCode result = installForCorpseReporting(installPath, pluginAPIs, pluginCount, &failure);
    return finishInstall(result, failure);
}

bool kscrash_getInstallFailure(KSCrashInstallFailure *failure)
{
    int callCount = atomic_load(&g_installFailureCallCount);
    if (callCount == 0) {
        return false;
    }
    *failure = g_installFailure;
    failure->callCount = callCount;
    return true;
}

static KSCrashInstallErrorCode install(const char *const installPath, KSCrashCConfiguration *configuration,
                                       KSCrashInstallFailure *failure)
{
    if (installPath == NULL) {
        KSLOG_ERROR("Invalid parameters: installPath is NULL.");
        return failInstall(failure, KSCrashInstallErrorInvalidParameter, NULL, 0, NULL);
    }

    handleConfiguration(configuration);

    // Create Data directory early so run IDs are available
    // before report store initialization.
    char path[KSFU_MAX_PATH_LENGTH];
    if (snprintf(path, sizeof(path), "%s/" KSCRS_DEFAULT_DATA_FOLDER, installPath) >= (int)sizeof(path)) {
        KSLOG_ERROR("Data path is too long.");
        return failInstallWithLongPath(failure, installPath, KSCRS_DEFAULT_DATA_FOLDER);
    }
    if (ksfu_makePath(path) == false) {
        // errno is read before the log, which may change it.
        KSCrashInstallErrorCode code = failInstall(failure, KSCrashInstallErrorCouldNotCreatePath, path, errno, NULL);
        KSLOG_ERROR("Could not create path: %s", path);
        return code;
    }
    // Everything under the install path is read and written before the first unlock after a
    // reboot when the app launches in the background then, and a crash in that launch is one
    // this library exists to record, so all of it is class D (no protection). New files and
    // folders take their folder's class. What an earlier version created keeps its class, so
    // that is set here, once: the install folder is set last, so the next launch's check of it
    // alone says the rest is done. A pass that stops part way, by a crash or because a file
    // cannot be opened before the first unlock, leaves it unset and runs again.
    char lastRunIDPath[KSFU_MAX_PATH_LENGTH];
    if (snprintf(lastRunIDPath, sizeof(lastRunIDPath), "%s/last_run_id", path) >= (int)sizeof(lastRunIDPath)) {
        KSLOG_ERROR("last_run_id path is too long.");
        return failInstallWithLongPath(failure, path, "last_run_id");
    }
    bool isProtectionSet = readsBackDataProtectionNone(installPath);
    bool isProtectionComplete = true;
    if (!isProtectionSet) {
        // Data first: a fresh install creates last_run_id below, and it takes Data's class.
        isProtectionComplete = setDataProtectionNone(path);
        if (isProtectionComplete && !readsBackDataProtectionNone(path)) {
            // The class was accepted but not kept, so this file system keeps none and there is
            // nothing to set. The install folder never reads back as class D here either, so
            // without this every launch would repeat the whole pass.
            isProtectionSet = true;
        }
    }
    int lastRunIDFD = open(lastRunIDPath, O_RDWR | O_CREAT | O_CLOEXEC, KSC_RUN_ID_FILE_MODE);
    if (lastRunIDFD < 0) {
        KSLOG_ERROR("Could not open %s: %s", lastRunIDPath, strerror(errno));
    }
    rotateRunID(lastRunIDFD, lastRunIDPath);
    loadDeviceID(installPath);

    KSCrashInstallErrorCode pathResult = resolveStoreConfigDefaults(installPath, failure);
    if (pathResult != KSCrashInstallErrorNone) {
        return pathResult;
    }

    KSCrashInstallErrorCode storeInitResult = kscrs_initialize(&g_reportStoreConfig);
    if (storeInitResult != KSCrashInstallErrorNone) {
        // The one thing the store's setup can fail on is creating its reports folder.
        return failInstall(failure, storeInitResult, g_reportStoreConfig.reportsPath, errno, NULL);
    }
    if (!isProtectionSet && !setStoreDataProtectionNone()) {
        isProtectionComplete = false;
    }
    // Register the install's config as the source of paths for the no-config
    // readers (readReportAtPath, readReportByPathAndID, finalizeReport). Only
    // the install does this.
    kscrs_setStitchConfig(&g_reportStoreConfig);
    kscm_setReportSidecarFilePathProvider(getReportSidecarFilePathCallback);
    kscm_setReportSidecarPathProvider(getReportSidecarPathCallback);
    kscm_setRunSidecarPathProvider(getRunSidecarPathCallback);
    kscm_setRunSidecarPathForRunIDProvider(getRunSidecarPathForRunIDCallback);
    kscm_setSummarySidecarPathProvider(getSummarySidecarPathCallback);

    if (snprintf(g_consoleLogPath, sizeof(g_consoleLogPath), "%s/" KSCRS_DEFAULT_DATA_FOLDER "/ConsoleLog.txt",
                 installPath) >= (int)sizeof(g_consoleLogPath)) {
        KSLOG_ERROR("Console log path is too long.");
        return failInstallWithLongPath(failure, installPath, KSCRS_DEFAULT_DATA_FOLDER "/ConsoleLog.txt");
    }
    if (!isProtectionSet) {
        // Truncated and rewritten every launch rather than replaced, so a log an earlier version
        // created keeps its class unless it is changed here. last_run_id is rewritten in place
        // the same way. The install folder last: everything created from here on takes its class.
        if (isProtectionComplete && setDataProtectionNone(g_consoleLogPath) && setDataProtectionNone(lastRunIDPath)) {
            setDataProtectionNone(installPath);
        }
    }
    if (g_shouldPrintPreviousLog) {
        printPreviousLog(g_consoleLogPath);
    }
    kslog_setLogFilename(g_consoleLogPath, true);

    kstc_init(60);

    ksdl_init();

    kscm_setEventCallbackWithResult(onExceptionEvent);
    kscm_setFinalizeReportCallback(onFinalizeReport);

    setMonitors(configuration->monitors);
    if (!setPluginMonitors(configuration->plugins.apis, configuration->plugins.length, failure)) {
        return KSCrashInstallErrorCouldNotRegisterPlugin;
    }

    // Monitor startup is four steps, order matters:
    //  1. enableMonitors         — installs signal/mach handlers, creates sidecars for the current run.
    //  2. postMonitorsEnabled    — monitors populate current-run sidecar data that RunContext needs
    //                              (e.g. BootTime writes kern.boottime so reboot detection works).
    //  3. RunContext init        — reads *previous* run's sidecars, compares against current, determines
    //                              the termination reason.
    //  4. postSystemEnable       — tells monitors RunContext is ready so they can act on previous-run data
    //                              (e.g. Termination injects a report, Memory checks for OOM).
    // The required monitors are always in the set, so a false here is a
    // registry failure, never an empty selection.
    atomic_store(&g_acceptsReports, true);
    if (kscm_enableMonitors() == false) {
        atomic_store(&g_acceptsReports, false);
        KSLOG_ERROR("The crash monitors could not be enabled");
        return failInstall(failure, KSCrashInstallErrorCouldNotInitializeCrashState, NULL, 0, NULL);
    }
    kscm_notifyPostMonitorsEnabled();
    ksruncontext_init(getRunSidecarPathForRunIDCallback);
    // g_reportStoreConfig has the resolved default path, whereas `configuration`
    // still holds whatever the caller passed in (NULL is valid there). Skip
    // when the caller disabled the feature via maxRunSummaryCount <= 0.
    //
    // Install only appends — the retention cap is enforced on the send path,
    // which prunes when it snapshots the runs directory. Intentionally not
    // pruning here so retention policy stays a send-time concern rather than
    // being coupled to launch timing.
    if (g_reportStoreConfig.maxRunSummaryCount > 0) {
        ksruncontext_persistPreviousRunSummary(g_reportStoreConfig.runSummariesPath);
    }
    kscm_notifyPostSystemEnable();

    g_installed = true;
    KSLOG_DEBUG("Installation complete.");

    return KSCrashInstallErrorNone;
}

void kscrash_thwartTailCallOptimisation(void) { KS_THWART_TAIL_CALL_OPTIMISATION }

static KSCrashInstallErrorCode installForCorpseReporting(const char *const installPath, KSCrashMonitorAPI *pluginAPIs,
                                                         int pluginCount, KSCrashInstallFailure *failure)
{
    if (installPath == NULL) {
        KSLOG_ERROR("Invalid parameters: installPath is NULL.");
        return failInstall(failure, KSCrashInstallErrorInvalidParameter, NULL, 0, NULL);
    }

    // A reporter-only process: it writes reports about other processes into its own report
    // area (typically in an App Group container the app reads later) and runs none of the
    // app-lifecycle machinery. No run id (a capture loads the crashed run's), no last_run_id
    // chain, no RunContext or run summaries (previous-run analysis and session counting are
    // the app's job), no console log, no crash-detection monitors, no report pruning, no
    // sidecar or stitch wiring (a corpse report carries its data directly and is stitched by
    // the app at read time), no thread cache (it only knows this process's threads; remote
    // threads are named straight from the kernel), and no dynamic-linker symbol cache
    // (a subject's frames must resolve against its provided images, never this process's).
    g_reportStoreConfig = KSCrashReportStoreCConfiguration_Default();
    g_reportStoreConfig.maxReportCount = 0;  // Never prune from here.
    // The crashed app may have been launched before the first unlock after a reboot; its report
    // is written then too. Folders created below take the base folder's class.
    ksfu_makePath(installPath);
    setDataProtectionNone(installPath);
    KSCrashInstallErrorCode pathResult = resolveStoreConfigDefaults(installPath, failure);
    if (pathResult != KSCrashInstallErrorNone) {
        return pathResult;
    }
    // The app ingests whatever Reports holds by renaming it, and there is no lock between
    // the two processes, so the store writes below Reports in a dot directory the ingest's
    // filename grammar skips, and a finished report is renamed up into Reports (see
    // onExceptionEvent).
    {
        char stagingPath[KSFU_MAX_PATH_LENGTH];
        if (snprintf(stagingPath, sizeof(stagingPath), "%s/" KSCRS_EXTENSION_STAGING_FOLDER,
                     g_reportStoreConfig.reportsPath) >= (int)sizeof(stagingPath)) {
            KSLOG_ERROR("Staging path is too long.");
            return failInstallWithLongPath(failure, g_reportStoreConfig.reportsPath, KSCRS_EXTENSION_STAGING_FOLDER);
        }
        g_publishedReportsPath = g_reportStoreConfig.reportsPath;
        g_reportStoreConfig.reportsPath = strdup(stagingPath);
        if (g_reportStoreConfig.reportsPath == NULL) {
            return failInstall(failure, KSCrashInstallErrorCouldNotInitializeStore, NULL, ENOMEM, NULL);
        }
    }
    KSCrashInstallErrorCode storeInitResult = kscrs_initialize(&g_reportStoreConfig);
    if (storeInitResult != KSCrashInstallErrorNone) {
        // The one thing the store's setup can fail on is creating its reports folder.
        return failInstall(failure, storeInitResult, g_reportStoreConfig.reportsPath, errno, NULL);
    }
    setStoreDataProtectionNone();
    // Whatever a previous extension process left in staging is a report it never finished
    // (killed at its budget) or never published; nothing else ever looks in here.
    ksfu_deleteContentsOfPath(g_reportStoreConfig.reportsPath);

    kscm_setEventCallbackWithResult(onExceptionEvent);

    if (!setPluginMonitors(pluginAPIs, pluginCount, failure)) {
        return KSCrashInstallErrorCouldNotRegisterPlugin;
    }
    // Plugins are excluded from the "any crash monitor active" verdict by design, and a
    // reporter-only process has no crash monitors, so the verdict is meaningless here.
    (void)kscm_enableMonitors();
    // Same post-enable step as kscrash_install. kscm_notifyPostSystemEnable is deliberately
    // NOT fired: its contract is "RunContext is ready", and RunContext never initializes in
    // extension mode.
    kscm_notifyPostMonitorsEnabled();

    g_installed = true;
    KSLOG_DEBUG("Extension installation complete.");

    return KSCrashInstallErrorNone;
}

void kscrash_reportUserException(const char *name, const char *reason, const char *language, const char *lineOfCode,
                                 const char *stackTrace, bool logAllThreads,
                                 bool terminateProgram) KS_KEEP_FUNCTION_IN_STACKTRACE
{
    kscm_reportUserException(name, reason, language, lineOfCode, stackTrace, logAllThreads, terminateProgram);
    if (g_shouldAddConsoleLogToReport) {
        kslog_clearLogFile();
    }
    KS_THWART_TAIL_CALL_OPTIMISATION
}

/** Whether a report its caller completes can be written for these arguments.
 *
 * @param writerID Who is writing the report.
 *
 * @param errorType The report's error type.
 *
 * @param complete The caller's completion.
 *
 * @return false when the id or the type is empty, the id is a built-in monitor's, or there is
 *         no completion.
 */
static bool isCompletedReportValid(const char *writerID, const char *errorType, KSCrashReportCompletion complete)
{
    // A built-in monitor's id says that monitor detected the event, so no writer may carry one.
    return writerID != NULL && writerID[0] != '\0' && errorType != NULL && errorType[0] != '\0' && complete != NULL &&
           !isBuiltInMonitorTableID(writerID);
}

KSCrashReportOutcome kscrash_reportSnapshot(const char *writerID, const char *errorType, KSCrashReportOmission omitting,
                                            KSCrashReportCompletion complete, void *context)
{
    if (!atomic_load(&g_acceptsReports)) {
        return KSCrashReportOutcomeNotInstalled;
    }
    if (!isCompletedReportValid(writerID, errorType, complete)) {
        return KSCrashReportOutcomeInvalidArgument;
    }
    return kscm_user_reportSnapshot(writerID, errorType, omitting, complete, context);
}

KSCrashReportOutcome kscrash_reportIdentity(const char *writerID, const char *errorType,
                                            KSCrashReportCompletion complete, void *context)
{
    // A reporter-only install never takes one: its store writes into a staging folder that only
    // a corpse capture is published out of, so the report would be swept, unseen.
    if (!atomic_load(&g_acceptsReports)) {
        return KSCrashReportOutcomeNotInstalled;
    }
    if (!isCompletedReportValid(writerID, errorType, complete)) {
        return KSCrashReportOutcomeInvalidArgument;
    }

    // Nothing of this process is captured, so no event is raised: the report is built,
    // completed, and added to the store.
    char reportID[KSID_SIZE];
    ksid_generate(reportID);
    KSCrashReportMemory built = { 0 };
    KSCrashReportDestination builtDestination = kscrd_memoryDestination(&built);
    const bool isBuilt = kscrashreport_writeIdentityReportTo(reportID, writerID, errorType, &builtDestination) ==
                             KSCrashReportWriteStatusOK &&
                         !built.failed && built.length > 0;

    KSCrashReportMemory completed = { 0 };
    CappedDestination capped;
    KSCrashReportDestination completedDestination = cappedDestination(&capped, kscrd_memoryDestination(&completed));
    char storedID[KSID_SIZE];
    const bool stored = isBuilt && complete(built.bytes, built.length, &completedDestination, context) &&
                        !completed.failed && completed.length > 0 && completed.length <= INT_MAX &&
                        kscrs_addUserReport(completed.bytes, (int)completed.length, &g_reportStoreConfig, storedID);
    free(built.bytes);
    free(completed.bytes);
    return stored ? KSCrashReportOutcomeStored : KSCrashReportOutcomeNotStored;
}

bool kscrash_addUserReport(const char *report, int reportLength, char *reportIDOut)
{
    return kscrs_addUserReport(report, reportLength, &g_reportStoreConfig, reportIDOut);
}

const KSCrashReportStoreCConfiguration *kscrash_getReportStoreConfiguration(void) { return &g_reportStoreConfig; }

bool kscrash_isInstalled(void) { return g_installed; }

KSTerminationReason kscrash_getPreviousTerminationReason(void)
{
    return ksruncontext_previousRunContext()->terminationReason;
}

const char *kscrash_getRunID(void) { return g_runIDSection.runID; }

void kscrash_clearRunID(void)
{
    // Extension use only: the run id is per-corpse state there, so each capture clears it
    // before loading the next corpse's. Never called in a normal install, where the id is
    // generated once and stays read-only for signal safety.
    memset(g_runIDSection.runID, 0, sizeof(g_runIDSection.runID));
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscrash_testcode_setRunID(const char *runID)
{
    // Tests only. Install generates the run id once per process and clearing it is otherwise
    // irreversible, so a test that exercises clear-then-failed-load would strand every later
    // test in the process with an empty id. This lets such a test put back what it took.
    if (runID == NULL) {
        memset(g_runIDSection.runID, 0, sizeof(g_runIDSection.runID));
        return;
    }
    strlcpy(g_runIDSection.runID, runID, sizeof(g_runIDSection.runID));
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
bool kscrash_testcode_readOrCreateDeviceID(const char *path, char outDeviceID[KSID_SIZE])
{
    return readOrCreateDeviceID(path, outDeviceID);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
bool kscrash_testcode_readOrCreateDeviceIDInFile(int fd, const char *path, char outDeviceID[KSID_SIZE])
{
    return readOrCreateDeviceIDInFile(fd, path, outDeviceID);
}

/** Replaces the published device ID and returns the one it replaces, so a test can restore it. */
__attribute__((unused)) const char *kscrash_testcode_exchangeDeviceID(const char *deviceID)
{
    return atomic_exchange_explicit(&g_deviceID, deviceID, memory_order_acq_rel);
}

/** Replaces whether the process counts as installed and why an earlier install failed, and
 *  returns what they were, so a test can stand in a process whose install failed and restore it.
 */
__attribute__((unused))  // For tests. Declared as extern in TestCase
KSCrashInstallErrorCode
kscrash_testcode_exchangeInstallState(bool installed, KSCrashInstallErrorCode failure, bool *wasInstalled)
{
    *wasInstalled = atomic_exchange(&g_installed, installed);
    atomic_store(&g_acceptsReports, installed);
    KSCrashInstallErrorCode previous = g_installFailure.code;
    g_installFailure = (KSCrashInstallFailure) { .code = failure };
    // As if the call that failed has just returned.
    atomic_store(&g_installFailureCallCount, failure != KSCrashInstallErrorNone ? 1 : 0);
    return previous;
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscrash_testcode_setLastRunID(const char *runID)
{
    if (runID != NULL) {
        strlcpy(g_lastRunID, runID, sizeof(g_lastRunID));
    } else {
        g_lastRunID[0] = '\0';
    }
}

bool kscrash_loadRunIDFromCorpse(task_t corpse, const uint64_t *imageLoadAddresses, uint32_t imageCount)
{
    // Runs in a crash extension: scan the corpse's images for the __ks_runid section and
    // load the crashed run's id into g_runIDSection.runID, so a report this process writes for the corpse carries
    // the app's run id rather than this process's own. Caller passes the corpse's image load
    // addresses (it already has them from the crash extension's binary image list).
    // Writes only on success; a capture clears first (kscrash_clearRunID) so a corpse whose
    // id cannot be read is reported with no run id, never a previous corpse's.
    if (corpse == MACH_PORT_NULL || imageLoadAddresses == NULL || imageCount == 0) {
        return false;
    }

    for (uint32_t i = 0; i < imageCount; i++) {
        uintptr_t sectionAddr = 0;
        uintptr_t sectionSize = 0;
        if (!ksbic_findSectionInTaskImage(corpse, (uintptr_t)imageLoadAddresses[i], "__DATA", "__ks_runid",
                                          &sectionAddr, &sectionSize)) {
            continue;
        }

        // Two namespaced copies of KSCrash linked into one image each contribute a payload,
        // and the linker lays same-named sections out back to back (the payload is a char
        // struct, so with no padding). Walk every payload the section holds, since the copy
        // in this namespace can be any of them.
        for (uintptr_t offset = 0; offset + sizeof(KSRunIDSectionPayload) <= sectionSize;
             offset += sizeof(KSRunIDSectionPayload)) {
            KSRunIDSectionPayload payload;
            if (!ksmem_copySafelyFromTask(corpse, (const void *)(sectionAddr + offset), &payload, sizeof(payload))) {
                break;
            }
            payload.namespaceID[sizeof(payload.namespaceID) - 1] = '\0';
            payload.runID[KSC_UUID_STRING_LENGTH] = '\0';

            // Only accept the KSCrash copy in the same namespace as this one; with multiple
            // namespaced copies in one app each carries its own __ks_runid section.
            if (strncmp(payload.namespaceID, g_runIDSection.namespaceID, sizeof(payload.namespaceID)) != 0) {
                continue;
            }

            // Only accept a well-formed UUID; an uninitialized section reads as zeros and is skipped.
            uuid_t parsed;
            if (uuid_parse(payload.runID, parsed) != 0) {
                continue;
            }

            memcpy(g_runIDSection.runID, payload.runID, KSC_UUID_STRING_LENGTH);
            g_runIDSection.runID[KSC_UUID_STRING_LENGTH] = '\0';
            return true;
        }
    }
    return false;
}

const char *kscrash_getRunSummariesPath(void) { return g_reportStoreConfig.runSummariesPath; }

const char *kscrash_getRunSidecarsPath(void) { return g_reportStoreConfig.runSidecarsPath; }

int kscrash_getMaxRunSummaryCount(void) { return g_reportStoreConfig.maxRunSummaryCount; }

const char *kscrash_getLastRunID(void) { return g_lastRunID; }

const char *kscrash_namespaceIdentifier(void) { return KSCRASH_NS_STRING("KSCrash"); }

__attribute__((unused))  // For tests. Declared as extern in TestCase
// ============================================================================
#pragma mark - Testing API -
// ============================================================================

void kscrash_testcode_setMonitors(KSCrashMonitorType monitorTypes)
{
    setMonitors(monitorTypes);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
bool kscrash_testcode_setPluginMonitors(KSCrashMonitorAPI *apis, int count)
{
    return setPluginMonitors(apis, count, NULL);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscrash_testcode_uninstallPluginMonitors(void)
{
    uninstallPluginMonitors();
}

// g_plugins records which tables this install registered, so a failed install
// knows what to take back out. A test that registers its own plugins overwrites
// that record; saving and restoring it keeps the record matching the live
// install's entries.
__attribute__((unused))  // For tests. Declared as extern in TestCase
void *
kscrash_testcode_savePluginMonitors(void)
{
    size_t size = sizeof(g_plugins) + sizeof(g_pluginCount);
    char *saved = malloc(size);
    if (saved != NULL) {
        memcpy(saved, g_plugins, sizeof(g_plugins));
        memcpy(saved + sizeof(g_plugins), &g_pluginCount, sizeof(g_pluginCount));
    }
    return saved;
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscrash_testcode_restorePluginMonitors(void *saved)
{
    if (saved == NULL) {
        return;
    }
    memcpy(g_plugins, saved, sizeof(g_plugins));
    memcpy(&g_pluginCount, (char *)saved + sizeof(g_plugins), sizeof(g_pluginCount));
    free(saved);
}

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscrash_testcode_onExceptionEvent(struct KSCrash_MonitorContext *monitorContext, KSCrash_ReportResult *result)
{
    onExceptionEvent(monitorContext, result);
}
