//
//  KSCrashMonitor_WatchdogStitch.m
//
//  Created by Alexander Cohen on 2026-02-01.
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

#import "KSCrashMonitor_WatchdogSidecar.h"

#import "KSCrashAppTransitionState.h"
#import "KSCrashC.h"
#import "KSCrashMonitor_Watchdog.h"
#import "KSCrashReportFields.h"
#import "KSCrashRunContext.h"
#import "KSCrashStitch.h"
#import "KSID.h"

#import <Foundation/Foundation.h>

#import "KSLogger.h"

static NSString *runIDOfReport(NSDictionary *report)
{
    id reportVal = report[KSCrashField_Report];
    id storedRunID = [reportVal isKindOfClass:[NSDictionary class]] ? reportVal[KSCrashField_RunID] : nil;
    return [storedRunID isKindOfClass:[NSString class]] ? storedRunID : nil;
}

/** Whether something other than the hang ended the report's run: a crash handler
 *  ran, or the run exited cleanly (SIGTERM, a normal termination), as that run's
 *  lifecycle recorded it. A run whose lifecycle cannot be read says no: nothing
 *  then shows that the hang was not what ended it.
 */
static bool runEndedByAnotherEvent(NSDictionary *report)
{
    KSCrashRunContext run = {};
    ksruncontext_contextForRunID(runIDOfReport(report).UTF8String, kscm_watchdog_runSidecarPathForRunIDProvider(),
                                 &run);
    if (!run.lifecycleValid) {
        return false;
    }
    return run.lifecycle.monitorHandlerRan || run.lifecycle.cleanExit;
}

/** A watchdog report is written as the kill the OS makes of a hang. Whether the
 *  hang is what ended the process is only known at delivery, from the run: the
 *  hang did when it had not recovered and nothing else ended the run. Otherwise
 *  the report is the hang, not a death.
 */
static void resolveWatchdogError(NSMutableDictionary *errorDict, bool recovered, NSDictionary *report)
{
    bool killedInHang = !recovered && !runEndedByAnotherEvent(report);
    if (killedInHang) {
        errorDict[KSCrashField_IsFatal] = @YES;
        errorDict[KSCrashField_IsCleanExit] = @NO;
        return;
    }
    errorDict[KSCrashField_Type] = KSCrashExcType_Hang;
    [errorDict removeObjectForKey:KSCrashField_Signal];
    [errorDict removeObjectForKey:KSCrashField_Mach];
    [errorDict removeObjectForKey:KSCrashField_ExitReason];
    errorDict[KSCrashField_IsFatal] = @NO;
    [errorDict removeObjectForKey:KSCrashField_IsCleanExit];
}

static bool isWatchdogReport(NSDictionary *report)
{
    id reportSectionVal = report[KSCrashField_Report];
    if (![reportSectionVal isKindOfClass:[NSDictionary class]]) {
        return false;
    }
    id monitorIdVal = ((NSDictionary *)reportSectionVal)[KSCrashField_MonitorId];
    return [monitorIdVal isKindOfClass:[NSString class]] && [monitorIdVal isEqualToString:@"Watchdog"];
}

/** The final pass. A watchdog report the run pass gave no hang section had no
 *  readable sidecar, and it still says what the cause of death was. An
 *  unfinalized watchdog report is from a run that ended during its hang (a
 *  recovered hang's report is finalized or deleted), so it did not recover. A
 *  report of the live run is left as it is: that run has not ended.
 */
static CFDictionaryRef stitchWithoutSidecar(CFDictionaryRef reportDict)
{
    NSDictionary *report = (__bridge NSDictionary *)reportDict;
    id crashVal = report[KSCrashField_Crash];
    id errorVal = [crashVal isKindOfClass:[NSDictionary class]] ? crashVal[KSCrashField_Error] : nil;
    id hangVal = [errorVal isKindOfClass:[NSDictionary class]] ? errorVal[KSCrashField_Hang] : nil;
    bool hasHangSection = [hangVal isKindOfClass:[NSDictionary class]] && hangVal[KSCrashField_HangRecovered] != nil;
    NSString *runID = runIDOfReport(report);
    const char *liveRunID = kscrash_getRunID();
    bool isLiveRun = runID != nil && liveRunID != NULL && strncmp(runID.UTF8String, liveRunID, KSID_SIZE) == 0;
    if (!isWatchdogReport(report) || ![errorVal isKindOfClass:[NSDictionary class]] || hasHangSection || isLiveRun) {
        CFRetain(reportDict);
        return reportDict;
    }

    NSMutableDictionary *dict = [report mutableCopy];
    NSMutableDictionary *crash = [crashVal mutableCopy];
    NSMutableDictionary *errorDict = [errorVal mutableCopy];
    resolveWatchdogError(errorDict, false, report);
    crash[KSCrashField_Error] = errorDict;
    dict[KSCrashField_Crash] = crash;
    return (__bridge_retained CFDictionaryRef)dict;
}

CFDictionaryRef kscm_watchdog_createStitchedReport(CFDictionaryRef reportDict, const char *sidecarPath,
                                                   KSCrashSidecarScope scope, __unused void *context)
{
    if (reportDict != NULL && scope == KSCrashSidecarScopeFinal) {
        return stitchWithoutSidecar(reportDict);
    }

    __block KSCrash_HangData sc = {};
    NSDictionary *stitched = ksstitch_stitchedReport(
        (__bridge NSDictionary *)reportDict, sidecarPath, scope, KSCrashSidecarScopeRun,
        ^(const char *path) {
            return kssidecar_readHang(path, &sc);
        },
        ^(NSMutableDictionary *report) {
            // The hang goes into crash.error. A report without one has nowhere to
            // take it, and no later read adds one, so it delivers without the hang.
            id crashValue = report[KSCrashField_Crash];
            if (![crashValue isKindOfClass:[NSDictionary class]] ||
                ![crashValue[KSCrashField_Error] isKindOfClass:[NSDictionary class]]) {
                KSLOG_ERROR(@"Malformed report: no crash.error object to add the hang to");
                return;
            }
            NSMutableDictionary *error =
                ksstitch_object(ksstitch_object(report, KSCrashField_Crash), KSCrashField_Error);

            // The hang section goes on every report from the run, as context (an
            // exception that occurred during a hang, say). Only the Watchdog's own
            // reports have their fatality and error type changed.
            NSMutableDictionary *hang = [NSMutableDictionary dictionary];
            hang[KSCrashField_HangStartNanoseconds] = @(sc.startTimestamp);
            hang[KSCrashField_HangStartRole] = @(kstaskrole_toString(sc.startRole));
            hang[KSCrashField_HangStartTransitionState] = @(ksapp_transitionStateToString(sc.startTransitionState));
            if (sc.header.version >= 2) {
                // Version 1 never recorded it.
                hang[KSCrashField_DuringStartup] = sc.duringStartup ? @YES : @NO;
            }
            hang[KSCrashField_HangEndNanoseconds] = @(sc.endTimestamp);
            hang[KSCrashField_HangEndRole] = @(kstaskrole_toString(sc.endRole));
            hang[KSCrashField_HangEndTransitionState] = @(ksapp_transitionStateToString(sc.endTransitionState));

            // A report records its own moment: whether the hang had ended by the time
            // the report was taken. Two reports of the same hang taken at different
            // moments can differ, and both are right.
            hang[KSCrashField_HangRecovered] = sc.recovered ? @YES : @NO;
            error[KSCrashField_Hang] = hang;

            if (isWatchdogReport(report)) {
                resolveWatchdogError(error, sc.recovered, report);
            }
        });
    return (__bridge_retained CFDictionaryRef)stitched;
}
