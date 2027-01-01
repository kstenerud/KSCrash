//
//  KSCrashReport.m
//
//  Created by Karl Stenerud on 2012-01-28.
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

#include "KSCrashReportC.h"

#include "KSBinaryImageCache.h"
#include "KSCPU.h"
#include "KSCrashC.h"
#include "KSCrashExceptionHandlingPlan+Private.h"
#include "KSCrashMonitorHelper.h"
#include "KSCrashMonitor_CPPException.h"
#include "KSCrashMonitor_Lifecycle.h"
#include "KSCrashMonitor_MachException.h"
#include "KSCrashMonitor_NSException.h"
#include "KSCrashMonitor_Resource.h"
#include "KSCrashMonitor_Signal.h"
#include "KSCrashMonitor_System.h"
#include "KSCrashMonitor_User.h"
#include "KSCrashMonitor_Watchdog.h"
#include "KSCrashMonitor_Zombie.h"
#include "KSCrashReportFields.h"
#include "KSCrashReportVersion.h"
#include "KSCrashReportWriter.h"
#include "KSCrashReportWriterCallbacks.h"
#include "KSDate.h"
#include "KSDynamicLinker.h"
#include "KSFileUtils.h"
#include "KSJSONCodec.h"
#include "KSMach.h"
#include "KSMemory.h"
#include "KSObjC.h"
#include "KSSignalInfo.h"
#include "KSSpinLock.h"
#include "KSStackCursor_Backtrace.h"
#include "KSStackCursor_MachineContext.h"
#include "KSString.h"
#include "KSSystemCapabilities.h"
#include "KSTaskRole.h"
#include "KSThread.h"
#include "KSThreadCache.h"
#include "Unwind/KSStackCursor_Unwind.h"

// #define KSLogger_LocalLevel TRACE
#include <errno.h>
#include <fcntl.h>
#include <mach/thread_info.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

#include "KSLogger.h"

// ============================================================================
#pragma mark - Constants -
// ============================================================================

/** Default number of objects, subobjects, and ivars to record from a memory loc */
#define kDefaultMemorySearchDepth 15

/** How far to search the stack (in pointer sized jumps) for notable data. */
#define kStackNotableSearchBackDistance 20
#define kStackNotableSearchForwardDistance 10

/** How much of the stack to dump (in pointer sized jumps). */
#define kStackContentsPushedDistance 20
#define kStackContentsPoppedDistance 10
#define kStackContentsTotalDistance (kStackContentsPushedDistance + kStackContentsPoppedDistance)

/** The minimum length for a valid string. */
#define kMinStringLength 4

// ============================================================================
#pragma mark - JSON Encoding -
// ============================================================================

#define getJsonContext(REPORT_WRITER) ((KSJSONEncodeContext *)((REPORT_WRITER)->context))

/** Used for writing hex string values. */
static const char g_hexNybbles[] = { '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F' };

// ============================================================================
#pragma mark - Runtime Config -
// ============================================================================

typedef struct {
    /** If YES, introspect memory contents during a crash.
     * Any Objective-C objects or C strings near the stack pointer or referenced by
     * cpu registers or exceptions will be recorded in the crash report, along with
     * their contents.
     */
    bool enabled;

    /** List of classes that should never be introspected.
     * Whenever a class in this list is encountered, only the class name will be recorded.
     */
    const char **restrictedClasses;
    int restrictedClassesCount;
} KSCrash_IntrospectionRules;

static KSCrash_IntrospectionRules g_introspectionRules = { 0 };
static KSCrashIsWritingReportCallback g_userSectionWriteCallback = NULL;
static bool g_compactBinaryImages = false;

// Tracks unique binary image addresses referenced by backtrace frames.
// Stack-allocated by the caller, passed through writeThreads → writeBacktrace,
// then consumed by writeBinaryImages for compact mode filtering.
// If the set overflows, writeBinaryImages falls back to writing all images
// so that symbolication is never broken by a missing image.
//
// 512 entries ≈ 4 KB of stack. Most apps load 300–500 dylibs total and a
// crash report typically references 10–30 unique images across all threads,
// so overflow should never happen in practice.
#define MAX_REFERENCED_IMAGES 512
typedef struct {
    uintptr_t addrs[MAX_REFERENCED_IMAGES];
    uint32_t count;
    bool overflowed;
} KSReferencedImageSet;

static bool referencedImageSet_contains(const KSReferencedImageSet *set, uintptr_t imageAddr)
{
    if (set == NULL) {
        return false;
    }
    for (uint32_t i = 0; i < set->count; i++) {
        if (set->addrs[i] == imageAddr) {
            return true;
        }
    }
    return false;
}

static void referencedImageSet_add(KSReferencedImageSet *set, uintptr_t imageAddr)
{
    if (set == NULL || imageAddr == 0 || set->overflowed) {
        return;
    }
    if (referencedImageSet_contains(set, imageAddr)) {
        return;
    }
    if (set->count < MAX_REFERENCED_IMAGES) {
        set->addrs[set->count] = imageAddr;
        set->count++;
    } else {
        set->overflowed = true;
    }
}

// ============================================================================
#pragma mark - Unwind Method Selection -
// ============================================================================

/** Maximum number of unwind methods. */
#define MAX_UNWIND_METHODS 3

/** Current unwind methods for report generation. */
static KSUnwindMethod g_unwindMethods[MAX_UNWIND_METHODS] = {
    KSUnwindMethod_CompactUnwind,
    KSUnwindMethod_Dwarf,
    KSUnwindMethod_FramePointer,
};

#pragma mark Callbacks

static void addBooleanElement(const KSCrashReportWriter *const writer, const char *const key, const bool value)
{
    ksjson_addBooleanElement(getJsonContext(writer), key, value);
}

static void addFloatingPointElement(const KSCrashReportWriter *const writer, const char *const key, const double value)
{
    // A report holds no nulls, and JSON has no non-finite numbers: NaN would be
    // written as the literal null and an infinity as 1e999, which the strict
    // reader on the other side rejects, stranding the whole report. Omitting is
    // the same answer the writer gives any value it does not have.
    if (!isfinite(value)) {
        return;
    }
    ksjson_addFloatingPointElement(getJsonContext(writer), key, value);
}

static void addFloatElement(const KSCrashReportWriter *const writer, const char *const key, const float value)
{
    if (!isfinite(value)) {
        return;
    }
    ksjson_addFloatElement(getJsonContext(writer), key, value);
}

static void addIntegerElement(const KSCrashReportWriter *const writer, const char *const key, const int64_t value)
{
    ksjson_addIntegerElement(getJsonContext(writer), key, value);
}

static void addUIntegerElement(const KSCrashReportWriter *const writer, const char *const key, const uint64_t value)
{
    ksjson_addUIntegerElement(getJsonContext(writer), key, value);
}

static void addStringElement(const KSCrashReportWriter *const writer, const char *const key, const char *const value)
{
    // A report holds no nulls: a value the producer does not have is omitted,
    // never written as null. See KSCrashReportWriter.h.
    if (value == NULL) {
        return;
    }
    ksjson_addStringElement(getJsonContext(writer), key, value, KSJSON_SIZE_AUTOMATIC);
}

static void addTextFileElement(const KSCrashReportWriter *const writer, const char *const key,
                               const char *const filePath)
{
    const int fd = open(filePath, O_RDONLY);
    if (fd < 0) {
        KSLOG_ERROR("Could not open file %s: %s", filePath, strerror(errno));
        return;
    }

    if (ksjson_beginStringElement(getJsonContext(writer), key) != KSJSON_OK) {
        KSLOG_ERROR("Could not start string element");
        goto done;
    }

    char buffer[512];
    int bytesRead;
    for (bytesRead = (int)read(fd, buffer, sizeof(buffer)); bytesRead > 0;
         bytesRead = (int)read(fd, buffer, sizeof(buffer))) {
        if (ksjson_appendStringElement(getJsonContext(writer), buffer, bytesRead) != KSJSON_OK) {
            KSLOG_ERROR("Could not append string element");
            goto done;
        }
    }

done:
    ksjson_endStringElement(getJsonContext(writer));
    close(fd);
}

static void addDataElement(const KSCrashReportWriter *const writer, const char *const key, const char *const value,
                           const int length)
{
    // A report holds no nulls: a value the producer does not have is omitted,
    // never written as null. See KSCrashReportWriter.h. The encoder walks this
    // pointer, so a NULL with a length would fault rather than write anything.
    if (value == NULL) {
        return;
    }
    ksjson_addDataElement(getJsonContext(writer), key, value, length);
}

static void beginDataElement(const KSCrashReportWriter *const writer, const char *const key)
{
    ksjson_beginDataElement(getJsonContext(writer), key);
}

static void appendDataElement(const KSCrashReportWriter *const writer, const char *const value, const int length)
{
    ksjson_appendDataElement(getJsonContext(writer), value, length);
}

static void endDataElement(const KSCrashReportWriter *const writer) { ksjson_endDataElement(getJsonContext(writer)); }

static void addUUIDElement(const KSCrashReportWriter *const writer, const char *const key,
                           const unsigned char *const value)
{
    // A report holds no nulls: a value the producer does not have is omitted,
    // never written as null. See KSCrashReportWriter.h.
    if (value != NULL) {
        char uuidBuffer[KSID_SIZE];
        const unsigned char *src = value;
        char *dst = uuidBuffer;
        for (int i = 0; i < 4; i++) {
            *dst++ = g_hexNybbles[(*src >> 4) & 15];
            *dst++ = g_hexNybbles[(*src++) & 15];
        }
        *dst++ = '-';
        for (int i = 0; i < 2; i++) {
            *dst++ = g_hexNybbles[(*src >> 4) & 15];
            *dst++ = g_hexNybbles[(*src++) & 15];
        }
        *dst++ = '-';
        for (int i = 0; i < 2; i++) {
            *dst++ = g_hexNybbles[(*src >> 4) & 15];
            *dst++ = g_hexNybbles[(*src++) & 15];
        }
        *dst++ = '-';
        for (int i = 0; i < 2; i++) {
            *dst++ = g_hexNybbles[(*src >> 4) & 15];
            *dst++ = g_hexNybbles[(*src++) & 15];
        }
        *dst++ = '-';
        for (int i = 0; i < 6; i++) {
            *dst++ = g_hexNybbles[(*src >> 4) & 15];
            *dst++ = g_hexNybbles[(*src++) & 15];
        }

        ksjson_addStringElement(getJsonContext(writer), key, uuidBuffer, (int)(dst - uuidBuffer));
    }
}

/** Stand in for a payload the codec refused.
 *
 * The codec rejects whole, writing nothing, so this error object becomes the element
 * rather than appearing beside a half-written one. It honors closeLastContainer so that
 * success and failure hand the caller back the same shape.
 *
 * @param source The rejected payload, or the path it came from, recorded verbatim.
 */
static void addJSONErrorElement(const KSCrashReportWriter *const writer, const char *const key, const int jsonResult,
                                const char *const source, bool closeLastContainer)
{
    char errorBuff[100];
    const char *errStr = ksjson_stringForError(jsonResult);
    size_t prefixLen = sizeof("Invalid JSON data: ") - 1;
    size_t errLen = strlen(errStr);
    size_t totalLen = prefixLen + errLen;
    if (totalLen >= sizeof(errorBuff)) {
        totalLen = sizeof(errorBuff) - 1;
        errLen = totalLen - prefixLen;
    }
    memcpy(errorBuff, "Invalid JSON data: ", prefixLen);
    memcpy(errorBuff + prefixLen, errStr, errLen);
    errorBuff[totalLen] = '\0';
    ksjson_beginObject(getJsonContext(writer), key);
    ksjson_addStringElement(getJsonContext(writer), KSCrashField_Error, errorBuff, KSJSON_SIZE_AUTOMATIC);
    ksjson_addStringElement(getJsonContext(writer), KSCrashField_JSONData, source, KSJSON_SIZE_AUTOMATIC);
    if (closeLastContainer) {
        ksjson_endContainer(getJsonContext(writer));
    }
}

static void addJSONElement(const KSCrashReportWriter *const writer, const char *const key,
                           const char *const jsonElement, bool closeLastContainer)
{
    int jsonResult =
        ksjson_addJSONElement(getJsonContext(writer), key, jsonElement, (int)strlen(jsonElement), closeLastContainer);
    if (jsonResult != KSJSON_OK) {
        addJSONErrorElement(writer, key, jsonResult, jsonElement, closeLastContainer);
    }
}

static void addJSONElementFromFile(const KSCrashReportWriter *const writer, const char *const key,
                                   const char *const filePath, bool closeLastContainer)
{
    int jsonResult = ksjson_addJSONFromFile(getJsonContext(writer), key, filePath, closeLastContainer);
    if (jsonResult != KSJSON_OK) {
        addJSONErrorElement(writer, key, jsonResult, filePath, closeLastContainer);
    }
}

static void beginObject(const KSCrashReportWriter *const writer, const char *const key)
{
    ksjson_beginObject(getJsonContext(writer), key);
}

static void beginArray(const KSCrashReportWriter *const writer, const char *const key)
{
    ksjson_beginArray(getJsonContext(writer), key);
}

static void endContainer(const KSCrashReportWriter *const writer) { ksjson_endContainer(getJsonContext(writer)); }

static void addTextLinesFromFile(const KSCrashReportWriter *const writer, const char *const key,
                                 const char *const filePath)
{
    char readBuffer[1024];
    KSBufferedReader reader;
    if (!ksfu_openBufferedReader(&reader, filePath, readBuffer, sizeof(readBuffer))) {
        return;
    }
    char buffer[1024];
    beginArray(writer, key);
    {
        for (;;) {
            int length = sizeof(buffer);
            ksfu_readBufferedReaderUntilChar(&reader, '\n', buffer, &length);
            if (length <= 0) {
                break;
            }
            buffer[length - 1] = '\0';
            ksjson_addStringElement(getJsonContext(writer), NULL, buffer, KSJSON_SIZE_AUTOMATIC);
        }
    }
    endContainer(writer);
    ksfu_closeBufferedReader(&reader);
}

static int addJSONData(const char *__restrict const data, const int length, void *__restrict userData)
{
    const KSCrashReportDestination *destination = (const KSCrashReportDestination *)userData;
    const bool success = destination->write(data, length, destination->context);
    return success ? KSJSON_OK : KSJSON_ERROR_CANNOT_ADD_DATA;
}

// ============================================================================
#pragma mark - Utility -
// ============================================================================

/** Check if a memory address points to a valid null terminated UTF-8 string.
 *
 * @param address The address to check.
 *
 * @return true if the address points to a string.
 */
static bool isValidString(const void *const address)
{
    if ((void *)address == NULL) {
        return false;
    }

    char buffer[500];
    if ((uintptr_t)address + sizeof(buffer) < (uintptr_t)address) {
        // Wrapped around the address range.
        return false;
    }
    if (!ksmem_copySafely(address, buffer, sizeof(buffer))) {
        return false;
    }
    return ksstring_isNullTerminatedUTF8String(buffer, kMinStringLength, sizeof(buffer));
}

/** Initialize a stack cursor using the currently selected unwind method.
 *
 * @param cursor The stack cursor to initialize.
 * @param maxDepth Maximum stack depth to walk.
 * @param machineContext The machine context to walk.
 */
static void initStackCursor(KSStackCursor *cursor, int maxDepth, const struct KSMachineContext *machineContext)
{
    kssc_initWithUnwindMethods(cursor, maxDepth, machineContext, g_unwindMethods, MAX_UNWIND_METHODS);
}

/** A symbolicate that always declines. A frame belonging to another task must not be
 *  symbolicated here: its address is looked up against whatever this process has mapped at
 *  that address, which names the wrong symbol. Such frames resolve against the report's binary
 *  images instead. A crash extension could symbolicate them through CrashReporterExtension's
 *  own symbolication, but symbolication belongs on the backend.
 */
static bool neverSymbolicate(__unused KSStackCursor *cursor) { return false; }

/** Get the backtrace for the specified machine context.
 *
 * This function will choose how to fetch the backtrace based on the crash and
 * machine context. For the crashed thread with the new unwinder, it uses the
 * pre-captured cursor. For other threads or legacy mode, it initializes a new cursor.
 *
 * @param crash The crash handler context.
 * @param machineContext The machine context.
 * @param cursor The stack cursor to fill.
 *
 * @return True if the cursor was filled.
 */
static bool getStackCursor(const KSCrash_MonitorContext *const crash,
                           const struct KSMachineContext *const machineContext, KSStackCursor *cursor)
{
    // For the crashed thread, always use pre-captured cursor if available.
    // This is critical for C++ exceptions, NSException, and other cases where
    // the stack cursor was captured at the actual crash/exception point,
    // but the machine context was captured later (registersAreValid = false).
    if (ksmc_getThreadFromContext(machineContext) == ksmc_getThreadFromContext(crash->offendingMachineContext) &&
        crash->stackCursor != NULL) {
        *cursor = *((KSStackCursor *)crash->stackCursor);
    } else {
        initStackCursor(cursor, KSSC_STACK_OVERFLOW_THRESHOLD, machineContext);
    }

    // Applies to whichever cursor we ended up with. A monitor-supplied cursor carries whatever
    // symbolicate it was built with, so gating this on the fall-through path alone would let a
    // remote subject's frames be symbolicated against this process's images, on the crashed
    // thread specifically.
    if (machineContext->task != mach_task_self()) {
        cursor->symbolicate = neverSymbolicate;
    }
    return true;
}

// ============================================================================
#pragma mark - Report Writing -
// ============================================================================

/** Write the contents of a memory location.
 * Also writes meta information about the data.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param address The memory address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeMemoryContents(const KSCrashReportWriter *const writer, const char *const key, const uintptr_t address,
                                int *limit);

/** Write a string to the report.
 * This will only print the first child of the array.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeNSStringContents(const KSCrashReportWriter *const writer, const char *const key,
                                  const uintptr_t objectAddress, __unused int *limit)
{
    const void *object = (const void *)objectAddress;
    char buffer[200];
    if (ksobjc_copyStringContents(object, buffer, sizeof(buffer)) &&
        ksstring_isValidUTF8String(buffer, sizeof(buffer))) {
        writer->addStringElement(writer, key, buffer);
    }
}

/** Write a URL to the report.
 * This will only print the first child of the array.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeURLContents(const KSCrashReportWriter *const writer, const char *const key,
                             const uintptr_t objectAddress, __unused int *limit)
{
    const void *object = (const void *)objectAddress;
    char buffer[200];
    if (ksobjc_copyStringContents(object, buffer, sizeof(buffer)) &&
        ksstring_isValidUTF8String(buffer, sizeof(buffer))) {
        writer->addStringElement(writer, key, buffer);
    }
}

/** Write a date to the report.
 * This will only print the first child of the array.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeDateContents(const KSCrashReportWriter *const writer, const char *const key,
                              const uintptr_t objectAddress, __unused int *limit)
{
    const void *object = (const void *)objectAddress;
    writer->addFloatingPointElement(writer, key, ksobjc_dateContents(object));
}

/** Write a number to the report.
 * This will only print the first child of the array.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeNumberContents(const KSCrashReportWriter *const writer, const char *const key,
                                const uintptr_t objectAddress, __unused int *limit)
{
    const void *object = (const void *)objectAddress;
    double value = ksobjc_numberAsFloat(object);
    // A float widened to a double and printed at DBL_DIG shows the widening's
    // noise rather than what the app stored: 0.2f comes out 0.200000002980232.
    if (ksobjc_numberIsFloat32(object)) {
        writer->addFloatElement(writer, key, (float)value);
    } else {
        writer->addFloatingPointElement(writer, key, value);
    }
}

/** Write an array to the report.
 * This will only print the first child of the array.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeArrayContents(const KSCrashReportWriter *const writer, const char *const key,
                               const uintptr_t objectAddress, int *limit)
{
    const void *object = (const void *)objectAddress;
    uintptr_t firstObject;
    if (ksobjc_arrayContents(object, &firstObject, 1) == 1) {
        writeMemoryContents(writer, key, firstObject, limit);
    }
}

/** Write out ivar information about an unknown object.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param objectAddress The object's address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeUnknownObjectContents(const KSCrashReportWriter *const writer, const char *const key,
                                       const uintptr_t objectAddress, int *limit)
{
    (*limit)--;
    const void *object = (const void *)objectAddress;
    KSObjCIvar ivars[10];
    int8_t s8;
    int16_t s16;
    int sInt;
    int32_t s32;
    int64_t s64;
    uint8_t u8;
    uint16_t u16;
    unsigned int uInt;
    uint32_t u32;
    uint64_t u64;
    float f32;
    double f64;
    bool b;
    void *pointer;

    writer->beginObject(writer, key);
    {
        if (ksobjc_isTaggedPointer(object)) {
            writer->addIntegerElement(writer, "tagged_payload", (int64_t)ksobjc_taggedPointerPayload(object));
        } else {
            const void *class = ksobjc_isaPointer(object);
            int ivarCount = ksobjc_ivarList(class, ivars, sizeof(ivars) / sizeof(*ivars));
            *limit -= ivarCount;
            for (int i = 0; i < ivarCount; i++) {
                KSObjCIvar *ivar = &ivars[i];
                switch (ivar->type[0]) {
                    case 'c':
                        ksobjc_ivarValue(object, ivar->index, &s8);
                        writer->addIntegerElement(writer, ivar->name, s8);
                        break;
                    case 'i':
                        ksobjc_ivarValue(object, ivar->index, &sInt);
                        writer->addIntegerElement(writer, ivar->name, sInt);
                        break;
                    case 's':
                        ksobjc_ivarValue(object, ivar->index, &s16);
                        writer->addIntegerElement(writer, ivar->name, s16);
                        break;
                    case 'l':
                        ksobjc_ivarValue(object, ivar->index, &s32);
                        writer->addIntegerElement(writer, ivar->name, s32);
                        break;
                    case 'q':
                        ksobjc_ivarValue(object, ivar->index, &s64);
                        writer->addIntegerElement(writer, ivar->name, s64);
                        break;
                    case 'C':
                        ksobjc_ivarValue(object, ivar->index, &u8);
                        writer->addUIntegerElement(writer, ivar->name, u8);
                        break;
                    case 'I':
                        ksobjc_ivarValue(object, ivar->index, &uInt);
                        writer->addUIntegerElement(writer, ivar->name, uInt);
                        break;
                    case 'S':
                        ksobjc_ivarValue(object, ivar->index, &u16);
                        writer->addUIntegerElement(writer, ivar->name, u16);
                        break;
                    case 'L':
                        ksobjc_ivarValue(object, ivar->index, &u32);
                        writer->addUIntegerElement(writer, ivar->name, u32);
                        break;
                    case 'Q':
                        ksobjc_ivarValue(object, ivar->index, &u64);
                        writer->addUIntegerElement(writer, ivar->name, u64);
                        break;
                    case 'f':
                        ksobjc_ivarValue(object, ivar->index, &f32);
                        // A float's digits are worth FLT_DIG; the rest of what
                        // a widening double print shows is the widening.
                        writer->addFloatElement(writer, ivar->name, f32);
                        break;
                    case 'd':
                        ksobjc_ivarValue(object, ivar->index, &f64);
                        writer->addFloatingPointElement(writer, ivar->name, f64);
                        break;
                    case 'B':
                        ksobjc_ivarValue(object, ivar->index, &b);
                        writer->addBooleanElement(writer, ivar->name, b);
                        break;
                    case '*':
                    case '@':
                    case '#':
                    case ':':
                        ksobjc_ivarValue(object, ivar->index, &pointer);
                        writeMemoryContents(writer, ivar->name, (uintptr_t)pointer, limit);
                        break;
                    default:
                        KSLOG_DEBUG("%s: Unknown ivar type [%s]", ivar->name, ivar->type);
                }
            }
        }
    }
    writer->endContainer(writer);
}

static bool isRestrictedClass(const char *name)
{
    if (g_introspectionRules.restrictedClasses != NULL) {
        for (int i = 0; i < g_introspectionRules.restrictedClassesCount; i++) {
            if (ksstring_safeStrcmp(name, g_introspectionRules.restrictedClasses[i]) == 0) {
                return true;
            }
        }
    }
    return false;
}

static void writeZombieIfPresent(const KSCrashReportWriter *const writer, const char *const key,
                                 const uintptr_t address)
{
#if KSCRASH_HAS_OBJC
    const void *object = (const void *)address;
    const char *zombieClassName = kszombie_className(object);
    if (zombieClassName != NULL) {
        writer->addStringElement(writer, key, zombieClassName);
    }
#endif
}

static bool writeObjCObject(const KSCrashReportWriter *const writer, const uintptr_t address, int *limit)
{
#if KSCRASH_HAS_OBJC
    const void *object = (const void *)address;
    switch (ksobjc_objectType(object)) {
        case KSObjCTypeClass:
            writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_Class);
            writer->addStringElement(writer, KSCrashField_Class, ksobjc_className(object));
            return true;
        case KSObjCTypeObject: {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_Object);
            const char *className = ksobjc_objectClassName(object);
            writer->addStringElement(writer, KSCrashField_Class, className);
            if (!isRestrictedClass(className)) {
                switch (ksobjc_objectClassType(object)) {
                    case KSObjCClassTypeString:
                        writeNSStringContents(writer, KSCrashField_Value, address, limit);
                        return true;
                    case KSObjCClassTypeURL:
                        writeURLContents(writer, KSCrashField_Value, address, limit);
                        return true;
                    case KSObjCClassTypeDate:
                        writeDateContents(writer, KSCrashField_Value, address, limit);
                        return true;
                    case KSObjCClassTypeArray:
                        if (*limit > 0) {
                            writeArrayContents(writer, KSCrashField_FirstObject, address, limit);
                        }
                        return true;
                    case KSObjCClassTypeNumber:
                        writeNumberContents(writer, KSCrashField_Value, address, limit);
                        return true;
                    case KSObjCClassTypeDictionary:
                    case KSObjCClassTypeException:
                        // TODO: Implement these.
                        if (*limit > 0) {
                            writeUnknownObjectContents(writer, KSCrashField_Ivars, address, limit);
                        }
                        return true;
                    case KSObjCClassTypeUnknown:
                        if (*limit > 0) {
                            writeUnknownObjectContents(writer, KSCrashField_Ivars, address, limit);
                        }
                        return true;
                    default:
                        break;
                }
            }
            // type and class are already written, so the record is complete:
            // a restricted (or unhandled) object must not fall through to the
            // raw-memory fallback, which would add a second "type" key and
            // could write the object's memory as a string value.
            return true;
        }
        case KSObjCTypeBlock:
            writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_Block);
            const char *className = ksobjc_objectClassName(object);
            writer->addStringElement(writer, KSCrashField_Class, className);
            return true;
        case KSObjCTypeUnknown:
            break;
        default:
            return false;
    }
#endif

    return false;
}

/** Write the contents of a memory location.
 * Also writes meta information about the data.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param address The memory address.
 *
 * @param limit How many more subreferenced objects to write, if any.
 */
static void writeMemoryContents(const KSCrashReportWriter *const writer, const char *const key, const uintptr_t address,
                                int *limit)
{
    (*limit)--;
    const void *object = (const void *)address;
    writer->beginObject(writer, key);
    {
        writer->addUIntegerElement(writer, KSCrashField_Address, address);
        writeZombieIfPresent(writer, KSCrashField_LastDeallocObject, address);
        if (!writeObjCObject(writer, address, limit)) {
            if (object == NULL) {
                writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_NullPointer);
            } else if (isValidString(object)) {
                writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_String);
                writer->addStringElement(writer, KSCrashField_Value, (const char *)object);
            } else {
                writer->addStringElement(writer, KSCrashField_Type, KSCrashMemType_Unknown);
            }
        }
    }
    writer->endContainer(writer);
}

static bool isValidPointer(const uintptr_t address)
{
    if (address == (uintptr_t)NULL) {
        return false;
    }

#if KSCRASH_HAS_OBJC
    if (ksobjc_isTaggedPointer((const void *)address)) {
        if (!ksobjc_isValidTaggedPointer((const void *)address)) {
            return false;
        }
    }
#endif

    return true;
}

static bool isNotableAddress(const uintptr_t address)
{
    if (!isValidPointer(address)) {
        return false;
    }

    const void *object = (const void *)address;

#if KSCRASH_HAS_OBJC
    if (kszombie_className(object) != NULL) {
        return true;
    }

    if (ksobjc_objectType(object) != KSObjCTypeUnknown) {
        return true;
    }
#endif

    if (isValidString(object)) {
        return true;
    }

    return false;
}

/** Write the contents of a memory location only if it contains notable data.
 * Also writes meta information about the data.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param address The memory address.
 */
static void writeMemoryContentsIfNotable(const KSCrashReportWriter *const writer, const char *const key,
                                         const uintptr_t address)
{
    if (isNotableAddress(address)) {
        int limit = kDefaultMemorySearchDepth;
        writeMemoryContents(writer, key, address, &limit);
    }
}

// Referenced-object introspection dereferences local memory (ObjC objects, C strings), so it
// must be skipped for a remote (corpse) context, same as notable addresses.
static bool isLocalMemoryContext(const KSCrash_MonitorContext *const crash)
{
    return crash->offendingMachineContext == NULL || crash->offendingMachineContext->task == mach_task_self();
}

/** Look for a hex value in a string and try to write whatever it references.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param string The string to search.
 */
static void writeAddressReferencedByString(const KSCrashReportWriter *const writer, const char *const key,
                                           const char *string)
{
    uint64_t address = 0;
    if (string == NULL || !ksstring_extractHexValue(string, (int)strlen(string), &address)) {
        return;
    }

    int limit = kDefaultMemorySearchDepth;
    writeMemoryContents(writer, key, (uintptr_t)address, &limit);
}

#pragma mark Backtrace

/** Write a backtrace to the report.
 *
 * @param writer The writer to write the backtrace to.
 *
 * @param key The object key, if needed.
 *
 * @param stackCursor The stack cursor to read from.
 */
static void writeBacktrace(const KSCrashReportWriter *const writer, const char *const key, KSStackCursor *stackCursor,
                           KSReferencedImageSet *referencedImages)
{
    writer->beginObject(writer, key);
    {
        writer->beginArray(writer, KSCrashField_Contents);
        {
            while (stackCursor->advanceCursor(stackCursor)) {
                writer->beginObject(writer, NULL);
                {
                    if (stackCursor->symbolicate(stackCursor)) {
                        if (stackCursor->stackEntry.imageName != NULL) {
                            writer->addStringElement(writer, KSCrashField_ObjectName,
                                                     ksfu_lastPathEntry(stackCursor->stackEntry.imageName));
                        }
                        uintptr_t imageAddr = stackCursor->stackEntry.imageAddress;
                        writer->addUIntegerElement(writer, KSCrashField_ObjectAddr, imageAddr);
                        referencedImageSet_add(referencedImages, imageAddr);
                        uint8_t uuid[16];
                        if (ksbic_copyUUIDForHeader((const struct mach_header *)imageAddr, uuid)) {
                            writer->addUUIDElement(writer, KSCrashField_ObjectUUID, uuid);
                        }
                        if (stackCursor->stackEntry.symbolName != NULL) {
                            writer->addStringElement(writer, KSCrashField_SymbolName,
                                                     stackCursor->stackEntry.symbolName);
                        }
                        writer->addUIntegerElement(writer, KSCrashField_SymbolAddr,
                                                   stackCursor->stackEntry.symbolAddress);
                    }
                    writer->addUIntegerElement(writer, KSCrashField_InstructionAddr, stackCursor->stackEntry.address);
                }
                writer->endContainer(writer);
            }
        }
        writer->endContainer(writer);
        writer->addIntegerElement(writer, KSCrashField_Skipped, 0);
    }
    writer->endContainer(writer);
}

#pragma mark Stack

/** Write a dump of the stack contents to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param machineContext The context to retrieve the stack from.
 *
 * @param stackOverflow Whether the walk reached the stack-overflow threshold.
 */
static void writeStackContents(const KSCrashReportWriter *const writer, const char *const key,
                               const struct KSMachineContext *const machineContext, const bool stackOverflow)
{
    uintptr_t sp = kscpu_stackPointer(machineContext);
    if ((void *)sp == NULL) {
        return;
    }

    uintptr_t lowAddress =
        sp + (uintptr_t)(kStackContentsPushedDistance * (int)sizeof(sp) * kscpu_stackGrowDirection() * -1);
    uintptr_t highAddress =
        sp + (uintptr_t)(kStackContentsPoppedDistance * (int)sizeof(sp) * kscpu_stackGrowDirection());
    if (highAddress < lowAddress) {
        uintptr_t tmp = lowAddress;
        lowAddress = highAddress;
        highAddress = tmp;
    }
    writer->beginObject(writer, key);
    {
        writer->addStringElement(writer, KSCrashField_GrowDirection, kscpu_stackGrowDirection() > 0 ? "+" : "-");
        writer->addUIntegerElement(writer, KSCrashField_DumpStart, lowAddress);
        writer->addUIntegerElement(writer, KSCrashField_DumpEnd, highAddress);
        writer->addUIntegerElement(writer, KSCrashField_StackPtr, sp);
        writer->addBooleanElement(writer, KSCrashField_Overflow, stackOverflow);
        uint8_t stackBuffer[kStackContentsTotalDistance * sizeof(sp)];
        int copyLength = (int)(highAddress - lowAddress);
        if (ksmem_copySafelyFromTask(machineContext->task, (void *)lowAddress, stackBuffer, copyLength)) {
            writer->addDataElement(writer, KSCrashField_Contents, (void *)stackBuffer, copyLength);
        } else {
            writer->addStringElement(writer, KSCrashField_Error, "Stack contents not accessible");
        }
    }
    writer->endContainer(writer);
}

/** Write any notable addresses near the stack pointer (above and below).
 *
 * @param writer The writer.
 *
 * @param machineContext The context to retrieve the stack from.
 *
 * @param backDistance The distance towards the beginning of the stack to check.
 *
 * @param forwardDistance The distance past the end of the stack to check.
 */
static void writeNotableStackContents(const KSCrashReportWriter *const writer,
                                      const struct KSMachineContext *const machineContext, const int backDistance,
                                      const int forwardDistance)
{
    uintptr_t sp = kscpu_stackPointer(machineContext);
    if ((void *)sp == NULL) {
        return;
    }

    uintptr_t lowAddress = sp + (uintptr_t)(backDistance * (int)sizeof(sp) * kscpu_stackGrowDirection() * -1);
    uintptr_t highAddress = sp + (uintptr_t)(forwardDistance * (int)sizeof(sp) * kscpu_stackGrowDirection());
    if (highAddress < lowAddress) {
        uintptr_t tmp = lowAddress;
        lowAddress = highAddress;
        highAddress = tmp;
    }
    uintptr_t contentsAsPointer;
    char nameBuffer[40];
    for (uintptr_t address = lowAddress; address < highAddress; address += sizeof(address)) {
        if (ksmem_copySafelyFromTask(machineContext->task, (void *)address, &contentsAsPointer,
                                     sizeof(contentsAsPointer))) {
            memcpy(nameBuffer, "stack@0x", 8);
            ksstring_uint64ToHex((uint64_t)address, nameBuffer + 8, sizeof(nameBuffer) - 8, 1, false);
            writeMemoryContentsIfNotable(writer, nameBuffer, contentsAsPointer);
        }
    }
}

#pragma mark Registers

static const char *fallbackRegisterName(char *buf, size_t bufSize, int reg)
{
    if (bufSize < 2) {
        return "";
    }
    buf[0] = 'r';
    ksstring_intToDecimal(reg, buf + 1, bufSize - 1);
    return buf;
}

/** Write the contents of all regular registers to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param machineContext The context to retrieve the registers from.
 */
static void writeBasicRegisters(const KSCrashReportWriter *const writer, const char *const key,
                                const struct KSMachineContext *const machineContext)
{
    char registerNameBuff[30];
    const char *registerName;
    writer->beginObject(writer, key);
    {
        const int numRegisters = kscpu_numRegisters();
        for (int reg = 0; reg < numRegisters; reg++) {
            registerName = kscpu_registerName(reg);
            if (registerName == NULL) {
                registerName = fallbackRegisterName(registerNameBuff, sizeof(registerNameBuff), reg);
            }
            writer->addUIntegerElement(writer, registerName, kscpu_registerValue(machineContext, reg));
        }
    }
    writer->endContainer(writer);
}

/** Write the contents of all exception registers to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param machineContext The context to retrieve the registers from.
 */
static void writeExceptionRegisters(const KSCrashReportWriter *const writer, const char *const key,
                                    const struct KSMachineContext *const machineContext)
{
    char registerNameBuff[30];
    const char *registerName;
    writer->beginObject(writer, key);
    {
        const int numRegisters = kscpu_numExceptionRegisters();
        for (int reg = 0; reg < numRegisters; reg++) {
            registerName = kscpu_exceptionRegisterName(reg);
            if (registerName == NULL) {
                registerName = fallbackRegisterName(registerNameBuff, sizeof(registerNameBuff), reg);
            }
            writer->addUIntegerElement(writer, registerName, kscpu_exceptionRegisterValue(machineContext, reg));
        }
    }
    writer->endContainer(writer);
}

/** Write all applicable registers.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param machineContext The context to retrieve the registers from.
 */
static void writeRegisters(const KSCrashReportWriter *const writer, const char *const key,
                           const struct KSMachineContext *const machineContext)
{
    writer->beginObject(writer, key);
    {
        writeBasicRegisters(writer, KSCrashField_Basic, machineContext);
        if (ksmc_hasValidExceptionRegisters(machineContext)) {
            writeExceptionRegisters(writer, KSCrashField_Exception, machineContext);
        }
    }
    writer->endContainer(writer);
}

/** Write any notable addresses contained in the CPU registers.
 *
 * @param writer The writer.
 *
 * @param machineContext The context to retrieve the registers from.
 */
static void writeNotableRegisters(const KSCrashReportWriter *const writer,
                                  const struct KSMachineContext *const machineContext)
{
    char registerNameBuff[30];
    const char *registerName;
    const int numRegisters = kscpu_numRegisters();
    for (int reg = 0; reg < numRegisters; reg++) {
        registerName = kscpu_registerName(reg);
        if (registerName == NULL) {
            registerName = fallbackRegisterName(registerNameBuff, sizeof(registerNameBuff), reg);
        }
        writeMemoryContentsIfNotable(writer, registerName, (uintptr_t)kscpu_registerValue(machineContext, reg));
    }
}

#pragma mark Thread-specific

/** Write any notable addresses in the stack or registers to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param machineContext The context to retrieve the registers from.
 */
static void writeNotableAddresses(const KSCrashReportWriter *const writer, const char *const key,
                                  const struct KSMachineContext *const machineContext)
{
    writer->beginObject(writer, key);
    {
        writeNotableRegisters(writer, machineContext);
        writeNotableStackContents(writer, machineContext, kStackNotableSearchBackDistance,
                                  kStackNotableSearchForwardDistance);
    }
    writer->endContainer(writer);
}

/** Write information about a thread to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param crash The crash handler context.
 *
 * @param machineContext The context whose thread to write about.
 *
 * @param threadIndex The index of the thread.
 *
 * @param shouldWriteNotableAddresses If true, write any notable addresses found.
 *
 * @param threadState The state code of the thread.
 */
static void writeThread(const KSCrashReportWriter *const writer, const char *const key,
                        const KSCrash_MonitorContext *const crash, const struct KSMachineContext *const machineContext,
                        const int threadIndex, const bool shouldWriteNotableAddresses, const int threadState,
                        KSReferencedImageSet *referencedImages)
{
    bool isCrashedThread = ksmc_isCrashedContext(machineContext);
    KSThread thread = ksmc_getThreadFromContext(machineContext);
    KSLOG_DEBUG("Writing thread %x (index %d). is crashed: %d", thread, threadIndex, isCrashedThread);

    KSStackCursor stackCursor;
    bool hasBacktrace = getStackCursor(crash, machineContext, &stackCursor);
    const char *state = ksthread_state_name(threadState);

    writer->beginObject(writer, key);
    {
        if (hasBacktrace) {
            writeBacktrace(writer, KSCrashField_Backtrace, &stackCursor, referencedImages);
        }
        if (ksmc_canHaveCPUState(machineContext)) {
            writeRegisters(writer, KSCrashField_Registers, machineContext);
        }
        writer->addIntegerElement(writer, KSCrashField_Index, threadIndex);
        if (machineContext->task == mach_task_self()) {
            const char *name = kstc_getThreadName(thread);
            if (name != NULL) {
                writer->addStringElement(writer, KSCrashField_Name, name);
            }
            name = kstc_getQueueName(thread);
            if (name != NULL) {
                writer->addStringElement(writer, KSCrashField_DispatchQueue, name);
            }
        } else {
            // A remote (corpse) thread: the cache only knows this process's threads, but the
            // kernel names any thread port we hold. No queue name; that would take a
            // cross-task walk of libdispatch structures.
            char nameBuffer[MAXTHREADNAMESIZE];
            if (ksthread_getThreadNameFromKernel(thread, nameBuffer, sizeof(nameBuffer))) {
                writer->addStringElement(writer, KSCrashField_Name, nameBuffer);
            }
        }
        if (state != NULL) {
            writer->addStringElement(writer, KSCrashField_State, state);
        }
        writer->addBooleanElement(writer, KSCrashField_Crashed, isCrashedThread);
        // The context carries the task-guarded answer (a remote thread's port name is allocated
        // in this process's IPC space and can collide with ksthread_self()), so ask it rather
        // than comparing port names here.
        writer->addBooleanElement(writer, KSCrashField_CurrentThread, machineContext->isCurrentThread);
        if (isCrashedThread) {
            writeStackContents(writer, KSCrashField_Stack, machineContext, stackCursor.state.stackOverflow);
            // Notable-address introspection (ObjC objects, zombies, C strings) dereferences
            // local memory. For a remote (corpse) context it would read this process's own
            // memory at the target's addresses, so skip it entirely.
            if (shouldWriteNotableAddresses && machineContext->task == mach_task_self()) {
                writeNotableAddresses(writer, KSCrashField_NotableAddresses, machineContext);
            }
        }
    }
    writer->endContainer(writer);
}

/** Write information about all threads to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param crash The crash handler context.
 */
static void writeThreads(const KSCrashReportWriter *const writer, const char *const key,
                         const KSCrash_MonitorContext *const crash, bool writeNotableAddresses,
                         KSReferencedImageSet *referencedImages)
{
    const struct KSMachineContext *const context = crash->offendingMachineContext;

    // Some custom monitors may not have an offending context.
    if (!context) {
        return;
    }

    KSThread offendingThread = ksmc_getThreadFromContext(context);
    int threadCount = ksmc_getThreadCount(context);
    KSMachineContext machineContext = { 0 };
    bool shouldRecordAllThreads = crash->requirements.shouldRecordAllThreads;

    // Fetch info for all threads.
    writer->beginArray(writer, key);
    {
        KSLOG_DEBUG("Writing %d of %d threads.", shouldRecordAllThreads ? threadCount : 1, threadCount);
        for (int i = 0; i < threadCount; i++) {
            KSThread thread = ksmc_getThreadAtIndex(context, i);
            int threadRunState = ksthread_getThreadState(thread);
            if (thread == offendingThread) {
                writeThread(writer, NULL, crash, context, i, writeNotableAddresses, threadRunState, referencedImages);
            } else if (shouldRecordAllThreads) {
                // Born in the crashed thread's task and image set, so sibling threads unwind
                // the subject task rather than this one.
                ksmc_getContextForSiblingThread(thread, context, &machineContext);
                writeThread(writer, NULL, crash, &machineContext, i, writeNotableAddresses, threadRunState,
                            referencedImages);
            }
        }
    }
    writer->endContainer(writer);
}

#pragma mark Global Report Data

/** Write information about a binary image to the report.
 *
 * @param writer The writer.
 *
 * @param image The image to write.
 */
static void writeBinaryImage(const KSCrashReportWriter *const writer, const KSBinaryImage *const image)
{
    writer->beginObject(writer, NULL);
    {
        writer->addUIntegerElement(writer, KSCrashField_ImageAddress, image->address);
        writer->addUIntegerElement(writer, KSCrashField_ImageVmAddress, image->vmAddress);
        writer->addUIntegerElement(writer, KSCrashField_ImageSize, image->size);
        writer->addStringElement(writer, KSCrashField_Name, image->name);
        writer->addUUIDElement(writer, KSCrashField_UUID, image->uuid);
        writer->addIntegerElement(writer, KSCrashField_CPUType, image->cpuType);
        writer->addIntegerElement(writer, KSCrashField_CPUSubType, image->cpuSubType);
        writer->addUIntegerElement(writer, KSCrashField_ImageMajorVersion, image->majorVersion);
        writer->addUIntegerElement(writer, KSCrashField_ImageMinorVersion, image->minorVersion);
        writer->addUIntegerElement(writer, KSCrashField_ImageRevisionVersion, image->revisionVersion);
        if (image->crashInfoMessage != NULL) {
            writer->addStringElement(writer, KSCrashField_ImageCrashInfoMessage, image->crashInfoMessage);
        }
        if (image->crashInfoMessage2 != NULL) {
            writer->addStringElement(writer, KSCrashField_ImageCrashInfoMessage2, image->crashInfoMessage2);
        }
        if (image->crashInfoBacktrace != NULL) {
            writer->addStringElement(writer, KSCrashField_ImageCrashInfoBacktrace, image->crashInfoBacktrace);
        }
        if (image->crashInfoSignature != NULL) {
            writer->addStringElement(writer, KSCrashField_ImageCrashInfoSignature, image->crashInfoSignature);
        }
    }
    writer->endContainer(writer);
}

/** Write a dyld that the image list may leave out.
 *
 * @param writer The writer.
 *
 * @param header The dyld to write. NULL writes nothing.
 *
 * @param path Its file path.
 *
 * @param referencedImages In compact mode, the images that a backtrace frame is in. It is written
 *                         only if it is one of them. NULL writes it regardless.
 */
static void writeUnlistedDyld(const KSCrashReportWriter *const writer, const struct mach_header *header,
                              const char *path, const KSReferencedImageSet *referencedImages)
{
    if (header == NULL) {
        return;
    }
    if (referencedImages != NULL && !referencedImages->overflowed &&
        !referencedImageSet_contains(referencedImages, (uintptr_t)header)) {
        return;
    }
    KSBinaryImage image = { 0 };
    if (ksdl_binaryImageForHeader(header, path, &image)) {
        writeBinaryImage(writer, &image);
    }
}

/** Write information about all images to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 */
static void writeBinaryImages(const KSCrashReportWriter *const writer, const char *const key,
                              const KSCrash_MonitorContext *const crash, const KSReferencedImageSet *referencedImages)
{
    if (crash->providedBinaryImages != NULL) {
        // The caller handed us the subject task's image list; this process's own images say
        // nothing about the subject. Compact mode's referenced-image
        // filter must NOT apply here: remote frames never symbolicate, so the set stays empty
        // (and would hold this process's image bases, not the subject's), and filtering would
        // write an empty binary_images section for a report whose frames can only resolve
        // against this list.
        writer->beginArray(writer, key);
        for (int i = 0; i < crash->providedBinaryImageCount; i++) {
            writeBinaryImage(writer, &crash->providedBinaryImages[i]);
        }
        writer->endContainer(writer);
        return;
    }

    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);

    const struct mach_header *dyldHeader = ksbic_getDyldHeader();
    const struct mach_header *simulatorDyldHeader = ksbic_getSimulatorDyldHeader();
    bool dyldAlreadyWritten = false;
    bool simulatorDyldAlreadyWritten = false;

    writer->beginArray(writer, key);
    {
        for (uint32_t iImg = 0; iImg < count; iImg++) {
            ks_dyld_image_info info = images[iImg];
            // In compact mode, skip images not referenced by any backtrace frame.
            // This avoids calling ksdl_binaryImageForHeader (which walks all Mach-O
            // load commands + getsectiondata for crash_info) on the ~95% of images
            // that aren't relevant. The trade-off is that images with crash_info but
            // no backtrace reference are omitted, but in practice the crashing image
            // is almost always referenced by the backtrace.
            if (referencedImages != NULL && !referencedImages->overflowed &&
                !referencedImageSet_contains(referencedImages, (uintptr_t)info.imageLoadAddress)) {
                continue;
            }
            bool isDyld = (info.imageLoadAddress == dyldHeader);
            if (isDyld) {
                dyldAlreadyWritten = true;
            }
            if (info.imageLoadAddress == simulatorDyldHeader) {
                simulatorDyldAlreadyWritten = true;
            }
            const char *imagePath = isDyld && info.imageFilePath == NULL ? ksbic_getDyldPath() : info.imageFilePath;
            KSBinaryImage image = { 0 };
            if (!ksdl_binaryImageForHeader(info.imageLoadAddress, imagePath, &image)) {
                continue;
            }
            writeBinaryImage(writer, &image);
        }

        // dyld is not in the infoArray today, but guard against future OS versions that might
        // include it. Whether the simulator's dyld is in it depends on the host's macOS.
        if (!dyldAlreadyWritten) {
            writeUnlistedDyld(writer, dyldHeader, ksbic_getDyldPath(), referencedImages);
        }
        if (!simulatorDyldAlreadyWritten) {
            writeUnlistedDyld(writer, simulatorDyldHeader, ksbic_getSimulatorDyldPath(), referencedImages);
        }
    }
    writer->endContainer(writer);
}

/** The id a report carries as its monitor id: its writer's, for a report written through the
 * report call, otherwise the id of the monitor that raised the event.
 *
 * @param crash The event.
 *
 * @return The id.
 */
static inline const char *reportMonitorId(const KSCrash_MonitorContext *const crash)
{
    return crash->reportWriterId != NULL ? crash->reportWriterId : crash->monitorId;
}

/** Whether `crash` came from the monitor with this id. The id is compared, and no monitor's table
 *  is reached for: a report can come from a monitor this platform, or this install, does not have.
 */
static inline bool isCrashOfMonitor(const KSCrash_MonitorContext *const crash, const char *monitorId)
{
    return ksstring_safeStrcmp(crash->monitorId, monitorId) == 0;
}

/** Write information about the error leading to the crash to the report.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param crash The crash handler context.
 */
static void writeError(const KSCrashReportWriter *const writer, const char *const key,
                       const KSCrash_MonitorContext *const crash)
{
    writer->beginObject(writer, key);
    {
#if KSCRASH_HOST_APPLE
        writer->beginObject(writer, KSCrashField_Mach);
        {
            const char *machExceptionName = ksmach_exceptionName(crash->mach.type);
            const char *machCodeName = crash->mach.code == 0 ? NULL : ksmach_kernelReturnCodeName(crash->mach.code);
            writer->addUIntegerElement(writer, KSCrashField_Exception, (unsigned)crash->mach.type);
            if (machExceptionName != NULL) {
                writer->addStringElement(writer, KSCrashField_ExceptionName, machExceptionName);
            }
            writer->addUIntegerElement(writer, KSCrashField_Code, (uint64_t)crash->mach.code);
            if (machCodeName != NULL) {
                writer->addStringElement(writer, KSCrashField_CodeName, machCodeName);
            }
            writer->addUIntegerElement(writer, KSCrashField_Subcode, (uint64_t)crash->mach.subcode);
        }
        writer->endContainer(writer);
#endif
        writer->beginObject(writer, KSCrashField_Signal);
        {
            // Default: a mach-shaped producer (the Mach monitor sets it itself, a corpse
            // capture may not) only needs type/code; no signal is ever 0, so 0 means unset.
            int signum = crash->signal.signum;
            if (signum == 0 && crash->mach.type != 0) {
                signum = ksmach_signalForMachException(crash->mach.type, crash->mach.code);
            }
            const char *sigName = kssignal_signalName(signum);
            const char *sigCodeName = kssignal_signalCodeName(signum, crash->signal.sigcode);
            writer->addUIntegerElement(writer, KSCrashField_Signal, (unsigned)signum);
            if (sigName != NULL) {
                writer->addStringElement(writer, KSCrashField_Name, sigName);
            }
            writer->addUIntegerElement(writer, KSCrashField_Code, (unsigned)crash->signal.sigcode);
            if (sigCodeName != NULL) {
                writer->addStringElement(writer, KSCrashField_CodeName, sigCodeName);
            }
        }
        writer->endContainer(writer);

        writer->addUIntegerElement(writer, KSCrashField_Address, crash->faultAddress);
        if (crash->crashReason != NULL) {
            writer->addStringElement(writer, KSCrashField_Reason, crash->crashReason);
        }

        // Write the exit reason if it's available
        if (crash->exitReason.code != 0) {
            writer->beginObject(writer, KSCrashField_ExitReason);
            {
                writer->addUIntegerElement(writer, KSCrashField_Code, crash->exitReason.code);
            }
            writer->endContainer(writer);
        }

        if (crash->reportWriterId != NULL) {
            // Written through the report call: its writer completes the report and no monitor
            // raised it, so it gets its type and no monitor's section.
            writer->addStringElement(
                writer, KSCrashField_Type,
                crash->errorTypeOverride != NULL ? crash->errorTypeOverride : crash->reportWriterId);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_Watchdog)) {
            // Hang details (timestamps, roles, transition states) come from
            // the run sidecar stitch. The type may be changed to "hang" by
            // the stitch if the hang recovers.
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_Mach);
        }

        else if (isCrashOfMonitor(crash, KSCrashMonitorID_NSException)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_NSException);
            writer->beginObject(writer, KSCrashField_NSException);
            {
                writer->addStringElement(writer, KSCrashField_Name, crash->NSException.name);
                writer->addStringElement(writer, KSCrashField_UserInfo, crash->NSException.userInfo);
                if (isLocalMemoryContext(crash)) {
                    writeAddressReferencedByString(writer, KSCrashField_ReferencedObject, crash->crashReason);
                }
            }
            writer->endContainer(writer);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_MachException)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_Mach);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_Signal)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_Signal);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_CPPException)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_CPPException);
            writer->beginObject(writer, KSCrashField_CPPException);
            {
                writer->addStringElement(writer, KSCrashField_Name, crash->CPPException.name);
            }
            writer->endContainer(writer);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_User)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_User);
            writer->beginObject(writer, KSCrashField_UserReported);
            {
                writer->addStringElement(writer, KSCrashField_Name, crash->userException.name);
                if (crash->userException.language != NULL) {
                    writer->addStringElement(writer, KSCrashField_Language, crash->userException.language);
                }
                if (crash->userException.lineOfCode != NULL) {
                    writer->addStringElement(writer, KSCrashField_LineOfCode, crash->userException.lineOfCode);
                }
                if (crash->userException.customStackTrace != NULL) {
                    writer->addJSONElement(writer, KSCrashField_Backtrace, crash->userException.customStackTrace, true);
                }
            }
            writer->endContainer(writer);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_Resource)) {
            writer->addStringElement(writer, KSCrashField_Type, KSCrashExcType_Mach);
        } else if (isCrashOfMonitor(crash, KSCrashMonitorID_System) ||
                   isCrashOfMonitor(crash, KSCrashMonitorID_Lifecycle) ||
                   isCrashOfMonitor(crash, KSCrashMonitorID_Zombie)) {
            KSLOG_ERROR("Crash monitor type %s shouldn't be able to cause events!", crash->monitorId);
        } else {
            // We now support custom monitors.
            writer->addStringElement(writer, KSCrashField_Type,
                                     crash->errorTypeOverride != NULL ? crash->errorTypeOverride : crash->monitorId);
            const KSCrashMonitorAPI *api = kscm_getMonitor(crash->monitorId);
            if (api && api->writeInReportSection) {
                if (strncmp(crash->monitorId, KSCrashField_Corpse, KSCRASH_MONITOR_ID_MAX_LENGTH) == 0) {
                    // The corpse monitor's section is a private scratch dump: the final-pass
                    // stitch consumes it into the report root and deletes it, so it lives at
                    // its own key rather than in the public custom-monitor namespace.
                    writer->beginObject(writer, KSCrashField_Corpse);
                    {
                        api->writeInReportSection(crash, writer, api->context);
                    }
                    writer->endContainer(writer);
                } else {
                    writer->beginObject(writer, KSCrashField_MonitorData);
                    {
                        writer->beginObject(writer, crash->monitorId);
                        {
                            api->writeInReportSection(crash, writer, api->context);
                        }
                        writer->endContainer(writer);
                    }
                    writer->endContainer(writer);
                }
            }
        }
        writer->addBooleanElement(writer, KSCrashField_IsFatal, crash->requirements.isFatal);
        if (crash->requirements.isFatal) {
            writer->addBooleanElement(writer, KSCrashField_IsCleanExit, crash->requirements.isCleanExit);
        }
    }
    writer->endContainer(writer);
}

/** Write information about this process.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 */
static void writeProcessState(const KSCrashReportWriter *const writer, const char *const key,
                              const KSCrash_MonitorContext *const monitorContext)
{
    writer->beginObject(writer, key);
    {
        if (monitorContext->ZombieException.address != 0) {
            writer->beginObject(writer, KSCrashField_LastDeallocedNSException);
            {
                writer->addUIntegerElement(writer, KSCrashField_Address, monitorContext->ZombieException.address);
                writer->addStringElement(writer, KSCrashField_Name, monitorContext->ZombieException.name);
                writer->addStringElement(writer, KSCrashField_Reason, monitorContext->ZombieException.reason);
                if (isLocalMemoryContext(monitorContext)) {
                    writeAddressReferencedByString(writer, KSCrashField_ReferencedObject,
                                                   monitorContext->ZombieException.reason);
                }
            }
            writer->endContainer(writer);
        }
    }
    writer->endContainer(writer);
}

/** Write basic report information.
 *
 * @param writer The writer.
 *
 * @param key The object key, if needed.
 *
 * @param type The report type.
 *
 * @param reportID The report ID.
 */
static void writeReportInfo(const KSCrashReportWriter *const writer, const char *const key, const char *const type,
                            const char *const reportID, const char *const processName, const char *const monitorId)
{
    writer->beginObject(writer, key);
    {
        writer->addStringElement(writer, KSCrashField_Version, KSCRASH_REPORT_VERSION);
        writer->addStringElement(writer, KSCrashField_ID, reportID);
        writer->addStringElement(writer, KSCrashField_ProcessName, processName);
        writer->addUIntegerElement(writer, KSCrashField_Timestamp, ksdate_microseconds());
        writer->addStringElement(writer, KSCrashField_Type, type);
        // A corpse the extension could not stamp has no run id; the key is
        // absent then, since an empty id is not one and the report model
        // refuses it, which would strand the report unsent.
        const char *runID = kscrash_getRunID();
        if (runID != NULL && runID[0] != '\0') {
            writer->addStringElement(writer, KSCrashField_RunID, runID);
        }
        if (monitorId != NULL) {
            writer->addStringElement(writer, KSCrashField_MonitorId, monitorId);
        }
    }
    writer->endContainer(writer);
}

static void writeRecrash(const KSCrashReportWriter *const writer, const char *const key, const char *crashReportPath)
{
    writer->addJSONFileElement(writer, key, crashReportPath, true);
}

#pragma mark Setup

/** Prepare a report writer for use.
 *
 * @param writer The writer to prepare.
 *
 * @param context JSON writer contextual information.
 */
static void prepareReportWriter(KSCrashReportWriter *const writer, KSJSONEncodeContext *const context)
{
    writer->addBooleanElement = addBooleanElement;
    writer->addFloatingPointElement = addFloatingPointElement;
    writer->addFloatElement = addFloatElement;
    writer->addIntegerElement = addIntegerElement;
    writer->addUIntegerElement = addUIntegerElement;
    writer->addStringElement = addStringElement;
    writer->addTextFileElement = addTextFileElement;
    writer->addTextFileLinesElement = addTextLinesFromFile;
    writer->addJSONFileElement = addJSONElementFromFile;
    writer->addDataElement = addDataElement;
    writer->beginDataElement = beginDataElement;
    writer->appendDataElement = appendDataElement;
    writer->endDataElement = endDataElement;
    writer->addUUIDElement = addUUIDElement;
    writer->addJSONElement = addJSONElement;
    writer->beginObject = beginObject;
    writer->beginArray = beginArray;
    writer->endContainer = endContainer;
    writer->context = context;
}

// ============================================================================
#pragma mark - Main API -
// ============================================================================

void kscrashreport_writeRecrashReport(const KSCrash_MonitorContext *const monitorContext, const char *const path,
                                      const char *const reportID)
{
    KSCrashReportFile file = { .path = path };
    KSCrashReportDestination destination = kscrd_fileDestination(&file);
    static char tempPath[KSFU_MAX_PATH_LENGTH];
    strlcpy(tempPath, path, sizeof(tempPath) - 10);
    strlcpy(tempPath + strlen(tempPath) - 5, ".old", 5);
    KSLOG_INFO("Writing recrash report to %s", path);

    if (rename(path, tempPath) < 0) {
        KSLOG_ERROR("Could not rename %s to %s: %s", path, tempPath, strerror(errno));
    }
    if (!destination.open(destination.context)) {
        return;
    }

    kstc_freeze();

    KSJSONEncodeContext jsonContext;
    jsonContext.userData = &destination;
    KSCrashReportWriter concreteWriter;
    KSCrashReportWriter *writer = &concreteWriter;
    prepareReportWriter(writer, &jsonContext);

    ksjson_beginEncode(getJsonContext(writer), false, addJSONData, &destination);

    writer->beginObject(writer, KSCrashField_Report);
    {
        writeRecrash(writer, KSCrashField_RecrashReport, tempPath);
        destination.flush(destination.context);
        if (remove(tempPath) < 0) {
            KSLOG_ERROR("Could not remove %s: %s", tempPath, strerror(errno));
        }
        writeReportInfo(writer, KSCrashField_Report, KSCrashReportType_Minimal, reportID, monitorContext->processName,
                        reportMonitorId(monitorContext));
        destination.flush(destination.context);

        writer->beginObject(writer, KSCrashField_Crash);
        {
            writeError(writer, KSCrashField_Error, monitorContext);
            destination.flush(destination.context);
            // An event that is not about a thread of this process (a profile, a report on
            // another process) has no machine context, and so no crashed thread to write.
            if (monitorContext->offendingMachineContext != NULL) {
                KSThread thread = ksmc_getThreadFromContext(monitorContext->offendingMachineContext);
                int threadIndex = ksmc_indexOfThread(monitorContext->offendingMachineContext, thread);
                int threadRunState = ksthread_getThreadState(thread);
                writeThread(writer, KSCrashField_CrashedThread, monitorContext, monitorContext->offendingMachineContext,
                            threadIndex, false, threadRunState, NULL);
                destination.flush(destination.context);
            }
        }
        writer->endContainer(writer);

        if (g_userSectionWriteCallback != NULL) {
            writer->beginObject(writer, KSCrashField_User);
            destination.flush(destination.context);
            KSCrash_ExceptionHandlingPlan plan = ksexc_monitorContextToPlan(monitorContext);
            g_userSectionWriteCallback(&plan, writer);
            writer->endContainer(writer);
        }
    }
    writer->endContainer(writer);

    ksjson_endEncode(getJsonContext(writer));
    destination.close(destination.context);
    kstc_unfreeze();
}

/** Write system info that is still populated at crash time by other monitors.
 *  System monitor fields (device, OS, bundle, CPU, memory, etc.) are now in
 *  the mmap'd run sidecar and stitched into the report on next launch.
 *  App memory is also stitched from the Resource sidecar.
 */
static void writeSystemInfo(const KSCrashReportWriter *const writer, const char *const key,
                            __unused const KSCrash_MonitorContext *const monitorContext)
{
    writer->beginObject(writer, key);
    writer->endContainer(writer);
}

static void writeLastExceptionBacktrace(const KSCrashReportWriter *const writer, const char *const key,
                                        const KSCrash_MonitorContext *const crash,
                                        KSReferencedImageSet *referencedImages)
{
    if (crash->exceptionStackCursor == NULL) {
        return;
    }
    // Peek at the first frame to avoid writing an empty backtrace key.
    KSStackCursor peekCursor = *((KSStackCursor *)crash->exceptionStackCursor);
    if (!peekCursor.advanceCursor(&peekCursor)) {
        return;
    }
    KSStackCursor cursor = *((KSStackCursor *)crash->exceptionStackCursor);
    writeBacktrace(writer, key, &cursor, referencedImages);
}

static void writeDebugInfo(const KSCrashReportWriter *const writer, const char *const key,
                           const KSCrash_MonitorContext *const monitorContext)
{
    writer->beginObject(writer, key);
    {
        if (monitorContext->consoleLogPath != NULL) {
            addTextLinesFromFile(writer, KSCrashField_ConsoleLog, monitorContext->consoleLogPath);
        }
    }
    writer->endContainer(writer);
}

static void writeStandardReport(KSCrash_MonitorContext *const monitorContext,
                                const KSCrashReportDestination *const destination);

KSCrashReportWriteStatus kscrashreport_writeStandardReport(KSCrash_MonitorContext *const monitorContext,
                                                           const char *const path)
{
    KSLOG_INFO("Writing crash report to %s", path);
    KSCrashReportFile file = { .path = path };
    KSCrashReportDestination destination = kscrd_fileDestination(&file);
    return kscrashreport_writeStandardReportTo(monitorContext, &destination);
}

KSCrashReportWriteStatus kscrashreport_writeStandardReportTo(KSCrash_MonitorContext *const monitorContext,
                                                             const KSCrashReportDestination *const destination)
{
    if (!destination->open(destination->context)) {
        return KSCrashReportWriteStatusNotCreated;
    }
    writeStandardReport(monitorContext, destination);
    return KSCrashReportWriteStatusOK;
}

KSCrashReportWriteStatus kscrashreport_writeIdentityReportTo(const char *const reportID, const char *const monitorID,
                                                             const char *const errorType,
                                                             const KSCrashReportDestination *const destination)
{
    if (!destination->open(destination->context)) {
        return KSCrashReportWriteStatusNotCreated;
    }

    KSJSONEncodeContext jsonContext;
    jsonContext.userData = (void *)destination;
    KSCrashReportWriter concreteWriter;
    KSCrashReportWriter *writer = &concreteWriter;
    prepareReportWriter(writer, &jsonContext);

    ksjson_beginEncode(getJsonContext(writer), false, addJSONData, (void *)destination);

    writer->beginObject(writer, KSCrashField_Report);
    {
        // No process name: nothing here says the report is about this process, and a report
        // that is gets its name from the System stitch.
        writeReportInfo(writer, KSCrashField_Report, KSCrashReportType_Standard, reportID, NULL, monitorID);
        writer->beginObject(writer, KSCrashField_Crash);
        {
            writer->beginObject(writer, KSCrashField_Error);
            {
                writer->addStringElement(writer, KSCrashField_Type, errorType);
            }
            writer->endContainer(writer);
        }
        writer->endContainer(writer);
    }
    writer->endContainer(writer);

    ksjson_endEncode(getJsonContext(writer));
    destination->close(destination->context);
    return KSCrashReportWriteStatusOK;
}

/** Writes a standard report to an open destination, and closes it. */
static void writeStandardReport(KSCrash_MonitorContext *const monitorContext,
                                const KSCrashReportDestination *const destination)
{
    kstc_freeze();

    KSJSONEncodeContext jsonContext;
    jsonContext.userData = (void *)destination;
    KSCrashReportWriter concreteWriter;
    KSCrashReportWriter *writer = &concreteWriter;
    prepareReportWriter(writer, &jsonContext);

    ksjson_beginEncode(getJsonContext(writer), false, addJSONData, (void *)destination);

    writer->beginObject(writer, KSCrashField_Report);
    {
        writeReportInfo(writer, KSCrashField_Report, KSCrashReportType_Standard, monitorContext->eventID,
                        monitorContext->processName, reportMonitorId(monitorContext));
        destination->flush(destination->context);

        // Only collect referenced image addresses when compact mode needs them.
        // The set is stack-allocated and the per-frame dedup scan is skipped entirely
        // when the pointer is NULL, avoiding extra work in the crash handler path.
        KSReferencedImageSet referencedImageStorage = { .count = 0 };
        KSReferencedImageSet *referencedImages = g_compactBinaryImages ? &referencedImageStorage : NULL;

        if (!monitorContext->omitBinaryImages && !g_compactBinaryImages) {
            writeBinaryImages(writer, KSCrashField_BinaryImages, monitorContext, NULL);
            destination->flush(destination->context);
        }

        writeProcessState(writer, KSCrashField_ProcessState, monitorContext);
        destination->flush(destination->context);

        writeSystemInfo(writer, KSCrashField_System, monitorContext);
        destination->flush(destination->context);

        writer->beginObject(writer, KSCrashField_Crash);
        {
            writeError(writer, KSCrashField_Error, monitorContext);
            destination->flush(destination->context);
            writeThreads(writer, KSCrashField_Threads, monitorContext, g_introspectionRules.enabled, referencedImages);
            destination->flush(destination->context);
            writeLastExceptionBacktrace(writer, KSCrashField_LastExceptionBacktrace, monitorContext, referencedImages);
            destination->flush(destination->context);
            if (monitorContext->suspendedThreadsCount > 0) {
                // Special case: If we only needed to suspend the environment to record the threads, then we can
                // safely resume now. This gives any remaining callbacks more freedom.
                monitorContext->requirements.asyncSafetyBecauseThreadsSuspended = false;
                if (!kscexc_requiresAsyncSafety(monitorContext->requirements)) {
                    ksmc_resumeEnvironment(&monitorContext->suspendedThreads, &monitorContext->suspendedThreadsCount);
                }
            }
        }
        writer->endContainer(writer);

        if (!monitorContext->omitBinaryImages && g_compactBinaryImages) {
            writeBinaryImages(writer, KSCrashField_BinaryImages, monitorContext, referencedImages);
            destination->flush(destination->context);
        }

        // The user section is the crash-time callback's to fill; the per-key
        // user info is stitched in at delivery.
        writer->beginObject(writer, KSCrashField_User);
        if (g_userSectionWriteCallback != NULL) {
            destination->flush(destination->context);
            KSCrash_ExceptionHandlingPlan plan = ksexc_monitorContextToPlan(monitorContext);
            g_userSectionWriteCallback(&plan, writer);
        }
        writer->endContainer(writer);
        destination->flush(destination->context);

        writeDebugInfo(writer, KSCrashField_Debug, monitorContext);
    }
    writer->endContainer(writer);

    ksjson_endEncode(getJsonContext(writer));
    destination->close(destination->context);
    kstc_unfreeze();
}

void kscrashreport_setIntrospectMemory(bool shouldIntrospectMemory)
{
    g_introspectionRules.enabled = shouldIntrospectMemory;
}

void kscrashreport_setDoNotIntrospectClasses(const char **doNotIntrospectClasses, int length)
{
    const char **oldClasses = g_introspectionRules.restrictedClasses;
    int oldClassesLength = g_introspectionRules.restrictedClassesCount;
    const char **newClasses = NULL;
    int newClassesLength = 0;

    if (doNotIntrospectClasses != NULL && length > 0) {
        newClassesLength = length;
        newClasses = malloc(sizeof(*newClasses) * (unsigned)newClassesLength);
        if (newClasses == NULL) {
            KSLOG_ERROR("Could not allocate memory");
            return;
        }

        for (int i = 0; i < newClassesLength; i++) {
            newClasses[i] = strdup(doNotIntrospectClasses[i]);
        }
    }

    g_introspectionRules.restrictedClasses = newClasses;
    g_introspectionRules.restrictedClassesCount = newClassesLength;

    if (oldClasses != NULL) {
        for (int i = 0; i < oldClassesLength; i++) {
            free((void *)oldClasses[i]);
        }
        free(oldClasses);
    }
}

void kscrashreport_setIsWritingReportCallback(const KSCrashIsWritingReportCallback isWritingReportCallback)
{
    KSLOG_TRACE("Set isWritingReportCallback to %p", isWritingReportCallback);
    g_userSectionWriteCallback = isWritingReportCallback;
}

void kscrashreport_setCompactBinaryImages(bool enabled) { g_compactBinaryImages = enabled; }
