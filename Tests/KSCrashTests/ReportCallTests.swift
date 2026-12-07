//
//  ReportCallTests.swift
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
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import XCTest

@testable import KSCrash

extension ReportWriterID {
    fileprivate static let tests: ReportWriterID = "com.kscrash.tests.writer"
}

private final class BuiltReport {
    var bytes: Data?
}

final class ReportCallTests: XCTestCase {
    private let kind = CrashErrorType.unknown("report_call_test")

    override func setUpWithError() throws {
        try TestInstall.ensure()
    }

    private func reportIDs() throws -> Set<Report.ID> {
        Set(try Store.listReportIDs(in: TestInstall.configuration.locations.reports))
    }

    private func stored(_ id: Report.ID) throws -> Report {
        try XCTUnwrap(try XCTUnwrap(KSCrash.makeStore()).report(id))
    }

    // MARK: - What the writer receives

    func test_snapshot_handsTheWriterAReportAboutThisProcess() throws {
        var received: Report?
        try KSCrash.shared.report(kind, id: .tests) { received = $0 }
        let report = try XCTUnwrap(received)
        XCTAssertEqual(report.crash.error.type, kind)
        XCTAssertEqual(report.report.monitorId, ReportWriterID.tests.rawValue)
        XCTAssertEqual(report.report.runId, KSCrash.shared.runID)
        XCTAssertNotNil(report.process, "a snapshot captures the process state")
        XCTAssertNotNil(report.binaryImages, "a snapshot captures the loaded images")
        XCTAssertNil(report.crash.error.userReported, "the report is the writer's, not a user exception")
        XCTAssertEqual(report.crash.error.isFatal, false)
    }

    func test_snapshot_neverCapturesWhatTheWriterOmits() throws {
        var received: Report?
        try KSCrash.shared.report(kind, id: .tests, capturing: .snapshot(omitting: .binaryImages)) { received = $0 }
        let report = try XCTUnwrap(received)
        XCTAssertNil(report.binaryImages, "the writer is handed a report with no image list")
        XCTAssertNotNil(report.process, "the rest of the snapshot is captured")
        XCTAssertNotNil(report.system)
    }

    func test_identity_handsTheWriterOnlyTheReportsIdentity() throws {
        var received: Report?
        try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { received = $0 }
        let report = try XCTUnwrap(received)
        XCTAssertEqual(report.crash.error.type, kind)
        XCTAssertEqual(report.report.monitorId, ReportWriterID.tests.rawValue)
        XCTAssertEqual(report.report.runId, KSCrash.shared.runID)
        XCTAssertNotNil(report.report.timestamp)
        XCTAssertNil(report.process)
        XCTAssertNil(report.system)
        XCTAssertNil(report.binaryImages)
        XCTAssertNil(report.crash.threads)
        XCTAssertNil(report.crash.error.isFatal, "nothing is said about the event until the writer says it")
    }

    // MARK: - What is stored

    func test_theCompletedReportIsStoredUnderTheReturnedID() throws {
        let before = try reportIDs()
        let id = try KSCrash.shared.report(kind, id: .tests) { report in
            report.crash.error.reason = "completed by the writer"
        }
        XCTAssertEqual(try reportIDs().subtracting(before), [id])
        let report = try stored(id)
        XCTAssertEqual(report.report.id, id)
        XCTAssertEqual(report.crash.error.type, kind)
        XCTAssertEqual(report.crash.error.reason, "completed by the writer")
        XCTAssertEqual(report.report.monitorId, ReportWriterID.tests.rawValue)
    }

    func test_aReportWhoseIDTheWriterReplacedIsNotStored() throws {
        let other = try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { _ in }
        let before = try reportIDs()
        XCTAssertThrowsError(
            try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { report in
                report.report = ReportInfo(id: other)
                report.crash.error.reason = "second"
            }
        ) {
            XCTAssertEqual($0 as? ReportError, .identityChanged)
        }
        XCTAssertEqual(try reportIDs(), before)
        XCTAssertNil(try stored(other).crash.error.reason, "the other report was not replaced")
    }

    func test_aReportWhoseWriterIDTheWriterReplacedIsNotStored() throws {
        for capture in [ReportCapture.identity, .snapshot()] {
            let before = try reportIDs()
            XCTAssertThrowsError(
                try KSCrash.shared.report(kind, id: .tests, capturing: capture) { report in
                    report.report.monitorId = "System"
                }
            ) {
                XCTAssertEqual($0 as? ReportError, .identityChanged, "\(capture)")
            }
            XCTAssertEqual(try reportIDs(), before, "\(capture)")
        }
    }

    func test_aReportLargerThanTheStoreReadsBackIsNotStored() throws {
        // The store reads back at most 20,000,000 bytes of a report.
        let reason = String(repeating: "x", count: 20_000_001)
        for capture in [ReportCapture.identity, .snapshot()] {
            let before = try reportIDs()
            XCTAssertThrowsError(
                try KSCrash.shared.report(kind, id: .tests, capturing: capture) { report in
                    report.crash.error.reason = reason
                }
            ) {
                XCTAssertEqual($0 as? ReportError, .notStored, "\(capture)")
            }
            XCTAssertEqual(try reportIDs(), before, "\(capture)")
        }
    }

    func test_aDeeplyNestedReportUnderTheLimitIsStoredWhole() throws {
        // A few megabytes as built, but every frame sits seven containers deep: indented on
        // disk, the file would be several times larger than what the store reads back.
        let frames = Array(repeating: StackFrame(instructionAddr: 1), count: 250_000)
        let thread = Report.Thread(
            backtrace: KSCrashReportModel.Backtrace(contents: frames), crashed: false, currentThread: true, index: 0)
        for capture in [ReportCapture.identity, .snapshot()] {
            let id = try KSCrash.shared.report(kind, id: .tests, capturing: capture) { report in
                report.crash.threads = [thread]
            }
            let store = try XCTUnwrap(KSCrash.makeStore())
            defer { try? store.removeReport(id) }
            let report = try XCTUnwrap(try store.report(id), "\(capture)")
            XCTAssertEqual(report.crash.threads?.first?.backtrace?.contents.count, frames.count, "\(capture)")
        }
    }

    func test_aReportAskedForWhileAReportIsBeingCompletedIsRefused() throws {
        var nested: Error?
        let wasHandlingFatal = kscm_testcode_isHandlingFatalException()
        let id = try KSCrash.shared.report(kind, id: .tests) { _ in
            XCTAssertThrowsError(try KSCrash.shared.report(kind, id: .tests) { _ in }) { nested = $0 }
        }
        XCTAssertEqual(nested as? ReportError, .refused)
        XCTAssertEqual(
            kscm_testcode_isHandlingFatalException(), wasHandlingFatal, "the refused call is not taken for a crash")
        let report = try stored(id)
        XCTAssertEqual(report.crash.error.isFatal, false, "the outer report is stored as written")
        XCTAssertEqual(report.report.finalized, true)
    }

    func test_aSnapshotUnderAMonitorsIDGetsNoSectionFromThatMonitor() throws {
        // The shared install registers a monitor under this id that writes a section for its
        // own events.
        let monitorID = "KSCrashTestsPlugin"
        let id = try KSCrash.shared.report(kind, id: ReportWriterID(monitorID)) { _ in }
        let report = try stored(id)
        XCTAssertEqual(report.report.monitorId, monitorID)
        XCTAssertEqual(report.crash.error.type, kind)
        XCTAssertNil(report.crash.error.monitorData, "the monitor raised no event, so it writes no section")
    }

    func test_aMonitorCanReportWhileTheInstallIsStillGoing() {
        // The shared install's plugin tries the call from its run-context callback.
        XCTAssertEqual(
            installTimeReportOutcome, KSCrashReportOutcomeNotStored,
            "the call is taken during the install; nothing is stored only because the writer gives up")
    }

    func test_aSnapshotIsStitchedWhenItIsWritten() throws {
        let id = try KSCrash.shared.report(kind, id: .tests) { _ in }
        let report = try stored(id)
        XCTAssertEqual(report.report.finalized, true)
    }

    func test_anIdentityReportKeepsWhatTheWriterSaidAboutFinalizing() throws {
        let id = try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { report in
            report.report.finalized = true
            report.crash.error.isFatal = true
            report.crash.error.isCleanExit = false
        }
        let report = try stored(id)
        XCTAssertEqual(report.report.finalized, true)
        XCTAssertEqual(report.crash.error.isFatal, true, "a report may describe a fatal event")
        XCTAssertNil(report.system, "a finalized report is not stitched again")
    }

    // MARK: - The app's did-write callback

    func test_aSnapshotIsAnnouncedOnceItIsStored() throws {
        didWriteWitness = nil
        var announcedInsideTheWriter: String?
        let id = try KSCrash.shared.report(kind, id: .tests) { _ in announcedInsideTheWriter = didWriteWitness }
        XCTAssertNil(announcedInsideTheWriter, "nothing is in the store while the writer runs")
        XCTAssertEqual(didWriteWitness.flatMap(Report.ID.init), id)
    }

    func test_aSnapshotTheWriterGaveUpOnIsNotAnnounced() throws {
        struct Stop: Error {}
        didWriteWitness = nil
        XCTAssertThrowsError(try KSCrash.shared.report(kind, id: .tests) { _ in throw Stop() })
        XCTAssertNil(didWriteWitness)
    }

    func test_anIdentityReportIsNotAnnounced() throws {
        didWriteWitness = nil
        let id = try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { _ in }
        XCTAssertNotEqual(didWriteWitness.flatMap(Report.ID.init), id)
    }

    func test_nothingIsStoredWhenTheWriterThrows() throws {
        struct Stop: Error {}
        let before = try reportIDs()
        XCTAssertThrowsError(try KSCrash.shared.report(kind, id: .tests) { _ in throw Stop() }) {
            XCTAssertTrue($0 is Stop)
        }
        XCTAssertThrowsError(try KSCrash.shared.report(kind, id: .tests, capturing: .identity) { _ in throw Stop() })
        XCTAssertEqual(try reportIDs(), before)
    }

    // MARK: - What is refused

    func test_aBuiltInMonitorsIDIsRefused() throws {
        for capture in [ReportCapture.snapshot(), .identity] {
            // A monitor every platform has: Signal and MachException are not there on some.
            XCTAssertThrowsError(try KSCrash.shared.report(kind, id: "System", capturing: capture) { _ in }) {
                XCTAssertEqual($0 as? ReportError, .invalidArgument)
            }
            XCTAssertThrowsError(try KSCrash.shared.report(kind, id: "", capturing: capture) { _ in }) {
                XCTAssertEqual($0 as? ReportError, .invalidArgument)
            }
        }
    }

    func test_anEmptyErrorTypeIsRefused() throws {
        XCTAssertThrowsError(try KSCrash.shared.report(.unknown(""), id: .tests) { _ in }) {
            XCTAssertEqual($0 as? ReportError, .invalidArgument)
        }
    }

    // MARK: - The model covers what is captured

    /// The writer receives the report as the model and the model is what gets stored, so a key
    /// the capture writes and the model does not know would be dropped without a trace.
    func test_theModelKeepsEveryKeyACaptureWrites() throws {
        for snapshot in [true, false] {
            // Only the report as built is wanted, so the completion keeps it and stores nothing.
            let built = BuiltReport()
            let keep: KSCrashReportCompletion = { report, length, _, context in
                guard let report, let context else { return false }
                Unmanaged<BuiltReport>.fromOpaque(context).takeUnretainedValue().bytes =
                    Data(bytes: report, count: length)
                return false
            }
            let context = Unmanaged.passUnretained(built).toOpaque()
            let outcome =
                snapshot
                ? kscrash_reportSnapshot(ReportWriterID.tests.rawValue, kind.rawValue, [], keep, context)
                : kscrash_reportIdentity(ReportWriterID.tests.rawValue, kind.rawValue, keep, context)
            XCTAssertEqual(outcome, KSCrashReportOutcomeNotStored)
            let captured = try XCTUnwrap(built.bytes)
            let model = try JSONEncoder().encode(JSONDecoder().decode(Report.self, from: captured))
            let before = keyPaths(try JSONSerialization.jsonObject(with: captured))
            let after = keyPaths(try JSONSerialization.jsonObject(with: model))
            XCTAssertEqual(before.subtracting(after), [], "keys the model dropped (snapshot: \(snapshot))")
            XCTAssertFalse(before.isEmpty)
        }
    }

    private func keyPaths(_ value: Any, under prefix: String = "") -> Set<String> {
        if let object = value as? [String: Any] {
            return object.reduce(into: Set<String>()) { paths, member in
                let path = prefix + "." + member.key
                paths.insert(path)
                paths.formUnion(keyPaths(member.value, under: path))
            }
        }
        if let array = value as? [Any] {
            return array.reduce(into: Set<String>()) { $0.formUnion(keyPaths($1, under: prefix + "[]")) }
        }
        return []
    }
}
