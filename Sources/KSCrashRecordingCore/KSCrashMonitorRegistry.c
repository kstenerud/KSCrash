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
 *  and then enables them, once, so real code never gets here: it is a caller's mistake.
 */
static void refuseFixed(const char *change)
{
    KSLOG_ERROR("The monitors are fixed for the run once they are enabled. Skipping %s.", change);
    assert(!g_misuseAsserts);
}

/** Whether the monitor is enabled. The system holds a plugin's state, so a plugin is never asked;
 *  a built-in is, because it reports a handler that failed to install.
 */
static bool isEnabled(KSCrashMonitorEntry *entry)
{
    return entry->kind == KSCrashMonitorKindBuiltIn ? entry->api.isEnabled(entry->api.context)
                                                    : atomic_load(&entry->isEnabled);
}

/** Sets the monitor's enabled state. A plugin's state is the system's, and the plugin hears about
 *  it only when it changes. A built-in is always told, and keeps its own state.
 *
 *  A plugin is enabled only once it has finished starting, and stops being enabled before it
 *  starts stopping, so a crash handler never runs its hook against a half-started or half-stopped
 *  plugin. Enabling happens once, from one thread, so the check and the change need not be one
 *  atomic step.
 */
static void setEnabled(KSCrashMonitorEntry *entry, bool enabled)
{
    if (entry->kind == KSCrashMonitorKindBuiltIn) {
        entry->api.setEnabled(enabled, entry->api.context);
        return;
    }
    if (atomic_load(&entry->isEnabled) == enabled) {
        return;
    }
    if (enabled) {
        entry->api.setEnabled(true, entry->api.context);
        atomic_store(&entry->isEnabled, true);
    } else {
        atomic_store(&entry->isEnabled, false);
        entry->api.setEnabled(false, entry->api.context);
    }
}

#pragma mark - Registration

static bool addMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api, KSCrashMonitorKind kind)
{
    if (api == NULL) {
        return false;
    }

    // The registry calls these unconditionally, and kscma_initAPI fills them
    // with no-ops, so a NULL is a table that skipped it. The list lives in
    // KSCRASH_MONITOR_REQUIRED_CALLBACKS, shared with the Swift install's
    // validation, which is what enforces it in release.
    assert(kscma_hasRequiredCallbacks(api));

    // Asked once, here, and never again: what the system knows about a monitor is fixed when it
    // is added. The id is the monitor's identity: it routes report sections, sidecar directories
    // and stitch callbacks, and every call after this one names the monitor by it. So a monitor
    // without a real id cannot be added, and neither can one whose id another monitor holds.
    const char *reportedId = api->monitorId(api->context);
    if (reportedId == NULL || reportedId[0] == '\0' ||
        strncmp(reportedId, KSCRASH_MONITOR_ID_UNSET, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
        KSLOG_ERROR("A monitor without an id cannot be added.");
        return false;
    }
    if (strnlen(reportedId, KSCRASH_MONITOR_ID_MAX_LENGTH) >= KSCRASH_MONITOR_ID_MAX_LENGTH) {
        // Lookups compare whole ids, so an id the entry cannot hold whole would never be found.
        KSLOG_ERROR("Monitor id \"%s\" is %d bytes or longer. Skipping addition.", reportedId,
                    KSCRASH_MONITOR_ID_MAX_LENGTH);
        return false;
    }
    const KSCrashMonitorFlag flags = api->monitorFlags(api->context);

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
    entry->flags = flags;
    entry->kind = kind;
    atomic_store(&entry->isEnabled, false);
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
        setEnabled(entry, false);
        atomic_store(&entry->state, KSCrashMonitorEntryFree);
    }
    endChange(monitorList);
}

void kscmr_removeAllMonitors(KSCrashMonitorAPIList *monitorList)
{
    // This is how an install that failed takes back what it registered, and such an install
    // has nothing running: it failed before enabling, or its enable pass left nothing on.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && isEnabled(entry)) {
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
            setEnabled(entry, false);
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

bool kscmr_isMonitorEnabled(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    return entry != NULL && isEnabled(entry);
}

size_t kscmr_copyStitchableMonitors(KSCrashMonitorAPIList *monitorList, KSCrashStitchableMonitor *buffer,
                                    size_t capacity)
{
    size_t count = 0;
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT && count < capacity; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.createStitchedReport != NULL) {
            buffer[count].api = entry->api;
            memcpy(buffer[count].monitorId, entry->monitorId, sizeof(buffer[count].monitorId));
            count++;
        }
    }
    return count;
}

#pragma mark - Enabling

bool kscmr_enableMonitors(KSCrashMonitorAPIList *monitorList)
{
    // Fixed before the first monitor is told, so an add made from a monitor's own enable
    // callback cannot land in an entry this pass has already gone by, where nothing would
    // ever enable it.
    if (atomic_exchange(&monitorList->isFixed, true)) {
        refuseFixed("a second enable pass");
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
        setEnabled(entry, !(isDebuggerUnsafe && (entry->flags & KSCrashMonitorFlagDebuggerUnsafe)));
        const bool enabled = isEnabled(entry);
        if (!(entry->flags & KSCrashMonitorFlagPlugin)) {
            hasCountedMonitor = true;
            anyMonitorActive |= enabled;
        }
        KSLOG_DEBUG("Monitor %s is now %sabled.", entry->monitorId, enabled ? "en" : "dis");
    }

    if (hasCountedMonitor && !anyMonitorActive) {
        // None of the monitors that count could start, which fails the caller's install. What
        // did start (the plugins) is stopped again, so the pass leaves nothing running and the
        // install can take the monitors back out.
        kscmr_disableAllMonitors(monitorList);
    }

    return anyMonitorActive;
}

void kscmr_setMonitorEnabled(KSCrashMonitorAPIList *monitorList, const char *monitorId, bool enabled)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    if (entry == NULL) {
        return;
    }
    if (enabled && (entry->flags & KSCrashMonitorFlagDebuggerUnsafe) && ksdebug_isBeingTraced()) {
        enabled = false;
    }
    setEnabled(entry, enabled);
}

void kscmr_notifyPostMonitorsEnabled(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.notifyPostMonitorsEnabled != NULL && isEnabled(entry)) {
            entry->api.notifyPostMonitorsEnabled(entry->api.context);
        }
    }
}

void kscmr_notifyPostSystemEnable(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && isEnabled(entry)) {
            entry->api.notifyPostSystemEnable(entry->api.context);
        }
    }
}

void kscmr_disableAllMonitors(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL) {
            setEnabled(entry, false);
        }
    }
    KSLOG_DEBUG("All monitors have been disabled.");
}

#pragma mark - Inside a Crash Handler

void kscmr_disableAsyncSafeMonitors(KSCrashMonitorAPIList *monitorList)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        // Plugins are never called from inside a crash handler.
        if (entry != NULL && entry->kind == KSCrashMonitorKindBuiltIn && (entry->flags & KSCrashMonitorFlagAsyncSafe)) {
            entry->api.setEnabled(false, entry->api.context);
        }
    }
    KSLOG_DEBUG("Async-safe monitors have been disabled.");
}

void kscmr_addContextualInfoToEvent(KSCrashMonitorAPIList *monitorList, struct KSCrash_MonitorContext *ctx)
{
    // Inside a crash handler only code written for it may run. Built-ins qualify. A plugin is
    // never asked anything there; it takes part only through its event hook, which a plugin
    // promises is safe there.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && entry->api.addContextualInfoToEvent != NULL && isEnabled(entry)) {
            entry->api.addContextualInfoToEvent(ctx, entry->api.context);
        }
    }
}
