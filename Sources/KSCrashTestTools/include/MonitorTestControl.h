//
//  MonitorTestControl.h
//
//  Created by Alexander Cohen on 2026-12-05.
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

#ifndef HDR_MonitorTestControl_h
#define HDR_MonitorTestControl_h

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Declared, not included: the headers here stand on their own, as the others in this folder do.
struct KSCrashMonitorAPI;

/** Changes to the registered monitors, for tests.
 *
 *  An install decides the monitors for the whole run, so outside a test nothing adds one once
 *  they are installed, and nothing removes, installs or uninstalls one on its own. A test does: to
 *  try one monitor by itself, or to add its monitor to a process another suite installed
 *  (the test bundles share one process, and it installs once).
 */

/** Adds a plugin monitor, also when the monitors are already fixed for the run.
 *
 * @param api The monitor's table.
 *
 * @return false when the registry refused it, as it does an id already registered.
 */
bool monitortest_addPlugin(const struct KSCrashMonitorAPI *api);

/** Uninstalls and removes the monitor registered under `monitorId`, if there is one.
 *
 * @param monitorId The monitor's id.
 */
void monitortest_remove(const char *monitorId);

/** Installs one registered monitor. While a debugger is attached, a monitor flagged as unsafe
 *  under one is left alone.
 *
 * @param monitorId The monitor's id.
 */
void monitortest_install(const char *monitorId);

/** Uninstalls one registered monitor.
 *
 * @param monitorId The monitor's id.
 */
void monitortest_uninstall(const char *monitorId);

/** Uninstalls every registered monitor. */
void monitortest_uninstallAll(void);

#ifdef __cplusplus
}
#endif

#endif  // HDR_MonitorTestControl_h
