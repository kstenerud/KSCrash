//
//  ProfileReportTests.swift
//
//  Created by Alexander Cohen on 2026-11-30.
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

import Foundation
import KSCrashProfiler
import KSCrashReportModel
import XCTest

@testable import KSCrash

/// A profile written as a report, through a real install. Here rather than with the profiler's
/// own tests because the process has one install and this suite's is the one they share (see
/// .claude/rules/testing.md).
final class ProfileReportTests: XCTestCase {
    override func setUpWithError() throws {
        try TestInstall.ensure()
    }

    private func writtenProfile(named name: String) throws -> (TimeProfile, Report) {
        let profiler = TimeProfiler(thread: pthread_self(), interval: 0.002)
        let profileID = profiler.beginProfile(named: name)
        let end = Date().addingTimeInterval(0.1)
        var x = 0.0
        while Date() < end { x += sin(x + 1) }
        let profile = try XCTUnwrap(profiler.endProfile(id: profileID))
        let reportID = try profile.writeReport()
        let report = try XCTUnwrap(try XCTUnwrap(KSCrash.makeStore()).report(reportID))
        XCTAssertEqual(report.report.id, reportID)
        return (profile, report)
    }

    func test_aProfileIsStoredAsAProfileReport() throws {
        let (profile, report) = try writtenProfile(named: "stored")
        XCTAssertEqual(report.crash.error.type, .profile)
        XCTAssertEqual(report.report.monitorId, "profile")
        XCTAssertEqual(report.crash.error.isFatal, false)
        XCTAssertEqual(report.report.runId, KSCrash.shared.runID)

        let section = try XCTUnwrap(report.crash.error.profile)
        XCTAssertEqual(section.name, "stored")
        XCTAssertEqual(section.id, profile.id.uuidString)
        XCTAssertEqual(section.truncatedCount, profile.truncatedSampleCount)
        XCTAssertEqual(section.threads.first?.samples.count, profile.samples.count)
        // watchOS does not support backtrace capture, so a profile there holds no samples.
        #if !os(watchOS)
            XCTAssertFalse(profile.samples.isEmpty, "the profile sampled this thread while it spun")
            XCTAssertFalse(section.frames.isEmpty)
        #endif
    }

    func test_aProfileReportIsAboutThisProcessAndIsStitchedWhenWritten() throws {
        let (_, report) = try writtenProfile(named: "stitched")
        XCTAssertEqual(report.report.finalized, true)
        XCTAssertNotNil(report.system)
        XCTAssertNil(report.binaryImages, "frames name their images, so the image list is left out")
        XCTAssertNil(report.crash.error.userReported)
    }
}
