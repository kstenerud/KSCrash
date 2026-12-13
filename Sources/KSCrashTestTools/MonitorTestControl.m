//
//  MonitorTestControl.m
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

#import "MonitorTestControl.h"

#import "KSCrashMonitorAPI.h"

// The monitor system's test seams. They are in no header: this is their one caller.
extern bool kscm_testcode_addPluginMonitor(const KSCrashMonitorAPI *api);
extern void kscm_testcode_removeMonitor(const char *monitorId);
extern void kscm_testcode_installMonitor(const char *monitorId);
extern void kscm_testcode_uninstallMonitor(const char *monitorId);
extern void kscm_testcode_uninstallAllMonitors(void);

bool monitortest_addPlugin(const KSCrashMonitorAPI *api) { return kscm_testcode_addPluginMonitor(api); }

void monitortest_remove(const char *monitorId) { kscm_testcode_removeMonitor(monitorId); }

void monitortest_install(const char *monitorId) { kscm_testcode_installMonitor(monitorId); }

void monitortest_uninstall(const char *monitorId) { kscm_testcode_uninstallMonitor(monitorId); }

void monitortest_uninstallAll(void) { kscm_testcode_uninstallAllMonitors(); }
