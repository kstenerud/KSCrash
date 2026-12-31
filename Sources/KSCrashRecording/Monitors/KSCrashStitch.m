//
//  KSCrashStitch.m
//
//  Created by Alexander Cohen on 2026-10-03.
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

#import "KSCrashStitch.h"

#import "KSJSONCodecObjC.h"

#include <math.h>
#include <string.h>

NSDictionary *ksstitch_stitchedReport(NSDictionary *report, const char *sidecarPath, KSCrashSidecarScope scope,
                                      KSCrashSidecarScope stitchedScope,
                                      KSCrashSidecarReadResult (^NS_NOESCAPE read)(const char *path),
                                      void (^NS_NOESCAPE edit)(NSMutableDictionary *report))
{
    if (report == nil) {
        return nil;
    }
    if (scope != stitchedScope) {
        // Not this stitcher's scope (the final pass reaches every stitcher, with no sidecar).
        return report;
    }
    if (sidecarPath == NULL) {
        return nil;
    }
    KSCrashSidecarReadResult result = read(sidecarPath);
    if (result == KSCrashSidecarReadFailure) {
        return nil;
    }
    if (result != KSCrashSidecarReadOK) {
        // nil is not free: it keeps the report from being finalized, holds it
        // back from the send for maxStitchAttempts reads, and on the
        // hang-recovery path the watchdog deletes a report whose finalization
        // fails. A sidecar no later read can make sense of is not worth that.
        return report;
    }
    NSMutableDictionary *edited = [report mutableCopy];
    edit(edited);
    return edited;
}

NSMutableDictionary *ksstitch_object(NSMutableDictionary *parent, NSString *key)
{
    id existing = parent[key];
    NSMutableDictionary *object =
        [existing isKindOfClass:[NSDictionary class]] ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    parent[key] = object;
    return object;
}

/** Whether the bytes carry an escaped NUL.
 *
 *  JSON can only express a NUL as a `\\u0000` escape, and the C codec the store
 *  decodes with builds NUL-terminated C strings, so a string carrying one keeps
 *  only its prefix, and two member names differing only past a NUL collapse
 *  into one. Foundation, which Swift readers of the same bytes use, keeps the
 *  whole thing. Neither reader can be talked out of its own string handling, so
 *  the value is refused by both rather than read differently.
 */
static bool containsEscapedNUL(const char *json, size_t length)
{
    for (size_t i = 0; i < length; i++) {
        if (json[i] != '\\') {
            continue;
        }
        size_t run = 0;
        while (i + run < length && json[i + run] == '\\') {
            run++;
        }
        // An even run is that many literal backslashes and escapes nothing; an
        // odd one ends in an escape, so the `u0000` after it is a real NUL.
        if ((run & 1) && i + run + 5 <= length && json[i + run] == 'u' && strncmp(json + i + run + 1, "0000", 4) == 0) {
            return true;
        }
        i += run - 1;
    }
    return false;
}

/** The value as the report should carry it, or nil when the whole value is
 *  refused.
 *
 *  Nulls are dropped here rather than by the decoder's ignore-null options,
 *  which drop a member before its name is recorded: a duplicate name whose
 *  first occurrence was null then escaped the first-wins rule, and the report
 *  kept a member a Foundation reader dropped. Foundation decodes the document
 *  whole and resolves nulls afterwards; this is the same order.
 *
 *  A non-finite number refuses the value instead of just that member. The C
 *  decoder turns an out-of-range token such as `1e999` into an infinity, and
 *  re-encoding writes `1e999` straight back into the report, which the strict
 *  reader on the other side then rejects whole. Foundation refuses those bytes
 *  outright.
 */
static id cleanedForReport(id value)
{
    if ([value isKindOfClass:[NSNumber class]]) {
        if (CFNumberIsFloatType((__bridge CFNumberRef)value) && !isfinite([value doubleValue])) {
            return nil;
        }
        return value;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *cleaned = [NSMutableArray arrayWithCapacity:[(NSArray *)value count]];
        for (id element in value) {
            if ([element isKindOfClass:[NSNull class]]) {
                continue;
            }
            id cleanedElement = cleanedForReport(element);
            if (cleanedElement == nil) {
                return nil;
            }
            [cleaned addObject:cleanedElement];
        }
        return cleaned;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *cleaned = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)value count]];
        for (NSString *name in value) {
            id member = [(NSDictionary *)value objectForKey:name];
            if ([member isKindOfClass:[NSNull class]]) {
                continue;
            }
            id cleanedMember = cleanedForReport(member);
            if (cleanedMember == nil) {
                return nil;
            }
            [cleaned setObject:cleanedMember forKey:name];
        }
        return cleaned;
    }
    return value;
}

id ksstitch_containerFromJSON(const char *json, size_t length, int startDepth)
{
    if (json == NULL || containsEscapedNUL(json, length)) {
        return nil;
    }
    // FailOnUnrepresentableString because the value is one whole: a Foundation
    // reader rejects the document, so dropping just the bad member would put a
    // value in the report that reader calls absent.
    NSData *data = [NSData dataWithBytesNoCopy:(void *)json length:length freeWhenDone:NO];
    id value = [KSJSONCodec decode:data
                           options:KSJSONDecodeOptionFailOnUnrepresentableString
                        startDepth:startDepth
                             error:nil];
    if (![value isKindOfClass:[NSArray class]] && ![value isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    return cleanedForReport(value);
}
