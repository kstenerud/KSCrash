//
//  KSBinaryImageCache_Tests.m
//
//  Created by Gleb Linnik on 2025-04-20.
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

#import <TargetConditionals.h>
#import <XCTest/XCTest.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/dyld_images.h>
#import <mach-o/loader.h>
#import <mach/mach.h>

#import "KSBinaryImageCache.h"
#import "KSDynamicLinker.h"

// Test state for image callback tests
static const struct mach_header *g_lastCallbackHeader = NULL;
static intptr_t g_lastCallbackSlide = 0;
static int g_callbackCount = 0;

static void testImageAddedCallback(const struct mach_header *mh, intptr_t vmaddr_slide)
{
    g_lastCallbackHeader = mh;
    g_lastCallbackSlide = vmaddr_slide;
    g_callbackCount++;
}

@interface KSBinaryImageCache_Tests : XCTestCase
@end

@implementation KSBinaryImageCache_Tests

- (void)setUp
{
    [super setUp];

    // Reset callback test state
    g_lastCallbackHeader = NULL;
    g_lastCallbackSlide = 0;
    g_callbackCount = 0;

    // Unregister any callback before reset
    ksbic_registerForImageAdded(NULL);

    extern void ksbic_resetCache(void);
    ksbic_resetCache();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ksbic_init();
#pragma clang diagnostic pop
}

- (void)tearDown
{
    // Unregister any callback
    ksbic_registerForImageAdded(NULL);
    [super tearDown];
}

- (void)testImageCount
{
    // The counts can often be off by a few since `dyld_image_count`
    // doesn't contain removed images.

    uint32_t cachedCount = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&cachedCount);
    (void)images;
    uint32_t actualCount = _dyld_image_count();

    XCTAssertGreaterThan(cachedCount, 0, @"There should be at least some images loaded");
    XCTAssertGreaterThanOrEqual(cachedCount, actualCount, @"Cached count should be at least 100%% of actual count");
}

- (void)testImageHeader
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);

    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 5); i++) {
        const struct mach_header *cachedHeader = images[i].imageLoadAddress;

        XCTAssertNotEqual(cachedHeader, NULL, @"Should get valid cached header for image %@", @(i));
        uint32_t magic = cachedHeader->magic;
        XCTAssertTrue(magic == MH_MAGIC || magic == MH_MAGIC_64 || magic == MH_CIGAM || magic == MH_CIGAM_64,
                      @"Header should have a valid Mach-O magic number for image %@", @(i));
    }
}

- (void)testImageName
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 5); i++) {
        const char *cachedName = images[i].imageFilePath;

        XCTAssertNotEqual(cachedName, NULL, @"Should get valid cached name for image %@", @(i));
        XCTAssertGreaterThan(strlen(cachedName), 0, @"Image name should not be empty for image %@", @(i));
    }
}

- (void)testImageVMAddrSlide
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 5); i++) {
        KSBinaryImage buffer = { 0 };
        ksdl_binaryImageForHeader(images[i].imageLoadAddress, images[i].imageFilePath, &buffer);
        uintptr_t cachedSlide = buffer.vmAddressSlide;

        XCTAssertTrue(cachedSlide < UINTPTR_MAX / 2, @"Slide should be a reasonable value for image %@", @(i));

        // find the actual one from dyld
        intptr_t actualSlide = INTPTR_MAX;
        for (uint32_t d = 0; d < _dyld_image_count(); d++) {
            const struct mach_header *dyldHeader = _dyld_get_image_header(d);
            if (dyldHeader == images[i].imageLoadAddress) {
                actualSlide = _dyld_get_image_vmaddr_slide(d);
                break;
                ;
            }
        }

        if (actualSlide == INTPTR_MAX) {
            // not found, not an error.
            // It's possible that _dyld
            // doesn't have this image cached.
            continue;
        }

        XCTAssertEqual(cachedSlide, (uintptr_t)actualSlide, @"Cached slide should match actual slide for image %@",
                       @(i));
    }
}

- (void)testCachedImagesHaveConsistentData
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 10); i++) {
        const struct mach_header *header = images[i].imageLoadAddress;
        const char *name = images[i].imageFilePath;

        KSBinaryImage buffer = { 0 };
        ksdl_binaryImageForHeader(images[i].imageLoadAddress, images[i].imageFilePath, &buffer);

        uintptr_t slide = buffer.vmAddressSlide;
        (void)slide;

        XCTAssertNotEqual(header, NULL, @"Should have valid header for image %@", @(i));
        XCTAssertNotEqual(name, NULL, @"Should have valid name for image %@", @(i));

        uint32_t magic = header->magic;
        XCTAssertTrue(magic == MH_MAGIC || magic == MH_MAGIC_64 || magic == MH_CIGAM || magic == MH_CIGAM_64,
                      @"Header should have a valid Mach-O magic number for image %@", @(i));
        XCTAssertGreaterThan(strlen(name), 0, @"Image name should not be empty for image %@", @(i));
    }
}

#pragma mark - ksbic_findImageForAddress Tests

- (void)testFindImageForAddress_HeaderAddress
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 5); i++) {
        const struct mach_header *expectedHeader = images[i].imageLoadAddress;
        uintptr_t address = (uintptr_t)expectedHeader;

        uintptr_t slide = 0;
        const char *name = NULL;
        const struct mach_header *foundHeader = ksbic_findImageForAddress(address, &slide, &name);

        XCTAssertEqual(foundHeader, expectedHeader, @"Should find correct header for image %@", @(i));
        XCTAssertNotEqual(name, NULL, @"Should return image name for image %@", @(i));
    }
}

- (void)testFindImageForAddress_SlideMatchesDyld
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 5); i++) {
        const struct mach_header *expectedHeader = images[i].imageLoadAddress;
        uintptr_t address = (uintptr_t)expectedHeader;

        uintptr_t slide = 0;
        const struct mach_header *foundHeader = ksbic_findImageForAddress(address, &slide, NULL);
        XCTAssertNotEqual(foundHeader, NULL, @"Should find image for address");

        // Find the actual slide from dyld
        intptr_t actualSlide = INTPTR_MAX;
        for (uint32_t d = 0; d < _dyld_image_count(); d++) {
            const struct mach_header *dyldHeader = _dyld_get_image_header(d);
            if (dyldHeader == expectedHeader) {
                actualSlide = _dyld_get_image_vmaddr_slide(d);
                break;
            }
        }

        if (actualSlide != INTPTR_MAX) {
            XCTAssertEqual(slide, (uintptr_t)actualSlide, @"Slide should match dyld for image %@", @(i));
        }
    }
}

- (void)testFindImageForAddress_InvalidAddress
{
    // Address 0 should not be in any image
    uintptr_t slide = 0;
    const char *name = NULL;
    const struct mach_header *header = ksbic_findImageForAddress(0, &slide, &name);

    XCTAssertEqual(header, NULL, @"Should return NULL for invalid address");
}

- (void)testFindImageForAddress_RepeatedLookupsCached
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    const struct mach_header *expectedHeader = images[0].imageLoadAddress;
    uintptr_t address = (uintptr_t)expectedHeader;

    // First lookup (populates cache)
    uintptr_t slide1 = 0;
    const char *name1 = NULL;
    const struct mach_header *header1 = ksbic_findImageForAddress(address, &slide1, &name1);

    // Second lookup (should hit cache)
    uintptr_t slide2 = 0;
    const char *name2 = NULL;
    const struct mach_header *header2 = ksbic_findImageForAddress(address, &slide2, &name2);

    XCTAssertEqual(header1, header2, @"Repeated lookups should return same header");
    XCTAssertEqual(slide1, slide2, @"Repeated lookups should return same slide");
    XCTAssertEqual(name1, name2, @"Repeated lookups should return same name");
}

- (void)testFindImageForAddress_AddressWithinImage
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    // Get the first image header
    const struct mach_header *expectedHeader = images[0].imageLoadAddress;

    // Try an address slightly after the header (still within the image)
    uintptr_t address = (uintptr_t)expectedHeader + 0x100;

    uintptr_t slide = 0;
    const char *name = NULL;
    const struct mach_header *foundHeader = ksbic_findImageForAddress(address, &slide, &name);

    XCTAssertEqual(foundHeader, expectedHeader, @"Should find correct image for address within image");
}

- (void)testFindImageForAddress_NearEndOfImage
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    // Get image info to find the size
    const struct mach_header *expectedHeader = images[0].imageLoadAddress;
    KSBinaryImage imageInfo = { 0 };
    bool success = ksdl_binaryImageForHeader(expectedHeader, images[0].imageFilePath, &imageInfo);
    XCTAssertTrue(success, @"Should get binary image info");
    XCTAssertGreaterThan(imageInfo.size, 0, @"Image should have non-zero size");

    // Try an address near the end of the image (but still within bounds)
    // Use address + size - small offset to stay within the image
    uintptr_t addressNearEnd = (uintptr_t)expectedHeader + imageInfo.size - 0x100;

    uintptr_t slide = 0;
    const char *name = NULL;
    const struct mach_header *foundHeader = ksbic_findImageForAddress(addressNearEnd, &slide, &name);

    XCTAssertEqual(foundHeader, expectedHeader, @"Should find correct image for address near end of image");
}

- (void)testFindImageForAddress_JustPastEndOfImage
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    // Get image info to find the size
    const struct mach_header *expectedHeader = images[0].imageLoadAddress;
    KSBinaryImage imageInfo = { 0 };
    bool success = ksdl_binaryImageForHeader(expectedHeader, images[0].imageFilePath, &imageInfo);
    XCTAssertTrue(success, @"Should get binary image info");

    // Try an address just past the end of the TEXT segment
    // This may or may not find the same image depending on other segments
    uintptr_t addressPastText = (uintptr_t)expectedHeader + imageInfo.size + 0x1000;

    uintptr_t slide = 0;
    const char *name = NULL;
    const struct mach_header *foundHeader = ksbic_findImageForAddress(addressPastText, &slide, &name);

    // This address might be in another segment of the same image, or in a different image, or NULL
    // The key is that we don't crash and return a valid result
    // (foundHeader may or may not equal expectedHeader depending on image layout)
    (void)foundHeader;  // Just verify no crash
}

#pragma mark - ksbic_getImageDetailsForAddress Tests

- (void)testGetImageDetailsForAddress_ReturnsSegmentBase
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    const struct mach_header *expectedHeader = images[0].imageLoadAddress;
    uintptr_t address = (uintptr_t)expectedHeader;

    uintptr_t slide = 0;
    uintptr_t segmentBase = 0;
    const char *name = NULL;
    const struct mach_header *foundHeader = ksbic_getImageDetailsForAddress(address, &slide, &segmentBase, &name);

    XCTAssertEqual(foundHeader, expectedHeader, @"Should find correct header");
    XCTAssertNotEqual(name, NULL, @"Should return image name");
    // Segment base should be non-zero for valid images with __LINKEDIT
    // (though we don't strictly require it as some images might not have it)
}

- (void)testGetImageDetailsForAddress_MatchesFindImageForAddress
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    const struct mach_header *expectedHeader = images[0].imageLoadAddress;
    uintptr_t address = (uintptr_t)expectedHeader;

    // Call the simple function
    uintptr_t slide1 = 0;
    const char *name1 = NULL;
    const struct mach_header *header1 = ksbic_findImageForAddress(address, &slide1, &name1);

    // Call the detailed function
    uintptr_t slide2 = 0;
    uintptr_t segmentBase = 0;
    const char *name2 = NULL;
    const struct mach_header *header2 = ksbic_getImageDetailsForAddress(address, &slide2, &segmentBase, &name2);

    // Results should match
    XCTAssertEqual(header1, header2, @"Both functions should return same header");
    XCTAssertEqual(slide1, slide2, @"Both functions should return same slide");
    XCTAssertEqual(name1, name2, @"Both functions should return same name");
}

- (void)testGetImageDetailsForAddress_InvalidAddress
{
    uintptr_t slide = 0;
    uintptr_t segmentBase = 0;
    const char *name = NULL;
    const struct mach_header *header = ksbic_getImageDetailsForAddress(0, &slide, &segmentBase, &name);

    XCTAssertEqual(header, NULL, @"Should return NULL for invalid address");
}

#pragma mark - Regression Tests

/// Regression test: Verify that __PAGEZERO is not included in image address bounds.
/// The main executable's __PAGEZERO segment has vmaddr=0 and vmsize=4GB, but filesize=0.
/// If included in bounds calculation, addresses below the actual image start would
/// incorrectly match the main executable.
- (void)testFindImageForAddress_DoesNotIncludePageZero
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    // Get the main executable (typically first image)
    const struct mach_header *mainHeader = images[0].imageLoadAddress;
    uintptr_t headerAddress = (uintptr_t)mainHeader;

    // The ASLR slide is typically the difference between the loaded address and
    // the __TEXT segment's vmaddr (which is typically 0x100000000 on 64-bit)
    // If __PAGEZERO is incorrectly included, addresses starting from the slide
    // value (around 0x100000000 or so) would match the main executable.

    // Test an address that's significantly below the header but above zero.
    // This address should NOT match any image.
    // We use headerAddress - 0x10000 which is definitely before the image start.
    uintptr_t addressBeforeImage = headerAddress - 0x10000;

    // This address should not find the main executable
    uintptr_t slide = 0;
    const char *name = NULL;
    const struct mach_header *foundHeader = ksbic_findImageForAddress(addressBeforeImage, &slide, &name);

    // The address before the image should either:
    // - Return NULL (not in any image), or
    // - Return a DIFFERENT image (if another image happens to be there)
    // It should NOT return the main executable
    XCTAssertTrue(foundHeader != mainHeader,
                  @"Address 0x%lx before main image should not match main executable at 0x%lx. "
                  @"This may indicate __PAGEZERO is incorrectly included in bounds.",
                  (unsigned long)addressBeforeImage, (unsigned long)headerAddress);
}

/// Regression test: Verify that image address ranges are reasonable sizes.
/// With __PAGEZERO incorrectly included, the range would be ~4GB.
/// Without it, the range should be much smaller (typically < 100MB for most binaries).
- (void)testImageAddressRangesAreReasonable
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    for (uint32_t i = 0; i < MIN(count, 10); i++) {
        const struct mach_header *header = images[i].imageLoadAddress;
        uintptr_t headerAddress = (uintptr_t)header;

        // Look up an address within the image
        uintptr_t slide = 0;
        const char *name = NULL;
        const struct mach_header *foundHeader = ksbic_findImageForAddress(headerAddress, &slide, &name);

        if (foundHeader == NULL) {
            continue;
        }

        // Get image size info
        KSBinaryImage imageInfo = { 0 };
        bool success = ksdl_binaryImageForHeader(foundHeader, name, &imageInfo);
        if (!success) {
            continue;
        }

        // The image size should be reasonable (less than 1GB for normal binaries)
        // If __PAGEZERO is incorrectly included, size would be ~4GB
        uint64_t reasonableMaxSize = 1ULL * 1024 * 1024 * 1024;  // 1GB
        XCTAssertLessThan(imageInfo.size, reasonableMaxSize,
                          @"Image %@ size should be < 1GB, got %llu bytes. "
                          @"This may indicate __PAGEZERO is incorrectly included.",
                          @(i), (unsigned long long)imageInfo.size);
    }
}

#pragma mark - ksbic_registerForImageAdded Tests

- (void)testRegisterForImageAdded_RegisterAndUnregister
{
    // Should not crash when registering
    ksbic_registerForImageAdded(testImageAddedCallback);

    // Should not crash when unregistering
    ksbic_registerForImageAdded(NULL);
}

- (void)testRegisterForImageAdded_CallbackCalledOnDlopen
{
    // Register our callback
    ksbic_registerForImageAdded(testImageAddedCallback);

    int initialCount = g_callbackCount;

    // Load a system library that's likely not already loaded
    // libz is commonly available and small
    void *handle = dlopen("/usr/lib/libz.dylib", RTLD_NOW);

    if (handle != NULL) {
        // If the library was loaded (not already in memory), we should have received a callback
        // Note: if the library was already loaded, we won't get a callback
        // So we just verify no crash and the callback count >= initial
        XCTAssertGreaterThanOrEqual(g_callbackCount, initialCount, @"Callback count should not decrease");

        if (g_callbackCount > initialCount) {
            // We got a callback - verify the parameters are valid
            XCTAssertNotEqual(g_lastCallbackHeader, NULL, @"Callback should receive valid header");

            uint32_t magic = g_lastCallbackHeader->magic;
            XCTAssertTrue(magic == MH_MAGIC || magic == MH_MAGIC_64 || magic == MH_CIGAM || magic == MH_CIGAM_64,
                          @"Callback header should have valid Mach-O magic");
        }

        dlclose(handle);
    }

    ksbic_registerForImageAdded(NULL);
}

- (void)testRegisterForImageAdded_NullCallbackDoesNotCrash
{
    // Register NULL callback
    ksbic_registerForImageAdded(NULL);

    // Load a library - should not crash even with NULL callback
    void *handle = dlopen("/usr/lib/libz.dylib", RTLD_NOW);
    if (handle != NULL) {
        dlclose(handle);
    }

    // Test passes if we get here without crashing
}

- (void)testRegisterForImageAdded_ReplaceCallback
{
    // Register first callback
    ksbic_registerForImageAdded(testImageAddedCallback);

    // Replace with NULL
    ksbic_registerForImageAdded(NULL);

    int countAfterUnregister = g_callbackCount;

    // Load a library
    void *handle = dlopen("/usr/lib/libbz2.dylib", RTLD_NOW);
    if (handle != NULL) {
        dlclose(handle);
    }

    // Callback count should not have changed since we unregistered
    XCTAssertEqual(g_callbackCount, countAfterUnregister, @"Callback should not be called after unregistering");
}

#pragma mark - ksbic_getUnwindInfoForAddress Tests

- (void)testGetUnwindInfoForAddress_ValidAddress
{
    // Use our own function address - we know it's in a valid image
    uintptr_t address = (uintptr_t)&ksbic_getUnwindInfoForAddress;

    KSBinaryImageUnwindInfo unwindInfo = { 0 };
    bool found = ksbic_getUnwindInfoForAddress(address, &unwindInfo);

    XCTAssertTrue(found, @"Should find unwind info for valid code address");
    XCTAssertNotEqual(unwindInfo.header, NULL, @"Unwind info should have valid header");
    // Note: We don't assert slide != 0 because ASLR can legitimately produce a zero slide
    // in some configurations (e.g., simulator, ASLR disabled, or specific memory layouts)

    // At least one of compact unwind or eh_frame should be present
    bool hasUnwindData = unwindInfo.hasCompactUnwind || unwindInfo.hasEhFrame;
    XCTAssertTrue(hasUnwindData, @"Image should have at least one type of unwind data");
}

- (void)testGetUnwindInfoForAddress_InvalidAddress
{
    KSBinaryImageUnwindInfo unwindInfo = { 0 };
    bool found = ksbic_getUnwindInfoForAddress(0, &unwindInfo);

    XCTAssertFalse(found, @"Should not find unwind info for invalid address");
}

- (void)testGetUnwindInfoForAddress_NullOutInfo
{
    uintptr_t address = (uintptr_t)&ksbic_getUnwindInfoForAddress;

    // Should not crash with NULL outInfo
    bool found = ksbic_getUnwindInfoForAddress(address, NULL);
    XCTAssertTrue(found, @"Should still return true for valid address with NULL outInfo");
}

#pragma mark - ksbic_getUnwindInfoForHeader Tests

- (void)testGetUnwindInfoForHeader_ValidHeader
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    const struct mach_header *header = images[0].imageLoadAddress;

    KSBinaryImageUnwindInfo unwindInfo = { 0 };
    bool found = ksbic_getUnwindInfoForHeader(header, &unwindInfo);

    XCTAssertTrue(found, @"Should find unwind info for valid header");
    XCTAssertEqual(unwindInfo.header, header, @"Unwind info header should match input header");
}

- (void)testGetUnwindInfoForHeader_NullHeader
{
    KSBinaryImageUnwindInfo unwindInfo = { 0 };
    bool found = ksbic_getUnwindInfoForHeader(NULL, &unwindInfo);

    XCTAssertFalse(found, @"Should not find unwind info for NULL header");
}

#pragma mark - ksbic_getAppHeader / ksbic_getDyldHeader Tests

- (void)testGetAppHeader_ReturnsMainExecutable
{
    const struct mach_header *appHeader = ksbic_getAppHeader();
    XCTAssertNotEqual(appHeader, NULL, @"Should return app header");

    // Should match the first image in the dyld list
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0);
    XCTAssertEqual(appHeader, images[0].imageLoadAddress, @"App header should be the first image");
}

- (void)testGetDyldHeader_ReturnsValidHeader
{
    const struct mach_header *dyldHeader = ksbic_getDyldHeader();
    XCTAssertNotEqual(dyldHeader, NULL, @"Should return dyld header");

    uint32_t magic = dyldHeader->magic;
    XCTAssertTrue(magic == MH_MAGIC || magic == MH_MAGIC_64, @"dyld header should have valid Mach-O magic");
}

- (void)testGetDyldHeader_NotInImageList
{
    const struct mach_header *dyldHeader = ksbic_getDyldHeader();
    XCTAssertNotEqual(dyldHeader, NULL);

    // dyld should NOT be in the normal image list
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    for (uint32_t i = 0; i < count; i++) {
        XCTAssertNotEqual(images[i].imageLoadAddress, dyldHeader, @"dyld should not appear in the infoArray (image %@)",
                          @(i));
    }
}

- (void)testGetDyldPath_ReturnsValidPath
{
    const char *path = ksbic_getDyldPath();
    XCTAssertNotEqual(path, NULL, @"Should return a dyld path");
    XCTAssertTrue(strlen(path) > 0, @"Path should not be empty");
    XCTAssertTrue(strstr(path, "dyld") != NULL, @"Path should contain 'dyld'");
}

#pragma mark - ksbic_copyUUIDForHeader Tests

static void *makeSyntheticImage(uint8_t uuidFill);
static void cacheSyntheticImage(void *page);
static void releaseSyntheticImage(void *page);

- (void)testCopyUUIDForHeader_ReturnsValidUUID
{
    const struct mach_header *appHeader = ksbic_getAppHeader();
    XCTAssertNotEqual(appHeader, NULL);

    uint8_t uuid[16] = { 0 };
    XCTAssertTrue(ksbic_copyUUIDForHeader(appHeader, uuid), @"App should have a UUID");

    bool allZero = true;
    for (int i = 0; i < 16; i++) {
        if (uuid[i] != 0) {
            allZero = false;
            break;
        }
    }
    XCTAssertFalse(allZero, @"UUID should not be all zeros");
}

- (void)testCopyUUIDForHeader_MatchesDynamicLinker
{
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0);

    const struct mach_header *header = images[0].imageLoadAddress;

    uint8_t cachedUUID[16] = { 0 };
    XCTAssertTrue(ksbic_copyUUIDForHeader(header, cachedUUID));

    KSBinaryImage image = { 0 };
    bool success = ksdl_binaryImageForHeader(header, images[0].imageFilePath, &image);
    XCTAssertTrue(success);
    XCTAssertNotEqual(image.uuid, NULL);

    XCTAssertEqual(memcmp(cachedUUID, image.uuid, 16), 0, @"Cached UUID should match ksdl_binaryImageForHeader UUID");
}

- (void)testCopyUUIDForHeader_DyldHasUUID
{
    const struct mach_header *dyldHeader = ksbic_getDyldHeader();
    XCTAssertNotEqual(dyldHeader, NULL);

    uint8_t uuid[16] = { 0 };
    XCTAssertTrue(ksbic_copyUUIDForHeader(dyldHeader, uuid), @"dyld should have a UUID");
}

- (void)testCopyUUIDForHeader_NullHeaderReturnsFalse
{
    uint8_t uuid[16];
    memset(uuid, 0xA5, sizeof(uuid));
    XCTAssertFalse(ksbic_copyUUIDForHeader(NULL, uuid));
    uint8_t untouched[16];
    memset(untouched, 0xA5, sizeof(untouched));
    XCTAssertEqual(memcmp(uuid, untouched, 16), 0, @"false leaves the output untouched");
}

- (void)testCopyUUIDForHeader_ConsistentAcrossCalls
{
    const struct mach_header *appHeader = ksbic_getAppHeader();
    XCTAssertNotEqual(appHeader, NULL);

    uint8_t first[16] = { 0 };
    uint8_t second[16] = { 0 };
    XCTAssertTrue(ksbic_copyUUIDForHeader(appHeader, first));
    XCTAssertTrue(ksbic_copyUUIDForHeader(appHeader, second));
    XCTAssertEqual(memcmp(first, second, 16), 0, @"Repeated calls should copy the same bytes");
}

- (void)testCopyUUIDForHeader_SurvivesEntryShift
{
    // Two synthetic images; caching the lower one after the higher one inserts ahead of it in
    // the sorted array and shifts the higher entry. The bytes must move with the entry.
    void *first = makeSyntheticImage(0x11);
    void *second = makeSyntheticImage(0x22);
    XCTAssertTrue(first != NULL && second != NULL);
    void *high = (uintptr_t)first > (uintptr_t)second ? first : second;
    void *low = high == first ? second : first;
    uint8_t highFill = high == first ? 0x11 : 0x22;
    uint8_t lowFill = high == first ? 0x22 : 0x11;
    @try {
        cacheSyntheticImage(high);
        cacheSyntheticImage(low);

        uint8_t expected[16];
        uint8_t b[16] = { 0 };
        XCTAssertTrue(ksbic_copyUUIDForHeader(high, b));
        memset(expected, highFill, sizeof(expected));
        XCTAssertEqual(memcmp(b, expected, 16), 0, @"the shifted entry must still carry its own UUID bytes");
        XCTAssertTrue(ksbic_copyUUIDForHeader(low, b));
        memset(expected, lowFill, sizeof(expected));
        XCTAssertEqual(memcmp(b, expected, 16), 0, @"the inserted entry must carry its own, not its neighbour's");
    } @finally {
        releaseSyntheticImage(first);
        releaseSyntheticImage(second);
    }
}

- (void)testGetUnwindInfoForHeader_ConsistentWithAddressLookup
{
    // Get an image and look up its unwind info both by header and by address
    uint32_t count = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&count);
    XCTAssertGreaterThan(count, 0, @"There should be at least some images loaded");

    const struct mach_header *header = images[0].imageLoadAddress;
    uintptr_t address = (uintptr_t)header;

    KSBinaryImageUnwindInfo infoByHeader = { 0 };
    KSBinaryImageUnwindInfo infoByAddress = { 0 };

    bool foundByHeader = ksbic_getUnwindInfoForHeader(header, &infoByHeader);
    bool foundByAddress = ksbic_getUnwindInfoForAddress(address, &infoByAddress);

    XCTAssertTrue(foundByHeader, @"Should find by header");
    XCTAssertTrue(foundByAddress, @"Should find by address");

    // Both should return the same unwind info
    XCTAssertEqual(infoByHeader.header, infoByAddress.header, @"Headers should match");
    XCTAssertEqual(infoByHeader.slide, infoByAddress.slide, @"Slides should match");
    XCTAssertEqual(infoByHeader.hasCompactUnwind, infoByAddress.hasCompactUnwind, @"hasCompactUnwind should match");
    XCTAssertEqual(infoByHeader.hasEhFrame, infoByAddress.hasEhFrame, @"hasEhFrame should match");
}

extern void ksbic_testcode_setMaxCacheEntries(uint32_t maxEntries);

- (void)testUnwindInfoLookupFillsOutInfoWhenTheCacheIsFull
{
    // A full cache must still answer the lookup. Returning true without writing *outInfo hands
    // the unwinder an uninitialized KSBinaryImageUnwindInfo, and its caller keys off the return
    // value alone, so it would read a garbage hasCompactUnwind and then unwind through a garbage
    // section pointer, inside a crash handler.
    uint32_t imageCount = 0;
    const ks_dyld_image_info *images = ksbic_getImages(&imageCount);
    XCTAssertGreaterThan(imageCount, 2u);

    // Baseline: what each image's header address resolves to with a normal cache.
    const uint32_t sampleCount = MIN(imageCount, 8u);
    KSBinaryImageUnwindInfo expected[8] = { 0 };
    bool found[8] = { false };
    for (uint32_t i = 0; i < sampleCount; i++) {
        found[i] = ksbic_getUnwindInfoForAddress((uintptr_t)images[i].imageLoadAddress, &expected[i]);
    }

    // Capping trims the cache to one entry, so every other address now misses against a cache
    // that cannot grow, which is the branch under test. (Capping alone would not do it: a
    // pre-populated cache answers every real address from its entries and never misses.)
    ksbic_testcode_setMaxCacheEntries(1);
    @try {
        int compared = 0;
        for (uint32_t i = 0; i < sampleCount; i++) {
            if (!found[i]) {
                continue;
            }
            // Poison, so a path that returns true without writing is caught rather than
            // reading back a stale-but-plausible value.
            KSBinaryImageUnwindInfo actual;
            memset(&actual, 0xA5, sizeof(actual));
            XCTAssertTrue(ksbic_getUnwindInfoForAddress((uintptr_t)images[i].imageLoadAddress, &actual),
                          @"a full cache must still find image %u", i);
            XCTAssertEqual(actual.header, expected[i].header, @"outInfo must be filled, not left poisoned");
            XCTAssertEqual(actual.unwindInfo, expected[i].unwindInfo);
            XCTAssertEqual(actual.unwindInfoSize, expected[i].unwindInfoSize);
            XCTAssertEqual(actual.hasCompactUnwind, expected[i].hasCompactUnwind);
            compared++;
        }
        XCTAssertGreaterThan(compared, 0, @"no image resolved, so the full-cache path was never exercised");
    } @finally {
        // Restore the cap, then repopulate what trimming discarded, so later tests in this
        // bundle see a normal cache.
        ksbic_testcode_setMaxCacheEntries(0);
        extern void ksbic_resetCache(void);
        ksbic_resetCache();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
    }
}

#pragma mark - Load-command walkers (synthetic images)

extern bool ksbic_testcode_walkImageGeometry(const struct mach_header *header, const char *segName,
                                             const char *sectName, uintptr_t *outSlide, uintptr_t *outSegmentBase,
                                             uint8_t *outSegmentCount, bool *outHasUUID, uintptr_t *outSectionAddr);

// A minimal, well-formed 32-bit Mach-O image built in memory: __TEXT (with one section),
// __LINKEDIT, and a UUID. Real images on a 64-bit test host never exercise the 32-bit walker,
// so synthetic ones stand in for arm64_32.
typedef struct {
    struct mach_header header;
    struct segment_command text;
    struct section textSection;
    struct segment_command linkedit;
    struct uuid_command uuid;
} Synthetic32Image;

static void buildSynthetic32(Synthetic32Image *image)
{
    memset(image, 0, sizeof(*image));
    image->header.magic = MH_MAGIC;
    image->header.ncmds = 3;
    image->header.sizeofcmds = (uint32_t)(sizeof(*image) - sizeof(struct mach_header));

    image->text.cmd = LC_SEGMENT;
    image->text.cmdsize = sizeof(struct segment_command) + sizeof(struct section);
    strlcpy(image->text.segname, "__TEXT", sizeof(image->text.segname));
    image->text.vmaddr = 0x4000;
    image->text.vmsize = 0x2000;
    image->text.filesize = 0x2000;
    image->text.nsects = 1;
    strlcpy(image->textSection.sectname, "__ks_test", sizeof(image->textSection.sectname));
    strlcpy(image->textSection.segname, "__TEXT", sizeof(image->textSection.segname));
    image->textSection.addr = 0x4100;
    image->textSection.size = 0x40;

    image->linkedit.cmd = LC_SEGMENT;
    image->linkedit.cmdsize = sizeof(struct segment_command);
    strlcpy(image->linkedit.segname, "__LINKEDIT", sizeof(image->linkedit.segname));
    image->linkedit.vmaddr = 0x8000;
    image->linkedit.vmsize = 0x1000;
    image->linkedit.filesize = 0x1000;
    image->linkedit.fileoff = 0x3000;

    image->uuid.cmd = LC_UUID;
    image->uuid.cmdsize = sizeof(struct uuid_command);
    image->uuid.uuid[0] = 0xAB;
}

- (void)testFillTaskImageMatchesTheInProcessReader
{
    // Cross-task against our own task: the filler must agree with what in-process reports
    // record (ksdl) for a real image, field for field. An out-of-process report describes its
    // images from this call alone, so any field that disagrees here ships wrong in every
    // corpse report; vmAddress in particular feeds the symbolication slide.
    Dl_info info = { 0 };
    XCTAssertNotEqual(dladdr((const void *)&dladdr, &info), 0);

    KSBinaryImage expected = { 0 };
    XCTAssertTrue(ksdl_binaryImageForHeader(info.dli_fbase, info.dli_fname, &expected));

    KSBinaryImage actual = { 0 };
    XCTAssertTrue(ksbic_fillTaskImage(mach_task_self(), (uintptr_t)info.dli_fbase, &actual));
    XCTAssertEqual(actual.address, expected.address);
    XCTAssertEqual(actual.size, expected.size);
    XCTAssertGreaterThan(actual.size, 0ULL);
    // No lower bound on vmAddress: a position-independent dylib is linked at 0, so agreement
    // with the in-process reader is the whole invariant.
    XCTAssertEqual(actual.vmAddress, expected.vmAddress);
    XCTAssertEqual(actual.vmAddressSlide, expected.vmAddressSlide);
    XCTAssertEqual(actual.majorVersion, expected.majorVersion);
    XCTAssertEqual(actual.minorVersion, expected.minorVersion);
    XCTAssertEqual(actual.revisionVersion, expected.revisionVersion);

    // The relationship symbolication relies on.
    XCTAssertEqual((uint64_t)(uintptr_t)info.dli_fbase, actual.vmAddress + actual.vmAddressSlide);
}

- (void)testFillTaskImageLeavesCallerOwnedFieldsAlone
{
    // The caller fills name/uuid/cpu type; the header filler must not clobber them.
    Dl_info info = { 0 };
    XCTAssertNotEqual(dladdr((const void *)&dladdr, &info), 0);

    const char *name = "caller-owned";
    KSBinaryImage image = { 0 };
    image.name = name;
    image.cpuType = 0x1234;
    XCTAssertTrue(ksbic_fillTaskImage(mach_task_self(), (uintptr_t)info.dli_fbase, &image));
    XCTAssertEqual(image.name, name);
    XCTAssertEqual(image.cpuType, 0x1234);
}

- (void)testFillTaskImageFailsOnGarbageAddress
{
    KSBinaryImage image = { 0 };
    XCTAssertFalse(ksbic_fillTaskImage(mach_task_self(), 0x1000, &image));
}

- (void)test32BitWalkerRecoversGeometry
{
    Synthetic32Image image;
    buildSynthetic32(&image);
    const uintptr_t expectedSlide = (uintptr_t)&image - 0x4000;

    uintptr_t slide = 0, segmentBase = 0, sectionAddr = 0;
    uint8_t segmentCount = 0;
    bool hasUUID = false;
    XCTAssertTrue(ksbic_testcode_walkImageGeometry(&image.header, "__TEXT", "__ks_test", &slide, &segmentBase,
                                                   &segmentCount, &hasUUID, &sectionAddr));
    XCTAssertEqual(slide, expectedSlide);
    XCTAssertEqual(segmentBase, (uintptr_t)(0x8000 - 0x3000));
    XCTAssertEqual(segmentCount, 2);
    XCTAssertTrue(hasUUID);
    XCTAssertEqual(sectionAddr, 0x4100 + expectedSlide, @"section addresses come back slid");
}

- (void)test32BitWalkerMatchesTheImageSlideAPI
{
    Synthetic32Image image;
    buildSynthetic32(&image);
    XCTAssertEqual(ksbic_getImageSlide(&image.header), (intptr_t)((uintptr_t)&image - 0x4000));
}

- (void)test32BitWalkerSurvivesLyingSizes
{
    Synthetic32Image image;
    buildSynthetic32(&image);
    image.text.cmdsize = 0;  // smaller than a load_command: the walk must stop, not wander
    uint8_t segmentCount = 0xFF;
    XCTAssertTrue(ksbic_testcode_walkImageGeometry(&image.header, NULL, NULL, NULL, NULL, &segmentCount, NULL, NULL));
    XCTAssertEqual(segmentCount, 0, @"a lying size yields empty geometry, never a crash");

    buildSynthetic32(&image);
    image.header.ncmds = 1000;  // more commands than the region holds: bounds must stop the walk
    XCTAssertTrue(ksbic_testcode_walkImageGeometry(&image.header, NULL, NULL, NULL, NULL, &segmentCount, NULL, NULL));
    XCTAssertEqual(segmentCount, 2, @"the real commands still parse; the walk stops at the region end");
}

- (void)testWalkerRejectsCorruptMagic
{
    Synthetic32Image image;
    buildSynthetic32(&image);
    image.header.magic = 0xDEADBEEF;
    XCTAssertFalse(ksbic_testcode_walkImageGeometry(&image.header, NULL, NULL, NULL, NULL, NULL, NULL, NULL));
    XCTAssertEqual(ksbic_getImageSlide(&image.header), 0);
}

- (void)test64BitWalkerAgreesWith32BitOnEquivalentImages
{
    Synthetic32Image image32;
    buildSynthetic32(&image32);

    struct {
        struct mach_header_64 header;
        struct segment_command_64 text;
        struct section_64 textSection;
        struct segment_command_64 linkedit;
        struct uuid_command uuid;
    } image64;
    memset(&image64, 0, sizeof(image64));
    image64.header.magic = MH_MAGIC_64;
    image64.header.ncmds = 3;
    image64.header.sizeofcmds = (uint32_t)(sizeof(image64) - sizeof(struct mach_header_64));
    image64.text.cmd = LC_SEGMENT_64;
    image64.text.cmdsize = sizeof(struct segment_command_64) + sizeof(struct section_64);
    strlcpy(image64.text.segname, "__TEXT", sizeof(image64.text.segname));
    image64.text.vmaddr = 0x4000;
    image64.text.vmsize = 0x2000;
    image64.text.filesize = 0x2000;
    image64.text.nsects = 1;
    strlcpy(image64.textSection.sectname, "__ks_test", sizeof(image64.textSection.sectname));
    strlcpy(image64.textSection.segname, "__TEXT", sizeof(image64.textSection.segname));
    image64.textSection.addr = 0x4100;
    image64.textSection.size = 0x40;
    image64.linkedit.cmd = LC_SEGMENT_64;
    image64.linkedit.cmdsize = sizeof(struct segment_command_64);
    strlcpy(image64.linkedit.segname, "__LINKEDIT", sizeof(image64.linkedit.segname));
    image64.linkedit.vmaddr = 0x8000;
    image64.linkedit.vmsize = 0x1000;
    image64.linkedit.filesize = 0x1000;
    image64.linkedit.fileoff = 0x3000;
    image64.uuid.cmd = LC_UUID;
    image64.uuid.cmdsize = sizeof(struct uuid_command);

    uintptr_t slide32 = 0, base32 = 0, slide64 = 0, base64v = 0;
    uint8_t count32 = 0, count64 = 0;
    XCTAssertTrue(
        ksbic_testcode_walkImageGeometry(&image32.header, NULL, NULL, &slide32, &base32, &count32, NULL, NULL));
    XCTAssertTrue(ksbic_testcode_walkImageGeometry((const struct mach_header *)&image64.header, NULL, NULL, &slide64,
                                                   &base64v, &count64, NULL, NULL));
    // Slides differ (different buffer addresses); the layout-derived values must agree.
    XCTAssertEqual(base32, base64v);
    XCTAssertEqual(count32, count64);
}

#pragma mark - Image list reads

// Seams defined in KSBinaryImageCache.c for these tests.
extern void ksbic_testcode_setAllImageInfos(struct dyld_all_image_infos *infos);
extern void ksbic_testcode_setImageListLoadHook(void (*hook)(int step));

static struct dyld_all_image_infos g_fakeAllImageInfos;
static struct dyld_image_info *g_rebuiltImageList = NULL;
static uint32_t g_rebuiltImageCount = 0;
static int g_rebuildHookFired = 0;

static struct dyld_all_image_infos *realAllImageInfos(void)
{
    struct task_dyld_info dyldInfo;
    mach_msg_type_number_t infoCount = TASK_DYLD_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyldInfo, &infoCount) != KERN_SUCCESS) {
        return NULL;
    }
    return (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
}

// Plays dyld's rebuild between two of ksbic_getImages' loads, in dyld's order:
// NULL the pointer, write the count, the stamp, then the pointer.
// dyld writes the new stamp once BEFORE the count (at the end of activateAtlas) and once after.
// This hook models the tail of that sequence landing after the reader's second load: the pointer
// is NULL and the stamp already new when the read starts, then count and pointer land.
static void publishCountAndArrayAfterSecondLoad(int step)
{
    if (step != 1 || g_rebuildHookFired > 0) {
        return;
    }
    g_rebuildHookFired++;
    g_fakeAllImageInfos.infoArrayCount = g_rebuiltImageCount;
    g_fakeAllImageInfos.infoArray = g_rebuiltImageList;
}

// dyld-941 (macOS 12 / iOS 15, the deployment floor) writes NULL, then the count, then the stamp,
// then the pointer on an add. This hook models the writer paused after the count: the stamp has
// not moved, so only a reader that notices the NULLed pointer or the changed count can reject it.
static void oldDyldAddPausedAfterCount(int step)
{
    if (step != 1 || g_rebuildHookFired > 0) {
        return;
    }
    g_rebuildHookFired++;
    g_fakeAllImageInfos.infoArray = NULL;
    g_fakeAllImageInfos.infoArrayCount = g_rebuiltImageCount;
}

// dyld-941 writes the stamp LAST on a removal, after the count and the pointer. This hook models a
// whole removal (same buffer, one entry fewer) completing after the reader's third load, with the
// stamp still untouched.
static void oldDyldRemovalCompletedBeforeItsStamp(int step)
{
    if (step != 2 || g_rebuildHookFired > 0) {
        return;
    }
    g_rebuildHookFired++;
    const struct dyld_image_info *same = g_fakeAllImageInfos.infoArray;
    g_fakeAllImageInfos.infoArray = NULL;
    g_fakeAllImageInfos.infoArrayCount -= 1;
    g_fakeAllImageInfos.infoArray = same;
}

// A whole rebuild (NULL, count, stamp, pointer) landing after the reader's second load, so the
// first attempt pairs the old pointer with the new count and the stamp change must reject it.
static void rebuildListAfterPointerLoad(int step)
{
    if (step != 1 || g_rebuildHookFired > 0) {
        return;
    }
    g_rebuildHookFired++;
    g_fakeAllImageInfos.infoArray = NULL;
    g_fakeAllImageInfos.infoArrayCount = g_rebuiltImageCount;
    g_fakeAllImageInfos.infoArrayChangeTimestamp += 1;
    g_fakeAllImageInfos.infoArray = g_rebuiltImageList;
}

- (void)testGetImagesReturnsNULLWhileDyldRebuilds
{
    extern void ksbic_resetCache(void);
    // Reset first so the real struct carries dyld's own notifier before it is copied.
    ksbic_resetCache();
    struct dyld_all_image_infos *real = realAllImageInfos();
    XCTAssertNotEqual(real, NULL);
    g_fakeAllImageInfos = *real;
    g_fakeAllImageInfos.infoArray = NULL;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();  // under the fake: caches dyld only, must not crash
#pragma clang diagnostic pop
        uint32_t count = 99;
        XCTAssertEqual(ksbic_getImages(&count), NULL);
        XCTAssertEqual(count, 0u);
        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)&testImageAddedCallback, NULL, NULL), NULL);
        XCTAssertEqual(ksbic_getAppHeader(), NULL);
    } @finally {
        ksbic_resetCache();
        ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
    }
}

- (void)testGetImagesRejectsOldCountPublishedBeforeNewArray
{
    extern void ksbic_resetCache(void);
    ksbic_resetCache();
    struct dyld_all_image_infos *real = realAllImageInfos();
    XCTAssertNotEqual(real, NULL);
    g_fakeAllImageInfos = *real;
    uint32_t count = g_fakeAllImageInfos.infoArrayCount;
    XCTAssertGreaterThan(count, 0u);
    g_rebuiltImageCount = count + 1;
    g_rebuiltImageList = calloc(g_rebuiltImageCount, sizeof(struct dyld_image_info));
    memcpy(g_rebuiltImageList, g_fakeAllImageInfos.infoArray, count * sizeof(struct dyld_image_info));
    g_rebuiltImageList[count] = g_rebuiltImageList[0];
    // dyld has NULLed the pointer and published the new stamp; the count is still the old one.
    g_fakeAllImageInfos.infoArray = NULL;
    g_fakeAllImageInfos.infoArrayChangeTimestamp += 1;
    g_rebuildHookFired = 0;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
        ksbic_testcode_setImageListLoadHook(publishCountAndArrayAfterSecondLoad);
        uint32_t got = 0;
        const ks_dyld_image_info *images = ksbic_getImages(&got);
        XCTAssertEqual(g_rebuildHookFired, 1);
        XCTAssertEqual((const void *)images, (const void *)g_rebuiltImageList);
        XCTAssertEqual(got, count + 1, @"equal stamps around a new pointer must never come with the old count");
    } @finally {
        ksbic_testcode_setImageListLoadHook(NULL);
        ksbic_resetCache();
        ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
        free(g_rebuiltImageList);
        g_rebuiltImageList = NULL;
    }
}

- (void)testGetImagesRejectsOldDyldAddPausedAfterCount
{
    extern void ksbic_resetCache(void);
    ksbic_resetCache();
    struct dyld_all_image_infos *real = realAllImageInfos();
    XCTAssertNotEqual(real, NULL);
    g_fakeAllImageInfos = *real;
    uint32_t count = g_fakeAllImageInfos.infoArrayCount;
    XCTAssertGreaterThan(count, 0u);
    g_rebuiltImageCount = count + 1;
    g_rebuiltImageList = NULL;
    g_rebuildHookFired = 0;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
        ksbic_testcode_setImageListLoadHook(oldDyldAddPausedAfterCount);
        uint32_t got = 0;
        const ks_dyld_image_info *images = ksbic_getImages(&got);
        XCTAssertEqual(g_rebuildHookFired, 1);
        XCTAssertEqual(images, NULL, @"the old pointer with the new count must not be accepted; dyld is mid-rebuild");
        XCTAssertEqual(got, 0u, @"real count was %u", count);
    } @finally {
        ksbic_testcode_setImageListLoadHook(NULL);
        ksbic_resetCache();
        ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
    }
}

- (void)testGetImagesRejectsOldDyldRemovalCompletedBeforeItsStamp
{
    extern void ksbic_resetCache(void);
    ksbic_resetCache();
    struct dyld_all_image_infos *real = realAllImageInfos();
    XCTAssertNotEqual(real, NULL);
    g_fakeAllImageInfos = *real;
    uint32_t count = g_fakeAllImageInfos.infoArrayCount;
    XCTAssertGreaterThan(count, 1u);
    g_rebuildHookFired = 0;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
        ksbic_testcode_setImageListLoadHook(oldDyldRemovalCompletedBeforeItsStamp);
        uint32_t got = 0;
        const ks_dyld_image_info *images = ksbic_getImages(&got);
        XCTAssertEqual(g_rebuildHookFired, 1);
        XCTAssertEqual((const void *)images, (const void *)real->infoArray);
        XCTAssertEqual(got, count - 1, @"the count must be the one that goes with the list as it is now");
    } @finally {
        ksbic_testcode_setImageListLoadHook(NULL);
        ksbic_resetCache();
        ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
    }
}

- (void)testGetImagesRejectsListRebuiltBetweenLoads
{
    extern void ksbic_resetCache(void);
    ksbic_resetCache();
    struct dyld_all_image_infos *real = realAllImageInfos();
    XCTAssertNotEqual(real, NULL);
    g_fakeAllImageInfos = *real;
    uint32_t count = g_fakeAllImageInfos.infoArrayCount;
    XCTAssertGreaterThan(count, 0u);
    g_rebuiltImageCount = count + 1;
    g_rebuiltImageList = calloc(g_rebuiltImageCount, sizeof(struct dyld_image_info));
    memcpy(g_rebuiltImageList, g_fakeAllImageInfos.infoArray, count * sizeof(struct dyld_image_info));
    g_rebuiltImageList[count] = g_rebuiltImageList[0];
    g_rebuildHookFired = 0;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();  // reads the list itself; the hook goes in only after, so the read under test sees the rebuild
#pragma clang diagnostic pop
        ksbic_testcode_setImageListLoadHook(rebuildListAfterPointerLoad);
        uint32_t got = 0;
        const ks_dyld_image_info *images = ksbic_getImages(&got);
        XCTAssertEqual(g_rebuildHookFired, 1, @"the rebuild must land between the loads");
        XCTAssertEqual((const void *)images, (const void *)g_rebuiltImageList,
                       @"the first attempt paired the old pointer with the new count and the stamp change rejects it");
        XCTAssertEqual(got, count + 1);
    } @finally {
        ksbic_testcode_setImageListLoadHook(NULL);
        ksbic_resetCache();
        ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ksbic_init();
#pragma clang diagnostic pop
        free(g_rebuiltImageList);
        g_rebuiltImageList = NULL;
    }
}

#pragma mark - Image removal

extern void ksbic_testcode_notify(enum dyld_image_mode mode, uint32_t infoCount, const struct dyld_image_info *info);
extern void ksbic_testcode_holdCache(void);
extern void ksbic_testcode_releaseCache(void);
extern uint32_t ksbic_testcode_cacheCount(void);

// One page holding a minimal 64-bit Mach-O: a __TEXT segment covering the page and an LC_UUID
// filled with uuidFill. Nothing in dyld's list refers to it, so once evicted no lookup can find it.
static void *makeSyntheticImage(uint8_t uuidFill)
{
    vm_address_t page = 0;
    kern_return_t kr = vm_allocate(mach_task_self(), &page, PAGE_SIZE, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) {
        return NULL;
    }
    struct mach_header_64 *header = (struct mach_header_64 *)page;
    header->magic = MH_MAGIC_64;
    header->cputype = CPU_TYPE_ARM64;
#if defined(__x86_64__)
    header->cputype = CPU_TYPE_X86_64;
#endif
    header->filetype = MH_DYLIB;
    header->ncmds = 2;
    header->sizeofcmds = sizeof(struct segment_command_64) + sizeof(struct uuid_command);

    // The page is 8-byte aligned and both commands are, so the uintptr_t hop only quiets -Wcast-align.
    struct segment_command_64 *text = (struct segment_command_64 *)((uintptr_t)page + sizeof(*header));
    text->cmd = LC_SEGMENT_64;
    text->cmdsize = sizeof(struct segment_command_64);
    strlcpy(text->segname, SEG_TEXT, sizeof(text->segname));
    text->vmaddr = 0;
    text->vmsize = PAGE_SIZE;
    text->fileoff = 0;
    text->filesize = PAGE_SIZE;

    struct uuid_command *uuid = (struct uuid_command *)((uintptr_t)text + sizeof(*text));
    uuid->cmd = LC_UUID;
    uuid->cmdsize = sizeof(struct uuid_command);
    memset(uuid->uuid, uuidFill, sizeof(uuid->uuid));
    return (void *)page;
}

// Puts a synthetic image in the cache the way dyld would: through the add notification. Lookups by
// header no longer insert on a miss, so this is the only way in for an image dyld does not list.
static void cacheSyntheticImage(void *page)
{
    struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
    ksbic_testcode_notify(dyld_image_adding, 1, &info);
}

// Mirrors dyld's own order: announce the removal, then unmap. Leaving an entry for a freed page in
// the cache until the next setUp would be a use-after-free waiting for a lookup of a reused address.
static void releaseSyntheticImage(void *page)
{
    if (page == NULL) {
        return;
    }
    struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
    ksbic_testcode_notify(dyld_image_removing, 1, &info);
    vm_deallocate(mach_task_self(), (vm_address_t)page, PAGE_SIZE);
}

static const struct uuid_command *syntheticUUIDCommand(void *page)
{
    return (const struct uuid_command *)((uintptr_t)page + sizeof(struct mach_header_64) +
                                         sizeof(struct segment_command_64));
}

- (void)testRemovalNotificationEvictsCachedImage
{
    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        cacheSyntheticImage(page);
        uint32_t before = ksbic_testcode_cacheCount();
        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)page + 64, NULL, NULL), (const struct mach_header *)page);

        struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
        ksbic_testcode_notify(dyld_image_removing, 1, &info);

        XCTAssertEqual(ksbic_testcode_cacheCount(), before - 1);
        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)page + 64, NULL, NULL), NULL,
                       @"the page is still mapped, so only the cache could have answered");
    } @finally {
        releaseSyntheticImage(page);
    }
}

- (void)testRemovalWhileCacheBusyFlushesOnNextAcquire
{
    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        cacheSyntheticImage(page);

        ksbic_testcode_holdCache();
        struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
        ksbic_testcode_notify(dyld_image_removing, 1, &info);
        ksbic_testcode_releaseCache();

        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)page + 64, NULL, NULL), NULL);
        XCTAssertEqual(ksbic_testcode_cacheCount(), 0u,
                       @"a removal during a hold flushes the cache on the next acquire, and the miss adds nothing");
    } @finally {
        releaseSyntheticImage(page);
    }
}

- (void)testDyldAddressResolvesAfterFlush
{
    const struct mach_header *dyld = ksbic_getDyldHeader();
    XCTAssertNotEqual(dyld, NULL);
    XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)dyld, NULL, NULL), dyld);

    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        ksbic_testcode_holdCache();
        struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
        ksbic_testcode_notify(dyld_image_removing, 1, &info);
        ksbic_testcode_releaseCache();

        // dyld is not in dyld's own image list, so after the flush only the miss path can bring it back.
        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)dyld, NULL, NULL), dyld,
                       @"a flush must not lose dyld for the rest of the run");
    } @finally {
        releaseSyntheticImage(page);
    }
}

- (void)testHeaderLookupMissDoesNotInsert
{
    // Between dyld's removal notice and the unmap, a report that already resolved a frame by address
    // may ask for that header's UUID. Answering is fine; re-inserting the evicted image is not,
    // because nothing would evict it a second time.
    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        uint32_t before = ksbic_testcode_cacheCount();
        uint8_t uuid[16] = { 0 };
        XCTAssertTrue(ksbic_copyUUIDForHeader(page, uuid), @"a header-keyed miss still answers from the header");
        XCTAssertTrue(ksbic_getUnwindInfoForHeader(page, NULL));
        XCTAssertEqual(ksbic_testcode_cacheCount(), before, @"a header-keyed miss must not insert");
        XCTAssertEqual(ksbic_findImageForAddress((uintptr_t)page + 64, NULL, NULL), NULL);
    } @finally {
        releaseSyntheticImage(page);
    }
}

- (void)testAddNotificationReplacesStaleEntryForSameHeader
{
    void *page = makeSyntheticImage(0x11);
    XCTAssertTrue(page != NULL);
    @try {
        cacheSyntheticImage(page);
        uint8_t uuid[16] = { 0 };
        XCTAssertTrue(ksbic_copyUUIDForHeader(page, uuid));

        // A new image mapped at the same address: rewrite the UUID in place and announce the add.
        memset((void *)syntheticUUIDCommand(page)->uuid, 0x22, 16);
        cacheSyntheticImage(page);

        uint8_t expected[16];
        memset(expected, 0x22, sizeof(expected));
        XCTAssertTrue(ksbic_copyUUIDForHeader(page, uuid));
        XCTAssertEqual(memcmp(uuid, expected, 16), 0, @"an add for a cached header replaces the stale entry");
    } @finally {
        releaseSyntheticImage(page);
    }
}

- (void)testAddNotificationReplacesStaleEntryWhenCacheIsFull
{
    void *page = makeSyntheticImage(0x11);
    XCTAssertTrue(page != NULL);
    @try {
        cacheSyntheticImage(page);
        // Cap the cache at exactly its current size: full, with the synthetic entry still in it.
        ksbic_testcode_setMaxCacheEntries(ksbic_testcode_cacheCount());

        memset((void *)syntheticUUIDCommand(page)->uuid, 0x22, 16);
        cacheSyntheticImage(page);

        uint8_t uuid[16] = { 0 };
        uint8_t expected[16];
        memset(expected, 0x22, sizeof(expected));
        XCTAssertTrue(ksbic_copyUUIDForHeader(page, uuid));
        XCTAssertEqual(memcmp(uuid, expected, 16), 0, @"a full cache must still replace the stale entry");
    } @finally {
        ksbic_testcode_setMaxCacheEntries(0);
        releaseSyntheticImage(page);
    }
}

- (void)testRemovalNotificationIgnoresUnknownHeader
{
    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        uint32_t before = ksbic_testcode_cacheCount();
        struct dyld_image_info info = { page, "/fake/libnever.dylib", 0 };
        ksbic_testcode_notify(dyld_image_removing, 1, &info);
        XCTAssertEqual(ksbic_testcode_cacheCount(), before);
    } @finally {
        vm_deallocate(mach_task_self(), (vm_address_t)page, PAGE_SIZE);
    }
}

#pragma mark - The simulator's dyld

// An address inside whichever dyld runs this process's API calls: dyld calls an add-image function
// straight from its own code, so the function's return address is in it. Registering calls the
// function for the images already loaded, with no dlopen needed.
static uintptr_t g_dyldCallerPC = 0;
static void recordDyldCaller(__unused const struct mach_header *mh, __unused intptr_t slide)
{
    if (g_dyldCallerPC == 0) {
        g_dyldCallerPC = (uintptr_t)__builtin_extract_return_addr(__builtin_return_address(0));
    }
}

static uintptr_t addressInCallingDyld(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        _dyld_register_func_for_add_image(recordDyldCaller);
    });
    return g_dyldCallerPC;
}

- (void)testAddressInTheDyldThatRunsDlopenResolves
{
    uintptr_t pc = addressInCallingDyld();
    XCTAssertNotEqual(pc, 0u);

    const char *name = NULL;
    const struct mach_header *header = ksbic_findImageForAddress(pc, NULL, &name);
    XCTAssertTrue(header != NULL, @"every dlopen frame inside dyld needs an image");
    if (header != NULL) {
        XCTAssertEqual(header->filetype, (uint32_t)MH_DYLINKER);
        XCTAssertTrue(name != NULL && strstr(name, "dyld") != NULL);
    }
}

#if TARGET_OS_SIMULATOR

static int g_imageListReads = 0;
static void countImageListReads(int step)
{
    if (step == 0) {
        g_imageListReads++;
    }
}

// Resolves an address in the simulator's dyld and returns how many times that read dyld's list. A
// list read is a scan of every image, and a sampler pays it per frame with a thread suspended.
- (int)imageListReadsResolvingSimulatorDyld
{
    uintptr_t pc = addressInCallingDyld();
    g_imageListReads = 0;
    ksbic_testcode_setImageListLoadHook(countImageListReads);
    const char *name = NULL;
    const struct mach_header *header = ksbic_findImageForAddress(pc, NULL, &name);
    KSBinaryImageUnwindInfo info = { 0 };
    bool hasUnwindInfo = ksbic_getUnwindInfoForAddress(pc, &info);
    ksbic_testcode_setImageListLoadHook(NULL);

    XCTAssertTrue(header != NULL);
    XCTAssertEqual(header, ksbic_getSimulatorDyldHeader());
    XCTAssertEqual(name, ksbic_getSimulatorDyldPath());
    XCTAssertTrue(hasUnwindInfo);
    XCTAssertEqual(info.header, header);
    XCTAssertTrue(info.hasCompactUnwind);
    return g_imageListReads;
}

- (void)testSimulatorDyldIsNotTheHostDyld
{
    const struct mach_header *simulatorDyld = ksbic_getSimulatorDyldHeader();
    XCTAssertTrue(simulatorDyld != NULL);
    XCTAssertNotEqual(simulatorDyld, ksbic_getDyldHeader());
    XCTAssertEqualObjects(@(ksbic_getSimulatorDyldPath()).lastPathComponent, @"dyld_sim");
}

- (void)testSimulatorDyldIsCachedAtInit
{
    uint32_t before = ksbic_testcode_cacheCount();
    XCTAssertEqual([self imageListReadsResolvingSimulatorDyld], 0);
    XCTAssertEqual(ksbic_testcode_cacheCount(), before, @"the first lookup after init is a hit");
}

- (void)testSimulatorDyldResolvesAfterFlushWithoutReadingTheImageList
{
    void *page = makeSyntheticImage(0x42);
    XCTAssertTrue(page != NULL);
    @try {
        ksbic_testcode_holdCache();
        struct dyld_image_info info = { page, "/fake/libfake.dylib", 0 };
        ksbic_testcode_notify(dyld_image_removing, 1, &info);
        ksbic_testcode_releaseCache();

        XCTAssertEqual([self imageListReadsResolvingSimulatorDyld], 0);
        XCTAssertEqual(ksbic_testcode_cacheCount(), 1u, @"the miss puts it back");
    } @finally {
        releaseSyntheticImage(page);
    }
}

// Runs init as if dyld's list held only these images.
- (void)initCacheWithImages:(const struct dyld_image_info *)images count:(uint32_t)count
{
    g_fakeAllImageInfos = *realAllImageInfos();
    g_fakeAllImageInfos.infoArray = images;
    g_fakeAllImageInfos.infoArrayCount = count;
    ksbic_testcode_setAllImageInfos(&g_fakeAllImageInfos);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ksbic_init();
#pragma clang diagnostic pop
}

- (void)restoreCacheAfterFakeImages
{
    extern void ksbic_resetCache(void);
    ksbic_resetCache();
    ksbic_testcode_setAllImageInfos(NULL);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    ksbic_init();
#pragma clang diagnostic pop
}

// Older macOS hosts list the simulator's dyld, under its full path. It comes after the app, or with an
// older runtime before it, which puts it where init expects the main executable.
- (void)testSimulatorDyldIsCachedOnceUnderThePathDyldListsItBy
{
    extern void ksbic_resetCache(void);
    extern const struct mach_header __dso_handle;
    const char *const path = "/fake/RuntimeRoot/usr/lib/dyld_sim";
    const struct dyld_image_info simulatorDyld = { ksbic_getSimulatorDyldHeader(), path, 0 };
    const struct dyld_image_info other = { &__dso_handle, "/fake/app", 0 };
    const struct dyld_image_info orders[2][2] = { { simulatorDyld, other }, { other, simulatorDyld } };
    @try {
        for (int i = 0; i < 2; i++) {
            ksbic_resetCache();
            [self initCacheWithImages:orders[i] count:2];
            XCTAssertEqual(ksbic_testcode_cacheCount(), i == 0 ? 2u : 3u,
                           @"the first image and both dylds, once each (order %d)", i);

            const char *name = NULL;
            XCTAssertEqual(ksbic_findImageForAddress(addressInCallingDyld(), NULL, &name),
                           simulatorDyld.imageLoadAddress);
            XCTAssertEqual(name, path);
            XCTAssertEqual(ksbic_getSimulatorDyldPath(), path);
        }
    } @finally {
        [self restoreCacheAfterFakeImages];
    }
}

// Lookups read the entry without a lock, so a second init must leave it alone.
- (void)testSimulatorDyldEntryIsNotRewrittenByASecondInit
{
    extern void ksbic_resetCache(void);
    const char *const path = "/fake/first/dyld_sim";
    const struct dyld_image_info first = { ksbic_getSimulatorDyldHeader(), path, 0 };
    const struct dyld_image_info second = { first.imageLoadAddress, "/fake/second/dyld_sim", 0 };
    @try {
        ksbic_resetCache();
        [self initCacheWithImages:&first count:1];
        [self initCacheWithImages:&second count:1];
        XCTAssertEqual(ksbic_getSimulatorDyldHeader(), first.imageLoadAddress);
        XCTAssertEqual(ksbic_getSimulatorDyldPath(), path);
        XCTAssertEqual(ksbic_testcode_cacheCount(), 2u, @"the simulator's dyld and the host's, once each");
    } @finally {
        [self restoreCacheAfterFakeImages];
    }
}

// The sampled thread can be suspended while it holds the cache, in the notifier during a dlopen.
// Every lookup of that sample is then uncached.
- (void)testSimulatorDyldResolvesWithoutReadingTheImageListWhileTheCacheIsHeld
{
    ksbic_testcode_holdCache();
    @try {
        XCTAssertEqual([self imageListReadsResolvingSimulatorDyld], 0);
    } @finally {
        ksbic_testcode_releaseCache();
    }
}

#else

- (void)testThereIsNoSimulatorDyldOutsideTheSimulator
{
    XCTAssertTrue(ksbic_getSimulatorDyldHeader() == NULL);
    XCTAssertTrue(ksbic_getSimulatorDyldPath() == NULL);
}

#endif

@end
