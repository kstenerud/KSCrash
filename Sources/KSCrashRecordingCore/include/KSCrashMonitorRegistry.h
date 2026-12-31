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
 * and flags, taken once when it is added, plus its kind and whether it is running.
 * Nothing in an entry points into the monitor's memory except the table's own context. Reading
 * takes no lock and calls no monitor code to learn about one, so it is safe inside a crash
 * handler.
 *
 * Adding claims a free entry, fills it in, and only then publishes it as live, so a reader sees
 * a whole entry or none. Monitors are added and removed from one thread, one change at a time;
 * a change that overlaps another is refused.
 *
 * The monitors are fixed for the run once they are installed: that pass runs once, and after
 * it starts nothing is added. So in an app an entry is written once and never changes.
 * Removing one monitor, and installing or uninstalling one, are for tests: an entry a removal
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
    /** The system's copy of the monitor's table, its flags included. Its `monitorId` points at
     *  the array below. */
    KSCrashMonitorAPI api;
    char monitorId[KSCRASH_MONITOR_ID_MAX_LENGTH];
    KSCrashMonitorKind kind;
    /** Whether the monitor is running: its onInstall returned true and it has not been
     *  uninstalled since. The system holds this for every monitor, and no monitor is asked. */
    _Atomic(bool) isRunning;
} KSCrashMonitorEntry;

typedef struct {
    KSCrashMonitorEntry entries[KSCRASH_MONITOR_API_COUNT];
    /** Set while an add or a removal is under way. */
    _Atomic(bool) isChanging;
    /** Set when the monitors start being installed. Nothing is added after that, and they
     *  are not installed a second time. */
    _Atomic(bool) isFixed;
} KSCrashMonitorAPIList;

/** Copy every registered monitor that stitches (stitchData or createEditedReport) into `buffer`, by value
 * (so the caller never holds registry pointers across a walk), up to `capacity`.
 *
 * @return The number of monitors copied.
 */
size_t kscmr_copyStitchableMonitors(KSCrashMonitorAPIList *monitorList, KSCrashStitchableMonitor *buffer,
                                    size_t capacity);

/** Copy the monitor registered under `monitorId` into `out`, by value, when it stitches.
 *
 * @param monitorList The registry to look in.
 * @param monitorId The monitor's id.
 * @param out Receives the copy.
 * @return false when no monitor is registered under that id, or it does not stitch.
 */
bool kscmr_copyStitchableMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId,
                                 KSCrashStitchableMonitor *out);

/**
 * Installs every monitor that has been added: each one's onInstall is called, and the monitor
 * is running when that returns true. A monitor flagged KSCrashMonitorFlagDebuggerUnsafe is
 * left out while a debugger is attached. A monitor that could not start is left stopped, and
 * the rest go on.
 *
 * This fixes the monitors for the run: it runs once, and from its start no monitor is added.
 * A second call is refused, and asserts in debug.
 *
 * A plugin does not count toward the result. When the list holds monitors that count and none
 * of them started, the pass uninstalls whatever it did start, so it leaves nothing running.
 *
 * @return bool True if at least one monitor that counts is running. False if none is, or the
 *         call was refused.
 */
bool kscmr_installMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Tells every running monitor that all the monitors have been installed.
 *
 * Called after kscmr_installMonitors and before the run context is set up. A monitor that
 * records current-run data the run context needs (e.g. boot time) does so here.
 */
void kscmr_notifyAllMonitorsInstalled(KSCrashMonitorAPIList *monitorList);

/**
 * Tells every running monitor that the run context is ready, so the previous run's data can
 * be read. Must only be called after the run context has been set up.
 */
void kscmr_notifyRunContextReady(KSCrashMonitorAPIList *monitorList);

/**
 * Uninstalls every running monitor.
 */
void kscmr_uninstallAllMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Uninstalls only the built-in monitors that declare KSCrashMonitorFlagAsyncSafe.
 *
 * Safe to call from a crash handler, because the flag says the monitor's onUninstall is
 * async-signal-safe. Every such monitor is told, whether or not it counts as running. Monitors
 * without the flag are skipped: stopping them may take ObjC messaging or locks, and they need
 * no cleanup in a process that is ending. Plugins are skipped without being called.
 */
void kscmr_uninstallAsyncSafeMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Adds a plugin monitor to the system.
 *
 * A monitor whose id is KSCRASH_MONITOR_ID_MAX_LENGTH bytes or longer is not added.
 *
 * A monitor added here is a plugin, whatever flags it declares. Inside a crash handler it runs
 * only its event hook (see KSCrashMonitorAPI).
 *
 * @param monitorList The list to add to.
 * @param api Pointer to the monitor's API.
 * @return `true` if the monitor was successfully added, `false` if it was not.
 *
 * The id is the monitor's identity, and every other call names the monitor by it. A monitor
 * without an id, or with one already registered, is not added. Being added does not install it.
 * Once the monitors have started being installed they are fixed, and an add is refused and
 * asserts in debug.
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
 * Uninstalls and removes the monitor registered under `monitorId`. Does nothing when there is none.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 */
void kscmr_removeMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId);

/**
 * Removes every monitor, for an install that failed to take back what it registered.
 *
 * Refused, with an assert in debug, while any monitor is running: an install that failed has
 * none, and monitors that are running stay for the run.
 *
 * @param monitorList The list to empty.
 */
void kscmr_removeAllMonitors(KSCrashMonitorAPIList *monitorList);

/**
 * Calls the `willHandleEvent` callback of every running monitor.
 *
 * Safe inside a crash handler: no monitor is asked whether it is running, since the system
 * holds that.
 *
 * @param monitorList The list of monitors to iterate.
 * @param ctx The monitor context to be populated with contextual information.
 */
void kscmr_willHandleEvent(KSCrashMonitorAPIList *monitorList, struct KSCrash_MonitorContext *ctx);

/**
 * Installs one registered monitor, outside kscmr_installMonitors.
 *
 * Applies the same debugger policy: while a debugger is attached, a monitor flagged
 * KSCrashMonitorFlagDebuggerUnsafe is left alone. Does nothing for a monitor that is not
 * registered, or one already running.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 */
void kscmr_installMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId);

/**
 * Uninstalls one registered monitor. Does nothing for a monitor that is not registered, or one
 * that is not running.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 */
void kscmr_uninstallMonitor(KSCrashMonitorAPIList *monitorList, const char *monitorId);

/**
 * Whether the monitor registered under `monitorId` is running.
 *
 * @param monitorList The list holding the monitor.
 * @param monitorId The monitor's id.
 * @return false when no monitor is registered under that id.
 */
bool kscmr_isMonitorRunning(KSCrashMonitorAPIList *monitorList, const char *monitorId);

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
