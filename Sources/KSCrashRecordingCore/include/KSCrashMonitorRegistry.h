//
//  KSCrashMonitorRegistry.h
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

#ifndef HDR_KSCrashMonitorRegistry_h
#define HDR_KSCrashMonitorRegistry_h

#include <stdbool.h>

#include "KSCrashMonitorAPI.h"
#include "KSCrashNamespace.h"

#ifdef __cplusplus
extern "C" {
#endif

/*
 * The monitor list.
 *
 * Each entry holds its own copy of everything the system knows about a monitor: its table, id
 * and flags, taken once when it is added, plus its kind and, for a plugin, its enabled state.
 * Nothing in an entry points into the monitor's memory except the table's own context. Reading
 * takes no lock and calls no monitor code to learn about one, so it is safe inside a crash
 * handler.
 *
 * Adding claims a free entry, fills it in, and only then publishes it as live, so a reader sees
 * a whole entry or none. Monitors are added and removed from one thread, one change at a time;
 * a change that overlaps another is refused.
 *
 * The monitors are fixed for the run once they are enabled: the enable pass runs once, and
 * after it starts nothing is added. So in an app an entry is written once and never changes.
 * Removing one monitor and setting one monitor's state are for tests: an entry a removal
 * frees can be reused while a reader is still looking at it.
 *
 * There are 100 entries because there will never be that many monitors in existence. No
 * allocations are made.
 */
#define KSCRASH_MONITOR_API_COUNT 100

/** How a monitor came to be registered, which decides what the system may ask of it. */
typedef enum {
    /** Registered through kscmr_addBuiltInMonitor; every callback is written to run inside a
     *  crash handler. */
    KSCrashMonitorKindBuiltIn,
    /** Anything else. Inside a crash handler it runs only its event hook. */
    KSCrashMonitorKindPlugin,
} KSCrashMonitorKind;

typedef enum {
    KSCrashMonitorEntryFree = 0,
    /** Being filled in or taken out; not to be read. */
    KSCrashMonitorEntryClaimed,
    KSCrashMonitorEntryLive,
} KSCrashMonitorEntryState;

typedef struct {
    /** The other fields are only to be read while this is live. */
    _Atomic(uint8_t) state;
    KSCrashMonitorAPI api;
    /** Empty when the monitor reported no id. */
    char monitorId[KSCRASH_MONITOR_ID_MAX_LENGTH];
    KSCrashMonitorFlag flags;
    KSCrashMonitorKind kind;
    /** A plugin's enabled state, which the system owns. Unused for a built-in, which reports a
     *  handler that failed to install through its own isEnabled. */
    _Atomic(bool) isEnabled;
} KSCrashMonitorEntry;

typedef struct {
    KSCrashMonitorEntry entries[KSCRASH_MONITOR_API_COUNT];
    /** Set while an add or a removal is under way. */
    _Atomic(bool) isChanging;
    /** Set when the enable pass starts. Nothing is added after that, and the pass does not
     *  run again. */
    _Atomic(bool) isFixed;
} KSCrashMonitorAPIList;

/** Copy every registered monitor that implements createStitchedReport into `buffer`, by value
 * (so the caller never holds registry pointers across a walk), up to `capacity`.
 *
 * @return The number of monitors copied.
 */
size_t kscmr_copyStitchableMonitors(KSCrashMonitorAPIList *monitorList, KSCrashStitchableMonitor *buffer,
                                    size_t capacity);

/**
 * Enable all added crash monitors.
 *
 * Enables all monitors that have been added to the system. However, not all
 * monitors may be activated due to certain conditions. Monitors that are
 * considered unsafe in a debugging environment or require specific safety
 * measures for asynchronous operations may not be activated.
 *
 * This fixes the monitors for the run: it runs once, and from its start no monitor is added.
 * A second call is refused, and asserts in debug.
 *
 * A plugin does not count toward the result. When the list holds monitors that count and none
 * of them started, the pass stops whatever it did start, so it leaves nothing running.
 *
 * @return bool True if at least one monitor that counts was enabled. False if none was, or the
 *         call was refused.
 */
bool kscmr_enableMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Notify all enabled monitors that monitors have been enabled.
 *
 * Called after enableMonitors but before RunContext init.  Monitors that
 * populate current-run sidecar data needed by RunContext (e.g. boot time)
 * should do so here.
 */
void kscmr_notifyPostMonitorsEnabled(KSCrashMonitorAPIList *monitorList);

/**
 * Notify all enabled monitors that the system is fully initialized.
 *
 * Monitors may use this callback to read previous-run analysis from RunContext.
 * Must only be called after RunContext has been initialized.
 */
void kscmr_notifyPostSystemEnable(KSCrashMonitorAPIList *monitorList);

/**
 * Disables all active crash monitors.
 *
 * Turns off all currently active monitors.
 */
void kscmr_disableAllMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Disables only built-in crash monitors that have the KSCrashMonitorFlagAsyncSafe flag.
 *
 * This is safe to call from a crash handler (signal handler context) because
 * it only disables monitors whose setEnabled() implementation is async-signal-safe.
 * Non-async-safe monitors (e.g., Memory, Watchdog) are skipped since
 * their cleanup may involve ObjC messaging or other non-signal-safe operations,
 * and they don't need cleanup anyway since the process is terminating.
 * Plugins are skipped without being called.
 */
void kscmr_disableAsyncSafeMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Adds a plugin monitor to the system.
 *
 * A monitor whose id is KSCRASH_MONITOR_ID_MAX_LENGTH bytes or longer is not added.
 *
 * A monitor added here is a plugin, whatever flags it declares. The system holds its enabled
 * state, and inside a crash handler it runs only its event hook (see KSCrashMonitorAPI).
 *
 * @param monitorList The list to add to.
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was successfully added, `false` if it was not.
 *
 * The id is the monitor's identity, and every other call names the monitor by it. A monitor
 * without an id, or with one already registered, is not added. Being added does not enable it.
 * Once the enable pass has started the monitors are fixed, and an add is refused and asserts
 * in debug.
 */
bool kscmr_addPluginMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api);

/**
 * Adds a built-in monitor to the system, one whose every callback is written to run inside a
 * crash handler. Only the built-in monitor table registers through here.
 *
 * @param monitorList The list to add to.
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was added, under the same rules as kscmr_addPluginMonitor.
 */
bool kscmr_addBuiltInMonitor(KSCrashMonitorAPIList *monitorList, const KSCrashMonitorAPI *api);

/**
 * Disables and removes the monitor registered under `monitorId`. Does nothing when there is none.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 */
void kscmr_removeMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId);

/**
 * Removes every monitor, for an install that failed to take back what it registered.
 *
 * Refused, with an assert in debug, while any monitor is enabled: an install that failed has
 * none, and monitors that are running stay for the run.
 *
 * @param monitorList The list to empty.
 */
void kscmr_removeAllMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Iterates through all enabled monitors and calls their `addContextualInfoToEvent` callback.
 *
 * Safe inside a crash handler: a plugin is never asked whether it is enabled, since the system
 * holds that state.
 *
 * @param monitorList The list of monitors to iterate.
 * @param ctx The monitor context to be populated with contextual information.
 */
void kscmr_addContextualInfoToEvent(KSCrashMonitorAPIList *monitorList, struct KSCrash_MonitorContext *ctx);

/**
 * Sets one registered monitor's enabled state, outside the bulk enable pass.
 *
 * Applies the same debugger policy as kscmr_enableMonitors: while a debugger is attached, a
 * monitor flagged KSCrashMonitorFlagDebuggerUnsafe stays disabled. Does nothing for a monitor
 * that is not registered.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 * @param enabled The state to set.
 */
void kscmr_setMonitorEnabled(KSCrashMonitorAPIList *monitorList, const char *monitorId, bool enabled);

/**
 * Whether the monitor registered under `monitorId` is enabled.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 * @return false when no monitor is registered under that id.
 */
bool kscmr_isMonitorEnabled(KSCrashMonitorAPIList *monitorList, const char *monitorId);

/**
 * Retrieves a monitor from the list by its unique identifier.
 *
 * @param monitorList The list of monitors to search.
 * @param monitorId The unique identifier of the monitor to retrieve.
 * @return The registry's copy of the monitor's API, or NULL if no monitor with the given ID exists.
 */
const KSCrashMonitorAPI *kscmr_getMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId);

#ifdef __cplusplus
}
#endif

#endif  // HDR_KSCrashMonitorRegistry_h
