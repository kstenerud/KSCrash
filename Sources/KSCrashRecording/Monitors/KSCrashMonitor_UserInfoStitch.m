//
//  KSCrashMonitor_UserInfoStitch.m
//
//  Created by Alexander Cohen on 2026-03-01.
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

#import "KSCrashMonitor_UserInfo.h"
#import "KSJSONCodecObjC.h"
#import "KSKeyValueStore.h"

#import "KSCrashReportFields.h"
#import "KSCrashStitch.h"

#import <Foundation/Foundation.h>
#include <string.h>

#import "KSLogger.h"

// ============================================================================
#pragma mark - Iteration Callbacks -
// ============================================================================

/** A key whose final record does not read as a value is absent, not unchanged:
 *  the crash-time callback may already have written the same key into the user
 *  section, and it must not go on serving a value the store says was replaced.
 *  This is the same outcome the live getter, `keys`, and the run-summary
 *  stitch produce for that record. */
static void resolveToAbsence(NSMutableDictionary *dict, NSString *key) { [dict removeObjectForKey:key]; }

static void onString(const char *key, uint16_t keyLen, const char *value, uint16_t valueLen, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey == nil) {
        return;
    }
    NSString *nsVal = [[NSString alloc] initWithBytes:value length:valueLen encoding:NSUTF8StringEncoding];
    if (nsVal == nil) {
        resolveToAbsence(dict, nsKey);
        return;
    }
    dict[nsKey] = nsVal;
}

static void onInt64(const char *key, uint16_t keyLen, int64_t value, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey) {
        dict[nsKey] = @(value);
    }
}

static void onUInt64(const char *key, uint16_t keyLen, uint64_t value, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey) {
        dict[nsKey] = @(value);
    }
}

static void onDouble(const char *key, uint16_t keyLen, double value, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey == nil) {
        return;
    }
    // JSON carries no non-finite number: the encoder writes `1e999` for an
    // infinity and `null` for a NaN, and the strict reader on the other side
    // rejects the whole report over it. A record holding one (a foreign
    // writer, or a build that predates the write-side guard) is absence, the
    // same verdict the run summary reaches.
    if (!isfinite(value)) {
        resolveToAbsence(dict, nsKey);
        return;
    }
    dict[nsKey] = @(value);
}

static void onBool(const char *key, uint16_t keyLen, bool value, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey) {
        dict[nsKey] = @(value);
    }
}

static void onDate(const char *key, uint16_t keyLen, int64_t nanosecondsSince1970, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey) {
        // Seconds since 1970, the model's date representation, not an NSDate:
        // the encoder would turn an NSDate into a second-resolution UTC
        // string, which reads back as a string rather than the instant that
        // was set, and would disagree with the same run's summary.
        NSTimeInterval seconds = (NSTimeInterval)nanosecondsSince1970 / 1e9;
        dict[nsKey] = @(seconds);
    }
}

static void onJSON(const char *key, uint16_t keyLen, const char *json, uint16_t jsonLen, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey == nil) {
        return;
    }
    // The store does not validate JSON, so bytes that do not decode (a torn or
    // foreign record) are absence, never a delivery failure; so is anything
    // but a container, the only JSON values. A bad member refuses the whole
    // record: the live getter and the run-summary stitch read these bytes with
    // Foundation, which rejects the document, so dropping just that member
    // would put a value in the report every other reader calls absent.
    id value = ksstitch_containerFromJSON(json, jsonLen, KSKVS_VALUE_ENCODE_DEPTH);
    if (value != nil) {
        dict[nsKey] = value;
    } else {
        resolveToAbsence(dict, nsKey);
    }
}

// ============================================================================
#pragma mark - Tombstone Callback -
// ============================================================================

static void onRemoved(const char *key, uint16_t keyLen, void *ctx)
{
    NSMutableDictionary *dict = (__bridge NSMutableDictionary *)ctx;
    NSString *nsKey = [[NSString alloc] initWithBytes:key length:keyLen encoding:NSUTF8StringEncoding];
    if (nsKey) {
        [dict removeObjectForKey:nsKey];
    }
}

/** A record this build cannot read is not a reason to go on serving the value
 *  it replaced: the crash-time callback may have written this key into the
 *  user section already, and the other readers of the record all report the
 *  key as absent. This is the only reader that starts from a value, so it is
 *  the only one that has to do anything here. */
static void onUnknown(const char *key, uint16_t keyLen, __unused uint8_t type, void *ctx)
{
    onRemoved(key, keyLen, ctx);
}

// ============================================================================
#pragma mark - Stitch -
// ============================================================================

CFDictionaryRef kscm_userinfo_createEditedReport(CFDictionaryRef reportDict, const char *sidecarPath,
                                                 KSCrashSidecarScope scope, __unused void *context)
{
    __block KSKeyValueStore *store = NULL;
    NSDictionary *stitched = ksstitch_stitchedReport(
        (__bridge NSDictionary *)reportDict, sidecarPath, scope, KSCrashSidecarScopeRun,
        ^(const char *path) {
            // Validates magic and version. Only an environmental failure is worth
            // a retry; a corrupt sidecar, or one that went away between the
            // directory scan and this open, delivers without the metadata, which
            // is what the run summary does with the same file.
            KSKVSOpenStatus status = KSKVSOpenSuccess;
            store = kskvs_create(path, KSKVSModeRead, NULL, &status);
            if (store != NULL) {
                return KSCrashSidecarReadOK;
            }
            return status == KSKVSOpenFailure ? KSCrashSidecarReadFailure : KSCrashSidecarReadUnrecoverable;
        },
        ^(NSMutableDictionary *report) {
            // Starts from the user section the crash-time writer left, if any: live
            // values overwrite, removals remove.
            id existing = report[KSCrashField_User];
            NSMutableDictionary *user = [existing isKindOfClass:[NSDictionary class]]
                                            ? [existing mutableCopy]
                                            : [NSMutableDictionary dictionary];
            KSKVSCallbacks callbacks = {
                .onString = onString,
                .onInt64 = onInt64,
                .onUInt64 = onUInt64,
                .onDouble = onDouble,
                .onBool = onBool,
                .onDate = onDate,
                .onJSON = onJSON,
                .onRemoved = onRemoved,
                .onUnknown = onUnknown,
            };
            kskvs_iterate(store, &callbacks, (__bridge void *)user);
            kskvs_destroy(store);
            // A report with no user section gets one only when the sidecar put something in it.
            if ([existing isKindOfClass:[NSDictionary class]] || user.count > 0) {
                report[KSCrashField_User] = user;
            }
        });
    return (__bridge_retained CFDictionaryRef)stitched;
}
