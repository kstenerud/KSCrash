//
//  KSCrashMonitorRegistry.c
//
//  Created by Karl Stenerud on 2025-08-09.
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

#include "KSCrashMonitorRegistry.h"

#include <assert.h>
#include <stdatomic.h>
#include <string.h>

#include "KSDebug.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

// Tests only: lets a test drive the refusals that assert in debug builds and would otherwise
// abort the test process. Never touched outside a test.
static bool g_misuseAsserts = true;

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscmr_testcode_setMisuseAsserts(bool asserts)
{
    g_misuseAsserts = asserts;
}

#pragma mark - Entries

/** The entry when it is live, NULL otherwise. Safe inside a crash handler. */
static KSCrashMonitorEntry *liveEntry(KSCrashMonitorAPIList *monitorList, size_t i)
{
    KSCrashMonitorEntry *entry = &monitorList->entries[i];
    return atomic_load_explicit(&entry->state, memory_order_acquire) == KSCrashMonitorEntryLive ? entry : NULL;
}

static KSCrashMonitorEntry *entryForId(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    if (monitorId == NULL) {
        return NULL;
    }
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->monitorId[0] != '\0' &&
            strncmp(entry->monitorId, monitorId, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
            return entry;
        }
    }
    return NULL;
}

static void refuseDuplicate(const char *monitorId)
{
    KSLOG_ERROR("A monitor with id \"%s\" is already registered. Skipping addition.", monitorId);
    // Loud in debug, where the mistake is introduced. In release the monitor is simply not
    // added, which beats misrouting one monitor's sections to another.
    assert(!g_misuseAsserts);
}

/** Starts an add or a removal, or refuses it when another one is under way.
 *
 *  The monitors are changed from one thread, one change at a time (the install fixes them for
 *  the run), and that is what lets an add check for its id and then claim an entry as two steps.
 *  A change that overlaps another, from a second thread or from a monitor's own callback during
 *  a removal, is a caller's mistake: it is refused rather than waited for, so nothing here ever
 *  waits on another thread, and the crash path, which only reads, never sees the flag.
 */
static bool beginChange(KSCrashMonitorAPIList *monitorList)
{
    if (atomic_exchange(&monitorList->isChanging, true)) {
        KSLOG_ERROR("The monitors are already being changed. Skipping this change.");
        assert(!g_misuseAsserts);
        return false;
    }
    return true;
}

static void endChange(KSCrashMonitorAPIList *monitorList) { atomic_store(&monitorList->isChanging, false); }

/** Refuses a change to monitors that are fixed for the run. An app's install adds its monitors
 *  and then installs them, once, so real code never gets here: it is a caller's mistake.
 */
static void refuseFixed(const char *change)
{
    KSLOG_ERROR("The monitors are fixed for the run once they are installed. Skipping %s.", change);
    assert(!g_misuseAsserts);
}

/** Whether the monitor is running. The system holds this for every monitor, so no monitor
 *  is asked.
 */
static bool isRunning(KSCrashMonitorEntry *entry) { return atomic_load(&entry->isRunning); }

/** Installs the monitor, unless it is already running.
 *
 *  A monitor counts as running only once its onInstall has returned true, so a crash handler
 *  never runs the hook of a monitor that is part way through starting, or of one that could
 *  not start. Installing happens once, from one thread, so the check and the change need not
 *  be one atomic step.
 */
static void install(KSCrashMonitorEntry *entry)
{
    if (atomic_load(&entry->isRunning)) {
        return;
    }
    if (entry->api.onInstall == NULL || entry->api.onInstall(entry->api.context)) {
        atomic_store(&entry->isRunning, true);
    }
}

/** Uninstalls the monitor, if it is running.
 *
 *  It stops counting as running before its onUninstall is called, so a crash handler never
 *  runs the hook of a monitor that is part way through stopping. The exchange is what makes
 *  this safe to reach twice, and from inside a crash handler.
 */
static void uninstall(KSCrashMonitorEntry *entry)
{
    if (!atomic_exchange(&entry->isRunning, false)) {
        return;
    }
    if (entry->api.onUninstall != NULL) {
        entry->api.onUninstall(entry->api.context);
    }
}

#pragma mark - Registration

static bool addMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api, KSCrashMonitorKind kind)
{
    if (api == NULL) {
        return false;
    }

    // Read once, here, and never again: what the system knows about a monitor is fixed when it
    // is added. The id is the monitor's identity: it routes report sections, sidecar directories
    // and stitch callbacks, and every call after this one names the monitor by it. So a monitor
    // without an id cannot be added, and neither can one whose id another monitor holds.
    const char *reportedId = api->monitorId;
    if (reportedId == NULL || reportedId[0] == '\0') {
        KSLOG_ERROR("A monitor without an id cannot be added.");
        return false;
    }
    if (!kscma_hasUsableId(api)) {
        // Lookups compare whole ids, so an id the entry cannot hold whole would never be found.
        KSLOG_ERROR("Monitor id \"%s\" is %d bytes or longer. Skipping addition.", reportedId,
                    KSCRASH_MONITOR_ID_MAX_LENGTH);
        return false;
    }

    if (atomic_load(&monitorList->isFixed)) {
        refuseFixed("the addition of a monitor");
        return false;
    }
    if (!beginChange(monitorList)) {
        return false;
    }
    if (entryForId(monitorList, reportedId) != NULL) {
        refuseDuplicate(reportedId);
        endChange(monitorList);
        return false;
    }

    KSCrashMonitorEntry *entry = NULL;
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT && entry == NULL; i++) {
        uint8_t expected = KSCrashMonitorEntryFree;
        if (atomic_compare_exchange_strong(&monitorList->entries[i].state, &expected, KSCrashMonitorEntryClaimed)) {
            entry = &monitorList->entries[i];
        }
    }
    if (entry == NULL) {
        // This should never happen, but never say never!
        KSLOG_ERROR("Failed to add monitor API \"%s\"", reportedId);
        endChange(monitorList);
        return false;
    }

    entry->api = *api;
    memset(entry->monitorId, 0, sizeof(entry->monitorId));
    strlcpy(entry->monitorId, reportedId, sizeof(entry->monitorId));
    // The copy names itself by the entry's own storage, so nothing in the entry points into the
    // monitor's memory except its context.
    entry->api.monitorId = entry->monitorId;
    entry->kind = kind;
    atomic_store(&entry->isRunning, false);
    atomic_store_explicit(&entry->state, KSCrashMonitorEntryLive, memory_order_release);
    endChange(monitorList);

    KSLOG_DEBUG("Monitor %s injected.", entry->monitorId);
    return true;
}

bool kscmr_addPluginMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api)
{
    return addMonitor(monitorList, api, KSCrashMonitorKindPlugin);
}

bool kscmr_addBuiltInMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api)
{
    return addMonitor(monitorList, api, KSCrashMonitorKindBuiltIn);
}

void kscmr_removeMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    if (!beginChange(monitorList)) {
        return;
    }
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    if (entry != NULL) {
        // Out of readers' sight before it stops, so the crash path never runs a stopping monitor.
        atomic_store(&entry->state, KSCrashMonitorEntryClaimed);
        uninstall(entry);
        atomic_store(&entry->state, KSCrashMonitorEntryFree);
    }
    endChange(monitorList);
}

void kscmr_removeAllMonitors(KSCrashMonitorAPIList *monitorList)
{
    // This is how an install that failed takes back what it registered, and such an install
    // has nothing running: it failed before installing its monitors, or that pass left none
    // running.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && isRunning(entry)) {
            refuseFixed("the removal of every monitor");
            return;
        }
    }
    if (!beginChange(monitorList)) {
        return;
    }
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL) {
            atomic_store(&entry->state, KSCrashMonitorEntryClaimed);
            uninstall(entry);
            atomic_store(&entry->state, KSCrashMonitorEntryFree);
        }
    }
    endChange(monitorList);
}

#pragma mark - Queries

const KSCrashMonitorAPI *kscmr_getMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    return entry != NULL ? &entry->api : NULL;
}

bool kscmr_isMonitorRunning(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    return entry != NULL && isRunning(entry);
}

static bool copyStitchable(const KSCrashMonitorEntry *entry, KSCrashStitchableMonitor *out)
{
    if (entry == NULL || (entry->api.stitchData == NULL && entry->api.createEditedReport == NULL)) {
        return false;
    }
    out->api = entry->api;
    memcpy(out->monitorId, entry->monitorId, sizeof(out->monitorId));
    // The id is the array just copied. The table's pointer would be into the registry, and the
    // caller sorts and copies these, so a pointer to the array could not follow.
    out->api.monitorId = NULL;
    out->isBuiltIn = entry->kind == KSCrashMonitorKindBuiltIn;
    return true;
}

size_t kscmr_copyStitchableMonitors(KSCrashMonitorAPIList *monitorList, KSCrashStitchableMonitor *buffer,
                                    size_t capacity)
{
    size_t count = 0;
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT && count < capacity; i++) {
        if (copyStitchable(liveEntry(monitorList, i), &buffer[count])) {
            count++;
        }
    }
    return count;
}

bool kscmr_copyStitchableMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId,
                                 KSCrashStitchableMonitor *out)
{
    return out != NULL && copyStitchable(entryForId(monitorList, monitorId), out);
}

#pragma mark - Installing

bool kscmr_installMonitors(KSCrashMonitorAPIList *monitorList)
{
    // Fixed before the first monitor is told, so an add made from a monitor's own onInstall
    // cannot land in an entry this pass has already gone by, where nothing would ever
    // install it.
    if (atomic_exchange(&monitorList->isFixed, true)) {
        refuseFixed("a second install of the monitors");
        return false;
    }

    bool isDebuggerUnsafe = ksdebug_isBeingTraced();

    if (isDebuggerUnsafe) {
        static bool hasWarned = false;
        if (!hasWarned) {
            hasWarned = true;
            KSLOGBASIC_WARN("    ************************ Crash Handler Notice ************************");
            KSLOGBASIC_WARN("    *     App is running in a debugger. Masking out unsafe monitors.     *");
            KSLOGBASIC_WARN("    * This means that most crashes WILL NOT BE RECORDED while debugging! *");
            KSLOGBASIC_WARN("    **********************************************************************");
        }
    }

    bool anyMonitorActive = false;
    bool hasCountedMonitor = false;
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry == NULL) {
            continue;
        }
        if (!(isDebuggerUnsafe && (entry->api.flags & KSCrashMonitorFlagDebuggerUnsafe))) {
            install(entry);
        }
        const bool running = isRunning(entry);
        if (!(entry->api.flags & KSCrashMonitorFlagPlugin)) {
            hasCountedMonitor = true;
            anyMonitorActive |= running;
        }
        KSLOG_DEBUG("Monitor %s is %srunning.", entry->monitorId, running ? "" : "not ");
    }

    if (hasCountedMonitor && !anyMonitorActive) {
        // None of the monitors that count could start, which fails the caller's install. What
        // did start (the plugins) is stopped again, so the pass leaves nothing running and the
        // install can take the monitors back out.
        kscmr_uninstallAllMonitors(monitorList);
    }

    return anyMonitorActive;
}

void kscmr_installMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    if (entry == NULL) {
        return;
    }
    if ((entry->api.flags & KSCrashMonitorFlagDebuggerUnsafe) && ksdebug_isBeingTraced()) {
        return;
    }
    install(entry);
}

void kscmr_uninstallMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    if (entry != NULL) {
        uninstall(entry);
    }
}

void kscmr_notifyAllMonitorsInstalled(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.notifyAllMonitorsInstalled != NULL && isRunning(entry)) {
            entry->api.notifyAllMonitorsInstalled(entry->api.context);
        }
    }
}

void kscmr_notifyRunContextReady(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.notifyRunContextReady != NULL && isRunning(entry)) {
            entry->api.notifyRunContextReady(entry->api.context);
        }
    }
}

void kscmr_uninstallAllMonitors(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL) {
            uninstall(entry);
        }
    }
    KSLOG_DEBUG("All monitors have been uninstalled.");
}

#pragma mark - Inside a Crash Handler

void kscmr_uninstallAsyncSafeMonitors(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        // Plugins are never called from inside a crash handler.
        if (entry != NULL && entry->kind == KSCrashMonitorKindBuiltIn &&
            (entry->api.flags & KSCrashMonitorFlagAsyncSafe)) {
            // Told whether or not it counts as running. A crash on another thread can land
            // while one of these is part way through its onInstall, with its handler already
            // in place and the system not yet counting it; that handler has to stand down too.
            atomic_store(&entry->isRunning, false);
            if (entry->api.onUninstall != NULL) {
                entry->api.onUninstall(entry->api.context);
            }
        }
    }
    KSLOG_DEBUG("Async-safe monitors have been uninstalled.");
}

void kscmr_willHandleEvent(KSCrashMonitorAPIList *monitorList, struct KSCrash_MonitorContext *ctx)
{
    // Inside a crash handler only code written for it may run. Built-ins qualify. A plugin is
    // never asked anything there; it takes part only through its event hook, which a plugin
    // promises is safe there.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.willHandleEvent != NULL && isRunning(entry)) {
            entry->api.willHandleEvent(ctx, entry->api.context);
        }
    }
}
