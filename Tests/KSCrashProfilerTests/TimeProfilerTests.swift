//
//  TimeProfilerTests.swift
//
//  Created by Claude on 2025-12-13.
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

import Darwin
import KSCrashRecording
import KSCrashRecordingCore
import XCTest

@testable import KSCrashMonitorPlugins
@testable import KSCrashProfiler

// A sanitizer runtime exports a well-known init symbol once loaded, so a dlsym
// against RTLD_DEFAULT detects it however the build was invoked.
private func isRunningUnderSanitizer() -> Bool {
    // RTLD_DEFAULT (search every loaded image) is not exported to Swift, so
    // spell out its pseudo-handle value.
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    return ["__asan_init", "__tsan_init", "__ubsan_handle_add_overflow"].contains { symbol in
        symbol.withCString { dlsym(rtldDefault, $0) != nil }
    }
}

/// Waits long enough for the sampling timer to have ticked.
///
/// Sampling is a timer on another queue, so a test that wants samples has to
/// leave the profiler real wall time. Under a sanitizer every tick costs far
/// more than it does normally, since it suspends the target thread and unwinds
/// through instrumented frames, so a window sized for a plain build can pass
/// with zero ticks and the test sees an empty profile rather than a slow one.
/// Raising the floor only under a sanitizer keeps ordinary runs at their
/// original speed.
///
/// Only for waits that gate whether samples exist. A test that bounds how long
/// a profile ran must keep its own timing.
private func waitForSamples(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: isRunningUnderSanitizer() ? max(seconds, 0.5) : seconds)
}

final class TimeProfilerTests: XCTestCase {

    // MARK: - TimeProfiler Initialization Tests

    override func setUp() {
        ksdl_init()
    }

    override func tearDown() {
        ksdl_resetCache()
    }

    /// Ends the test with no sample in flight: the next test's setUp re-initializes the
    /// image cache, which a sample still running would be reading.
    private func drainSamplesAfterTest(_ profiler: TimeProfiler) {
        addTeardownBlock { [weak profiler] in
            profiler?.samplingQueue.sync {}
        }
    }

    func testProfilerInitialization() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        XCTAssertFalse(profiler.isRunning, "Profiler should not be running initially")
        XCTAssertEqual(profiler.intervalNs, 10_000_000, "Default interval should be 10ms (10,000,000 ns)")
    }

    func testProfilerInitializationWithCustomParameters() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,  // 5ms
            retentionSeconds: 10
        )
        drainSamplesAfterTest(profiler)

        XCTAssertFalse(profiler.isRunning)
        XCTAssertEqual(profiler.intervalNs, 5_000_000, "Interval should be 5ms (5,000,000 ns)")
    }

    func testProfilerClampsMinimumInterval() {
        // Interval below 1ms should be clamped to 1ms
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.0001  // 0.1ms - too small
        )
        drainSamplesAfterTest(profiler)

        XCTAssertEqual(profiler.intervalNs, 1_000_000, "Minimum interval should be clamped to 1ms")
    }

    // MARK: - Storage Size Calculation Tests

    func testStorageSizeCalculation() {
        // With 10ms interval, 128 frames, 30 seconds retention:
        // capacity = 30 / 0.01 = 3000 samples
        let size = TimeProfiler.storageSize(interval: 0.01, maxFrames: 128, retentionSeconds: 30)
        XCTAssertGreaterThan(size, 0, "Storage size should be positive")

        // Verify smaller configuration yields smaller storage
        let smallerSize = TimeProfiler.storageSize(interval: 0.01, maxFrames: 32, retentionSeconds: 10)
        XCTAssertLessThan(smallerSize, size, "Smaller config should yield smaller storage")
    }

    func testStorageSizeWithMinimalConfig() {
        let size = TimeProfiler.storageSize(interval: 1.0, maxFrames: 32, retentionSeconds: 1)
        XCTAssertGreaterThan(size, 0)
    }

    func testStorageSizeScalesWithRetention() {
        let size1 = TimeProfiler.storageSize(interval: 0.01, maxFrames: 64, retentionSeconds: 10)
        let size2 = TimeProfiler.storageSize(interval: 0.01, maxFrames: 64, retentionSeconds: 20)

        // Doubling retention should roughly double storage (within ~5% — the
        // fixed scratch buffer doesn't double with retention).
        let ratio = Double(size2) / Double(size1)
        XCTAssertGreaterThan(ratio, 1.95, "Storage should roughly double with retention")
        XCTAssertLessThan(ratio, 2.05, "Storage should roughly double with retention")
    }

    // MARK: - Begin/End Profile Tests

    func testBeginProfileStartsSampling() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        XCTAssertFalse(profiler.isRunning)

        let id = profiler.beginProfile(named: "test")
        XCTAssertTrue(profiler.isRunning, "Profiler should be running after beginProfile")
        XCTAssertNotEqual(id, UUID(), "Profile ID should be a valid UUID")

        let profile = profiler.endProfile(id: id)
        XCTAssertFalse(profiler.isRunning, "Profiler should stop after last profile ends")
        XCTAssertNotNil(profile, "Profile should be returned")
    }

    func testEndProfileWithInvalidIdReturnsNil() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let invalidId = UUID()
        let profile = profiler.endProfile(id: invalidId)

        XCTAssertNil(profile, "endProfile with invalid ID should return nil")
    }

    func testEndProfileCannotBeCalledTwice() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        let profile1 = profiler.endProfile(id: id)
        let profile2 = profiler.endProfile(id: id)

        XCTAssertNotNil(profile1, "First endProfile should succeed")
        XCTAssertNil(profile2, "Second endProfile with same ID should return nil")
    }

    // MARK: - Multiple Concurrent Profiles Tests

    func testMultipleConcurrentProfiles() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id1 = profiler.beginProfile(named: "test")
        XCTAssertTrue(profiler.isRunning)

        let id2 = profiler.beginProfile(named: "test")
        XCTAssertTrue(profiler.isRunning)

        // End first profile - sampling should continue
        let profile1 = profiler.endProfile(id: id1)
        XCTAssertNotNil(profile1)
        XCTAssertTrue(profiler.isRunning, "Should still run with active profile")

        // End second profile - sampling should stop
        let profile2 = profiler.endProfile(id: id2)
        XCTAssertNotNil(profile2)
        XCTAssertFalse(profiler.isRunning, "Should stop when all profiles end")
    }

    // MARK: - Profile Content Tests

    func testProfileContainsValidTimestamps() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")

        // Do some work to generate samples
        waitForSamples(0.05)

        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        guard let profile = profile else { return }

        XCTAssertEqual(profile.id, id, "Profile ID should match")
        XCTAssertGreaterThan(profile.endTimestampNs, profile.startTimestampNs, "End should be after start")
        XCTAssertGreaterThan(profile.durationNs, 0, "Duration should be positive")
    }

    func testProfileCapturesSamples() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,  // 5ms
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")

        // Sleep to allow some samples to be captured
        waitForSamples(0.1)

        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        guard let profile = profile else { return }

        // With 5ms interval and 100ms sleep, we should have ~20 samples
        // Allow some variance due to timing
        XCTAssertGreaterThan(profile.samples.count, 0, "Should capture multiple samples")
    }

    func testSamplesContainBacktraceAddresses() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        waitForSamples(0.05)
        let profile = profiler.endProfile(id: id)

        guard let profile = profile, !profile.samples.isEmpty else {
            XCTFail("Should have captured samples")
            return
        }

        for sample in profile.samples {
            XCTAssertFalse(sample.addresses.isEmpty, "Sample should have addresses")
            XCTAssertLessThanOrEqual(
                sample.addresses.count, profiler.maxFrames,
                "Should not exceed maxFrames"
            )

            // Verify addresses are non-zero (valid pointers)
            let nonZeroCount = sample.addresses.filter { $0 != 0 }.count
            XCTAssertGreaterThan(nonZeroCount, 0, "Should have non-zero addresses")
        }
    }

    // MARK: - Sample Tests

    func testSampleCaptureDuration() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        waitForSamples(0.05)
        let profile = profiler.endProfile(id: id)

        guard let profile = profile, !profile.samples.isEmpty else {
            XCTFail("Should have samples")
            return
        }

        for sample in profile.samples {
            XCTAssertGreaterThanOrEqual(
                sample.metadata.timestampEndNs, sample.metadata.timestampBeginNs,
                "End timestamp should be >= begin"
            )
            XCTAssertEqual(
                sample.metadata.durationNs,
                sample.metadata.timestampEndNs &- sample.metadata.timestampBeginNs,
                "Duration calculation should be correct"
            )
        }
    }

    func testSamplesBeginWithinProfileTimeWindow() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        waitForSamples(0.05)
        let profile = profiler.endProfile(id: id)

        guard let profile = profile else {
            XCTFail("Should have profile")
            return
        }

        for sample in profile.samples {
            // Membership: a sample belongs to the window when its unwind began inside it.
            XCTAssertGreaterThanOrEqual(
                sample.metadata.timestampBeginNs, profile.startTimestampNs,
                "Sample should begin at or after profile start"
            )
            XCTAssertLessThanOrEqual(
                sample.metadata.timestampBeginNs, profile.endTimestampNs,
                "Sample should begin at or before profile end"
            )
        }
    }

    func testSamplesInRangeExcludesSampleWhoseBeginPrecedesStart() {
        // Directly drives samplesInRangeLocked with hand-crafted slot timestamps so we can
        // pin the membership rule (begin within range) without relying on capture timing.
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            maxFrames: 4,
            retentionSeconds: 1
        )
        drainSamplesAfterTest(profiler)

        let result: (samples: [Sample], truncatedCount: Int) = profiler.lock.withLock {
            // Slot 0: begins before the range (10) but ends inside it (20). Under the old
            // overlap rule this would be included; under "begin within range" it must not be.
            profiler.slots[0] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 10, timestampEndNs: 20),
                addressCount: 1
            )
            profiler.addressPool[0 * profiler.maxFrames] = 0xAAAA

            // Slot 1: fully inside the range. Must be included.
            profiler.slots[1] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 30, timestampEndNs: 40),
                addressCount: 1
            )
            profiler.addressPool[1 * profiler.maxFrames] = 0xBBBB

            // Slot 2: begins after the range. Must trigger the walk's break.
            profiler.slots[2] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 60, timestampEndNs: 70),
                addressCount: 1
            )
            profiler.addressPool[2 * profiler.maxFrames] = 0xCCCC

            profiler.sampleCount = 3
            profiler.writeIndex = 3 % profiler.capacity

            return profiler.samplesInRangeLocked(from: 15, to: 50)
        }

        XCTAssertEqual(result.samples.count, 1, "Only the sample whose begin is inside [15, 50] should be returned")
        XCTAssertEqual(result.samples.first?.metadata.timestampBeginNs, 30)
        XCTAssertEqual(result.samples.first?.addresses, [0xBBBB])
        XCTAssertEqual(result.truncatedCount, 0, "No truncated slots in this fixture")
    }

    func testTruncatedSamplesAreCountedSeparately() {
        // Slots whose unwind produced a truncated stack must be excluded from `samples`
        // but counted in `truncatedSampleCount`, only when they fall inside the window.
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            maxFrames: 4,
            retentionSeconds: 1
        )
        drainSamplesAfterTest(profiler)

        let result: (samples: [Sample], truncatedCount: Int) = profiler.lock.withLock {
            // Slot 0: in range, captured normally.
            profiler.slots[0] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 20, timestampEndNs: 25),
                addressCount: 1,
                truncated: false
            )
            profiler.addressPool[0 * profiler.maxFrames] = 0xAAAA

            // Slot 1: in range, truncated. Counts against the budget but emits no Sample.
            profiler.slots[1] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 30, timestampEndNs: 35),
                addressCount: 0,
                truncated: true
            )

            // Slot 2: in range, truncated.
            profiler.slots[2] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 40, timestampEndNs: 45),
                addressCount: 0,
                truncated: true
            )

            // Slot 3: outside the range; truncation here must NOT be counted.
            profiler.slots[3] = SampleSlot(
                metadata: SampleMetadata(timestampBeginNs: 200, timestampEndNs: 205),
                addressCount: 0,
                truncated: true
            )

            profiler.sampleCount = 4
            profiler.writeIndex = 4 % profiler.capacity

            return profiler.samplesInRangeLocked(from: 15, to: 50)
        }

        XCTAssertEqual(result.samples.count, 1, "Only the non-truncated in-range slot should be returned")
        XCTAssertEqual(result.samples.first?.addresses, [0xAAAA])
        XCTAssertEqual(
            result.truncatedCount, 2, "Truncated slots inside the window should be counted; outside ones excluded")
    }

    // MARK: - Profile Duration Tests

    func testProfileDurationProperty() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        Thread.sleep(forTimeInterval: 0.02)
        let profile = profiler.endProfile(id: id)

        guard let profile = profile else {
            XCTFail("Should have profile")
            return
        }

        // Duration should be close to our sleep time (20ms = 20,000,000 ns)
        // Allow 50% variance for timing issues
        XCTAssertGreaterThan(profile.durationNs, 10_000_000, "Duration should be at least 10ms")
        XCTAssertLessThan(profile.durationNs, 500_000_000, "Duration should be less than 500ms")
    }

    // MARK: - Thread Safety Tests

    func testConcurrentBeginEndFromMultipleThreads() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 10
        )
        drainSamplesAfterTest(profiler)

        let group = DispatchGroup()
        let iterations = 10
        // Guarded by lock.
        nonisolated(unsafe) var profiles: [TimeProfile?] = Array(repeating: nil, count: iterations)
        let lock = NSLock()

        for i in 0..<iterations {
            group.enter()
            DispatchQueue.global().async {
                let id = profiler.beginProfile(named: "test")
                Thread.sleep(forTimeInterval: 0.01)
                let profile = profiler.endProfile(id: id)

                lock.lock()
                profiles[i] = profile
                lock.unlock()

                group.leave()
            }
        }

        group.wait()

        // All profiles should be non-nil
        for (index, profile) in profiles.enumerated() {
            XCTAssertNotNil(profile, "Profile \(index) should not be nil")
        }

        XCTAssertFalse(profiler.isRunning, "Profiler should not be running after all profiles end")
    }

    // MARK: - Ring Buffer Tests

    func testRingBufferOverwrite() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        // Create a profiler with small capacity (1 second retention with 100ms interval = 10 samples)
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.1,  // 100ms
            retentionSeconds: 1  // Small retention to test ring buffer
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")

        // Sleep longer than retention to force ring buffer overwrite
        Thread.sleep(forTimeInterval: 1.5)

        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        guard let profile = profile else { return }

        // Should still have samples (from the retained window)
        // Note: samples outside the time range won't be included
        XCTAssertGreaterThan(profile.samples.count, 0, "Should have some samples")
    }

    // MARK: - Profiling Different Threads

    func testProfilingOtherThread() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        // Written before the semaphore signals, read after it waits.
        nonisolated(unsafe) var otherThread: pthread_t?
        let group = DispatchGroup()
        let semaphore = DispatchSemaphore(value: 0)

        // Start a background thread that does work
        group.enter()
        let thread = Thread {
            otherThread = pthread_self()
            semaphore.signal()

            // Keep thread alive while profiling
            for _ in 0..<1000 {
                _ = (0..<100).reduce(0, +)
                Thread.sleep(forTimeInterval: 0.001)
            }
            group.leave()
        }
        thread.qualityOfService = .userInteractive
        thread.start()

        semaphore.wait()

        guard let targetThread = otherThread else {
            XCTFail("Failed to get other thread")
            group.wait()
            return
        }

        let profiler = TimeProfiler(
            thread: targetThread,
            interval: 0.005,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        waitForSamples(0.1)
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        if let profile = profile {
            XCTAssertGreaterThan(profile.samples.count, 0, "Should capture samples from other thread")
        }

        // Wait for the thread to complete
        group.wait()
    }

    // MARK: - Expected Sample Interval Tests

    func testExpectedSampleInterval() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.02,  // 20ms
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        Thread.sleep(forTimeInterval: 0.05)
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        guard let profile = profile else { return }

        XCTAssertEqual(profile.expectedSampleIntervalNs, 20_000_000, "Expected sample interval should be 20ms")
    }

    // MARK: - Start/Stop Cycling Tests

    func testStartStopCycling() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        for _ in 0..<3 {
            XCTAssertFalse(profiler.isRunning)

            let id = profiler.beginProfile(named: "test")
            XCTAssertTrue(profiler.isRunning)

            Thread.sleep(forTimeInterval: 0.02)

            let profile = profiler.endProfile(id: id)
            XCTAssertFalse(profiler.isRunning)
            XCTAssertNotNil(profile)
        }
    }

    // MARK: - Profile Isolation Tests

    func testSequentialProfilesAreIsolated() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.01,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        // First profile
        let id1 = profiler.beginProfile(named: "test")
        Thread.sleep(forTimeInterval: 0.05)
        let profile1 = profiler.endProfile(id: id1)

        // Small gap between profiles
        Thread.sleep(forTimeInterval: 0.02)

        // Second profile
        let id2 = profiler.beginProfile(named: "test")
        Thread.sleep(forTimeInterval: 0.05)
        let profile2 = profiler.endProfile(id: id2)

        guard let p1 = profile1, let p2 = profile2 else {
            XCTFail("Both profiles should exist")
            return
        }

        XCTAssertNotEqual(p1.id, p2.id, "Profile IDs should be different")
        XCTAssertGreaterThan(p2.startTimestampNs, p1.endTimestampNs, "Second profile should start after first ends")
    }

    // MARK: - Overlapping Profiles Tests

    func testOverlappingProfilesGetDifferentSamples() throws {
        #if os(watchOS)
            throw XCTSkip("watchOS does not support backtrace capture")
        #endif

        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,
            retentionSeconds: 10
        )
        drainSamplesAfterTest(profiler)

        // Start first profile
        let id1 = profiler.beginProfile(named: "test")
        waitForSamples(0.05)

        // Start second profile while first is still running
        let id2 = profiler.beginProfile(named: "test")
        waitForSamples(0.05)

        // End first profile
        let profile1 = profiler.endProfile(id: id1)
        waitForSamples(0.05)

        // End second profile
        let profile2 = profiler.endProfile(id: id2)

        guard let p1 = profile1, let p2 = profile2 else {
            XCTFail("Both profiles should exist")
            return
        }

        // Second profile started later, so should have fewer samples from overlap period
        // but more total duration
        XCTAssertGreaterThan(p1.samples.count, 0)
        XCTAssertGreaterThan(p2.samples.count, 0)

        // Profile 2 should have started after profile 1
        XCTAssertGreaterThan(p2.startTimestampNs, p1.startTimestampNs)

        // Profile 2 should have ended after profile 1
        XCTAssertGreaterThan(p2.endTimestampNs, p1.endTimestampNs)
    }

    // MARK: - Profile Name Tests

    func testProfileNameIsCaptured() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "MyOperation")
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        XCTAssertEqual(profile?.name, "MyOperation")
    }

    func testProfileNameWithEmptyString() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "")
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        XCTAssertEqual(profile?.name, "")
    }

    func testProfileNameWithSpecialCharacters() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)
        let specialName = "Test/Profile:With-Special_Characters.123"

        let id = profiler.beginProfile(named: specialName)
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        XCTAssertEqual(profile?.name, specialName)
    }

    // MARK: - Profile Thread Tests

    func testProfileThreadIsCaptured() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        XCTAssertNotEqual(profile?.thread, 0, "Thread should be a valid Mach thread port")
    }

    func testProfileThreadMatchesProfilerThread() {
        let currentThread = pthread_self()
        let expectedMachThread = pthread_mach_thread_np(currentThread)
        let profiler = TimeProfiler(thread: currentThread)
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        let profile = profiler.endProfile(id: id)

        XCTAssertNotNil(profile)
        XCTAssertEqual(profile?.thread, expectedMachThread, "Profile thread should match the profiler's target thread")
    }

    // MARK: - Write Report Tests

    func testProfileMonitorIDMatchesTheReportWireFormat() {
        // The monitor id doubles as the report's crash.error.type and its section key; the
        // report model decodes CrashError.profile from the exact string "profile". Renaming
        // the id silently breaks profile-report decoding.
        XCTAssertEqual(ProfileMonitor.id, "profile")
    }

    func testProfileMonitorIsEnabledAfterSelfRegistration() {
        // The profiler registers itself lazily, long after install ran the bulk enable pass,
        // and kscm_addPluginMonitor registers without enabling. Before it enabled itself the flag
        // stayed false for the process lifetime, so every hook the registry gates on
        // isEnabled (notifyPost*, addContextualInfoToEvent) silently skipped the profiler.
        XCTAssertTrue(ProfileMonitor.shared.isEnabled)
    }

    func testWriteReportCanBeCalled() {
        let profiler = TimeProfiler(thread: pthread_self())
        drainSamplesAfterTest(profiler)

        let id = profiler.beginProfile(named: "test")
        Thread.sleep(forTimeInterval: 0.02)

        let profile = profiler.endProfile(id: id)
        XCTAssertNotNil(profile)

        // writeReport() throws in tests when KSCrash is not installed,
        // but it should be callable without crashing
        _ = try? profile?.writeReport()
    }

    func testMultipleProfilesCanCallWriteReport() {
        let profiler = TimeProfiler(
            thread: pthread_self(),
            interval: 0.005,
            retentionSeconds: 5
        )
        drainSamplesAfterTest(profiler)

        // Start and end multiple profiles quickly
        let id1 = profiler.beginProfile(named: "profile1")
        Thread.sleep(forTimeInterval: 0.01)
        let profile1 = profiler.endProfile(id: id1)

        let id2 = profiler.beginProfile(named: "profile2")
        Thread.sleep(forTimeInterval: 0.01)
        let profile2 = profiler.endProfile(id: id2)

        let id3 = profiler.beginProfile(named: "profile3")
        Thread.sleep(forTimeInterval: 0.01)
        let profile3 = profiler.endProfile(id: id3)

        // writeReport() throws in tests when KSCrash is not installed,
        // but it should be callable without crashing
        _ = try? profile1?.writeReport()
        _ = try? profile2?.writeReport()
        _ = try? profile3?.writeReport()
    }
}

// MARK: - Monitor conformance

final class ProfileMonitorConformanceTests: XCTestCase {
    /// Runs `body` with `callbacks` standing in for the pipeline on the shared bridge, then
    /// puts back whatever the bridge had before.
    private func withStubPipeline(
        _ callbacks: KSCrash_ExceptionHandlerCallbacks, _ body: (Monitor<ProfileMonitor>) throws -> Void
    ) rethrows {
        let bridge = ProfileMonitor.shared
        let savedCallbacks = bridge.callbacks
        defer {
            if var callbacks = savedCallbacks {
                withUnsafeMutablePointer(to: &callbacks) {
                    bridge.api.pointee.`init`($0, bridge.api.pointee.context)
                }
            } else {
                bridge.api.pointee.`init`(nil, bridge.api.pointee.context)
            }
        }
        var callbacks = callbacks
        withUnsafeMutablePointer(to: &callbacks) {
            bridge.api.pointee.`init`($0, bridge.api.pointee.context)
        }
        try body(bridge)
    }

    private func makeProfile(named name: String) -> TimeProfile {
        TimeProfile(
            id: UUID(), name: name, thread: pthread_mach_thread_np(pthread_self()),
            startTime: Date(), startTimestampNs: 0, endTimestampNs: 1,
            expectedSampleIntervalNs: 1, samples: []
        )
    }

    func testWriteReportDoesNotUseProfiledThreadAsExceptionSubject() throws {
        var callbacks = KSCrash_ExceptionHandlerCallbacks()
        callbacks.notify = { subjectThread, requirements in
            // A sampled thread may be handling another report. Naming it here would
            // make the profiler's independent report look like that handler recrashed.
            XCTAssertEqual(subjectThread, thread_t(MACH_PORT_NULL))
            XCTAssertEqual(requirements.isFatal, 0)
            let context = UnsafeMutablePointer<KSCrash_MonitorContext>.allocate(capacity: 1)
            context.initialize(to: KSCrash_MonitorContext())
            return context
        }
        callbacks.handleWithResult = { context, result, finalize in
            defer {
                context?.deinitialize(count: 1)
                context?.deallocate()
            }
            XCTAssertTrue(finalize)
            XCTAssertEqual(context?.pointee.omitBinaryImages, true)
            guard let result else { return }
            withUnsafeMutableBytes(of: &result.pointee.path) { bytes in
                let path = bytes.bindMemory(to: CChar.self)
                _ = strlcpy(path.baseAddress!, "/tmp/kscrash-profile-report.json", path.count)
            }
        }

        let profile = makeProfile(named: "report-subject")
        XCTAssertNotEqual(profile.thread, thread_t(MACH_PORT_NULL))
        try withStubPipeline(callbacks) { bridge in
            // A URL proves the write reached both callbacks. Written through the bridge
            // directly: the stub callbacks stand in for an install this test does not
            // perform, and writeReport() throws without one.
            XCTAssertEqual(
                try profile._writeReport(through: bridge), URL(fileURLWithPath: "/tmp/kscrash-profile-report.json"))
        }
    }

    func testWriteReportThrowsNotInstalledBeforeInstall() throws {
        try XCTSkipIf(
            kscrash_isInstalled(),
            "Another suite in this process installed KSCrash first; only a run without an install reaches this path.")
        XCTAssertThrowsError(try makeProfile(named: "before-install").writeReport()) {
            XCTAssertEqual($0 as? ProfileReportError, .notInstalled)
        }
    }

    func testWriteReportThrowsRefusedWhenThePipelineRefuses() throws {
        var callbacks = KSCrash_ExceptionHandlerCallbacks()
        callbacks.notify = { _, _ in nil }
        try withStubPipeline(callbacks) { bridge in
            XCTAssertThrowsError(try makeProfile(named: "refused")._writeReport(through: bridge)) {
                XCTAssertEqual($0 as? ProfileReportError, .refused)
            }
        }
    }

    func testWriteReportThrowsNotWrittenWhenThePipelineWritesNothing() throws {
        var callbacks = KSCrash_ExceptionHandlerCallbacks()
        callbacks.notify = { _, _ in
            let context = UnsafeMutablePointer<KSCrash_MonitorContext>.allocate(capacity: 1)
            context.initialize(to: KSCrash_MonitorContext())
            return context
        }
        // Leaves the result empty: no report ID and no path.
        callbacks.handleWithResult = { context, _, _ in
            context?.deinitialize(count: 1)
            context?.deallocate()
        }
        try withStubPipeline(callbacks) { bridge in
            XCTAssertThrowsError(try makeProfile(named: "not-written")._writeReport(through: bridge)) {
                XCTAssertEqual($0 as? ProfileReportError, .notWritten)
            }
        }
    }

    func testTheProfilerDeclaresItWritesAReportSection() {
        // ProfileMonitor's whole job on the monitor layer is its report section, and that
        // callback only runs because the type conforms to ReportSectionWriting. Dropping the
        // conformance leaves the method behind as dead code and the hook NULL, which no other
        // profiler test would notice: none of them write a report.
        XCTAssertNotNil(ProfileMonitor.shared.api.pointee.writeInReportSection)
    }
}
