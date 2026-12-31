//
//  KSCrashMonitor_LifecycleStitch.m
//
//  Created by Alexander Cohen on 2026-02-26.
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

#import "KSCrashMonitor_Lifecycle.h"
#import "KSCrashRunContext.h"

#import "KSCrashAppTransitionState.h"
#import "KSCrashReportFields.h"
#import "KSCrashStitch.h"

#import <Foundation/Foundation.h>

// session_id is added at stitch time, never at crash time, from the run's .sessions log rather
// than its sidecar, so a run whose sidecar is gone or corrupt still gets it. Absent when the run
// recorded no session.
static CFDictionaryRef stitchSessionID(CFDictionaryRef reportDict)
{
    id reportVal = ((__bridge NSDictionary *)reportDict)[KSCrashField_Report];
    id storedRunID = [reportVal isKindOfClass:[NSDictionary class]] ? reportVal[KSCrashField_RunID] : nil;
    NSString *runID = [storedRunID isKindOfClass:[NSString class]] ? storedRunID : nil;
    char sessionID[KSID_SIZE] = "";
    if (!kslifecycle_copyLastSessionIDForRunID(runID.UTF8String, sessionID, sizeof(sessionID))) {
        CFRetain(reportDict);
        return reportDict;
    }
    NSMutableDictionary *dict = [(__bridge NSDictionary *)reportDict mutableCopy];
    ksstitch_object(dict, KSCrashField_Report)[KSCrashField_SessionID] = @(sessionID);
    return (__bridge_retained CFDictionaryRef)dict;
}

CFDictionaryRef kscm_lifecycle_createEditedReport(CFDictionaryRef reportDict, const char *sidecarPath,
                                                  KSCrashSidecarScope scope, __unused void *context)
{
    if (reportDict != NULL && scope == KSCrashSidecarScopeFinal) {
        return stitchSessionID(reportDict);
    }

    __block KSCrash_LifecycleData lc = {};
    NSDictionary *stitched = ksstitch_stitchedReport(
        (__bridge NSDictionary *)reportDict, sidecarPath, scope, KSCrashSidecarScopeRun,
        ^(const char *path) {
            return kssidecar_readLifecycle(path, &lc);
        },
        ^(NSMutableDictionary *report) {
            NSMutableDictionary *stats = [NSMutableDictionary dictionary];
            stats[KSCrashField_AppActive] = @((BOOL)lc.applicationIsActive);
            stats[KSCrashField_AppInFG] = @((BOOL)lc.applicationIsInForeground);
            stats[KSCrashField_LaunchesSinceCrash] = @(lc.launchesSinceLastCrash);
            stats[KSCrashField_SessionsSinceCrash] = @(lc.sessionsSinceLastCrash);
            stats[KSCrashField_ActiveTimeSinceCrash] = @(kslifecycle_nsToSeconds(lc.activeDurationSinceLastCrashNs));
            stats[KSCrashField_BGTimeSinceCrash] = @(kslifecycle_nsToSeconds(lc.backgroundDurationSinceLastCrashNs));
            stats[KSCrashField_SessionsSinceLaunch] = @(lc.sessionsSinceLaunch);
            stats[KSCrashField_ActiveTimeSinceLaunch] = @(kslifecycle_nsToSeconds(lc.activeDurationSinceLaunchNs));
            stats[KSCrashField_BGTimeSinceLaunch] = @(kslifecycle_nsToSeconds(lc.backgroundDurationSinceLaunchNs));
            stats[KSCrashField_AppTransitionState] =
                @(ksapp_transitionStateToString((KSCrashAppTransitionState)lc.transitionState));
            stats[KSCrashField_UserPerceptible] = @((BOOL)lc.userPerceptible);
            stats[KSCrashField_TaskRole] = @(kstaskrole_toString(lc.taskRole));
            ksstitch_object(report, KSCrashField_System)[KSCrashField_AppStats] = stats;
        });
    return (__bridge_retained CFDictionaryRef)stitched;
}
