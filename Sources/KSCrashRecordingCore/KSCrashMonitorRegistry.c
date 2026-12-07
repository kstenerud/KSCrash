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
#include <sched.h>
#include <stdatomic.h>
#include <string.h>

#include "KSDebug.h"

// #define KSLogger_LocalLevel TRACE
#include "KSLogger.h"

// Tests only: lets a test drive the duplicate-id refusal, which asserts in debug builds and
// would otherwise abort the test process. Never touched outside a test.
static bool g_duplicateIdAsserts = true;

__attribute__((unused))  // For tests. Declared as extern in TestCase
void kscmr_testcode_setDuplicateIdAsserts(bool asserts)
{
    g_duplicateIdAsserts = asserts;
}

#pragma mark - Entries

/** The entry when it is live, NULL otherwise. Safe inside a crash handler. */
static KSCrashMonitorEntry *liveEntry(KSCrashMonitorAPIList *monitorList, size_t i)
{
    KSCrashMonitorEntry *entry = &monitorList->entries[i];
    return atomic_load_explicit(&entry->state, memory_order_acquire) == KSCrashMonitorEntryLive ? entry : NULL;
}

/** Whether `api` is the monitor in `entry`: the table it was added with, or the entry's own copy
 *  of it. Decided without calling the monitor.
 */
static bool isSameMonitor(const KSCrashMonitorEntry *entry, const KSCrashMonitorAPI *api)
{
    return api != NULL && entry->api.context == api->context && entry->api.monitorId == api->monitorId;
}

static KSCrashMonitorEntry *entryForMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry != NULL && isSameMonitor(entry, api)) {
            return entry;
        }
    }
    return NULL;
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
 */
static void setEnabled(KSCrashMonitorEntry *entry, bool enabled)
{
    if (entry->kind == KSCrashMonitorKindPlugin && atomic_exchange(&entry->isEnabled, enabled) == enabled) {
        return;
    }
    entry->api.setEnabled(enabled, entry->api.context);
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
    // is added. A monitor that never set an id reports the default placeholder, which is not an
    // identity: several unconfigured monitors are not duplicates of each other.
    const char *reportedId = api->monitorId(api->context);
    const bool hasId = reportedId != NULL && reportedId[0] != '\0' &&
                       strncmp(reportedId, KSCRASH_MONITOR_ID_UNSET, KSCRASH_MONITOR_ID_MAX_LENGTH) != 0;
    const KSCrashMonitorFlag flags = api->monitorFlags(api->context);
    if (hasId && strnlen(reportedId, KSCRASH_MONITOR_ID_MAX_LENGTH) >= KSCRASH_MONITOR_ID_MAX_LENGTH) {
        // Lookups compare whole ids, so an id the entry cannot hold whole would never be found.
        KSLOG_ERROR("Monitor id \"%.*s...\" is %d bytes or longer. Skipping addition.",
                    KSCRASH_MONITOR_ID_MAX_LENGTH - 1, reportedId, KSCRASH_MONITOR_ID_MAX_LENGTH);
        return false;
    }

    // The id, not the table, is what identifies a monitor: it routes report sections, sidecar
    // directories and stitch callbacks, so two monitors sharing one would be misrouted. Checked
    // first, over the whole list, because a duplicate can sit in any entry.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *existing = liveEntry(monitorList, i);
        if (existing == NULL) {
            continue;
        }
        if (isSameMonitor(existing, api)) {
            KSLOG_DEBUG("Monitor %s already exists. Skipping addition.", existing->monitorId);
            return false;
        }
        if (hasId && strncmp(existing->monitorId, reportedId, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
            KSLOG_ERROR("A monitor with id \"%s\" is already registered. Skipping addition.", reportedId);
            // Loud in debug, where the mistake is introduced. In release the monitor is
            // simply not added, which beats misrouting one monitor's sections to another.
            assert(!g_duplicateIdAsserts);
            return false;
        }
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
        return false;
    }

    entry->api = *api;
    memset(entry->monitorId, 0, sizeof(entry->monitorId));
    if (hasId) {
        strlcpy(entry->monitorId, reportedId, sizeof(entry->monitorId));
    }
    entry->flags = flags;
    entry->kind = kind;
    atomic_store(&entry->isEnabled, false);
    atomic_store_explicit(&entry->state, KSCrashMonitorEntryLive, memory_order_release);

    // Two threads adding the same monitor, or different monitors with the same id, can both pass
    // the scan above before either goes live. Settle it after the fact by entry order: the
    // earliest entry wins and a later one backs out. An earlier entry still being filled in may
    // be the other racer, so it is waited for; it only ever waits on entries below its own, so
    // two racers never wait on each other, and exactly one survives.
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *existing = &monitorList->entries[i];
        if (existing == entry) {
            break;
        }
        uint8_t state;
        while ((state = atomic_load_explicit(&existing->state, memory_order_acquire)) == KSCrashMonitorEntryClaimed) {
            sched_yield();
        }
        if (state != KSCrashMonitorEntryLive) {
            continue;
        }
        if (isSameMonitor(existing, api) ||
            (hasId && strncmp(existing->monitorId, entry->monitorId, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0)) {
            KSLOG_ERROR("Monitor \"%s\" was registered concurrently. Backing out.", entry->monitorId);
            // Taken out the way a removal does it: while it was live an enable pass may have
            // turned it on, and nothing would turn it off once the entry is gone.
            atomic_store(&entry->state, KSCrashMonitorEntryClaimed);
            setEnabled(entry, false);
            atomic_store(&entry->state, KSCrashMonitorEntryFree);
            return false;
        }
    }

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

void kscmr_removeMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api)
{
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry == NULL || !isSameMonitor(entry, api)) {
            continue;
        }
        uint8_t expected = KSCrashMonitorEntryLive;
        if (atomic_compare_exchange_strong(&entry->state, &expected, KSCrashMonitorEntryClaimed)) {
            setEnabled(entry, false);
            atomic_store(&entry->state, KSCrashMonitorEntryFree);
        }
    }
}

#pragma mark - Queries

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

const KSCrashMonitorAPI *kscmr_getMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId)
{
    KSCrashMonitorEntry *entry = entryForId(monitorList, monitorId);
    return entry != NULL ? &entry->api : NULL;
}

bool kscmr_isMonitorEnabled(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api)
{
    KSCrashMonitorEntry *entry = entryForMonitor(monitorList, api);
    return entry != NULL && isEnabled(entry);
}

bool kscmr_isMonitorEnabledById(KSCrashMonitorAPIList *monitorList, const char *monitorId)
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
    for (size_t i = 0; i < KSCRASH_MONITOR_API_COUNT; i++) {
        KSCrashMonitorEntry *entry = liveEntry(monitorList, i);
        if (entry == NULL) {
            continue;
        }
        setEnabled(entry, !(isDebuggerUnsafe && (entry->flags & KSCrashMonitorFlagDebuggerUnsafe)));
        const bool enabled = isEnabled(entry);
        if (!(entry->flags & KSCrashMonitorFlagPlugin)) {
            anyMonitorActive |= enabled;
        }
        KSLOG_DEBUG("Monitor %s is now %sabled.", entry->monitorId, enabled ? "en" : "dis");
    }

    return anyMonitorActive;
}

void kscmr_setMonitorEnabled(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api, bool enabled)
{
    KSCrashMonitorEntry *entry = entryForMonitor(monitorList, api);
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
