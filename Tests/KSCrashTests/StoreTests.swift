//
//  StoreTests.swift
//
//  Created by Alexander Cohen on 2026-08-09.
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

import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import KSCrashSwiftCore
import KSCrashTestTools
import XCTest

@testable import KSCrash

final class StoreTests: XCTestCase {

    func test_reportFilename_grammarIsTheCStores() {
        let digits = String(repeating: "1", count: 20)
        XCTAssertEqual(
            Store.ReportFilename.reportID(in: digits + "-4c1b2f3e-0000-4000-8000-000000000001.json"),
            Report.ID("4c1b2f3e-0000-4000-8000-000000000001"))
        // The C parser is the single authority: only canonical lowercase ids
        // name a report, and anything else in the directory is not one.
        XCTAssertNil(Store.ReportFilename.reportID(in: digits + "-4C1B2F3E-0000-4000-8000-000000000001.json"))
        XCTAssertNil(Store.ReportFilename.reportID(in: "notareport.json"))
        XCTAssertNil(Store.ReportFilename.reportID(in: digits + "-4c1b2f3e-0000-4000-8000-000000000001.jso"))
    }

    func test_listReportIDs_missingDirectory_isEmpty() throws {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("StoreTests-NoReports-\(UUID().uuidString)")
        XCTAssertEqual(try Store.listReportIDs(in: missing), [])
    }

    // Every API's way of saying a file is not there is one answer for the store.
    func test_isNoSuchFile_coversEachWayAMissingFileIsReported() {
        XCTAssertTrue(Store.isNoSuchFile(CocoaError(.fileNoSuchFile)))
        XCTAssertTrue(Store.isNoSuchFile(CocoaError(.fileReadNoSuchFile)))
        XCTAssertTrue(Store.isNoSuchFile(POSIXError(.ENOENT)))
        XCTAssertFalse(Store.isNoSuchFile(CocoaError(.fileReadNoPermission)))
        XCTAssertFalse(Store.isNoSuchFile(POSIXError(.EACCES)))
    }

    private var runsDirectory: URL!
    private var sidecarsDirectory: URL!

    override func setUpWithError() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("StoreTests-\(UUID().uuidString)")
        runsDirectory = base.appendingPathComponent("Runs")
        sidecarsDirectory = base.appendingPathComponent("RunSidecars")
        try FileManager.default.createDirectory(at: runsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sidecarsDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: runsDirectory.deletingLastPathComponent())
    }

    // MARK: - Helpers

    private func makeStore(liveRunID: RunSummary.ID? = nil) -> Store {
        Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            liveRunID: liveRunID
        )
    }

    private func snapshotRuns(liveRunID: RunSummary.ID? = nil) throws -> [Run] {
        try makeStore(liveRunID: liveRunID).snapshotRuns()
    }

    private func summary(at index: Int = 0) throws -> RunSummary? {
        let store = makeStore()
        return try store.summary(of: store.snapshotRuns()[index])
    }

    @discardableResult
    private func writeSummary(_ summary: RunSummary, startNs: UInt64) throws -> URL {
        try KSCrashTests.writeSummary(summary, startNs: startNs, in: runsDirectory)
    }

    private func writeSessions(runID: String, cuts: [(perceptible: Bool, user: String?)]) {
        let writer = kssw_open(runsDirectory.appendingPathComponent("\(testRunID(runID)).sessions").path)
        for cut in cuts {
            kssw_update(writer, cut.perceptible, cut.user)
            usleep(2000)  // space session starts so start times strictly increase
        }
        kssw_close(writer)
    }

    private func writeUserInfo(runID: String, _ populate: (OpaquePointer) -> Void) throws {
        let directory = sidecarsDirectory.appendingPathComponent(testRunID(runID).description)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var config = KSKVSConfig(initialCapacity: 4096)
        let store = kskvs_create(
            directory.appendingPathComponent(KSCRS_USERINFO_RUN_SIDECAR_FILENAME).path, KSKVSModeReadWriteCreate,
            &config, nil)
        XCTAssertNotNil(store)
        populate(store!)
        kskvs_destroy(store)
    }

    // MARK: - Snapshot

    func test_runs_missingDirectory_isEmpty() throws {
        try FileManager.default.removeItem(at: runsDirectory)
        XCTAssertEqual(try snapshotRuns().count, 0)
    }

    func test_runs_missingSidecarsDirectory_isEmptyNotAnError() throws {
        try writeSummary(makeSummary(runID: "NOSIDE"), startNs: 100)
        try FileManager.default.removeItem(at: sidecarsDirectory)
        let runs = try snapshotRuns()
        XCTAssertEqual(runs.count, 1)
        XCTAssertNil(runs[0].sidecarDirectory)
    }

    func test_runs_throwsWhenSidecarsDirectoryUnreadable() throws {
        try writeSummary(makeSummary(runID: "ANY"), startNs: 100)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sidecarsDirectory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sidecarsDirectory.path)
        }
        // Unreadable is a broken store, not "no sidecars": mistaking it for
        // absence would deliver pending summaries without their metadata and
        // let reclaim drop the still-present sidecars.
        XCTAssertThrowsError(try snapshotRuns())
    }

    func test_runs_ordersNewestFirst() throws {
        try writeSummary(makeSummary(runID: "AAA"), startNs: 100)
        try writeSummary(makeSummary(runID: "BBB"), startNs: 300)
        try writeSummary(makeSummary(runID: "CCC"), startNs: 200)

        let runs = try snapshotRuns()
        XCTAssertEqual(runs.map(\.runID), [testRunID("BBB"), testRunID("CCC"), testRunID("AAA")])
    }

    func test_runs_corruptTimestampSaturatesNewest_insteadOfWrapping() throws {
        try writeSummary(makeSummary(runID: "HONEST"), startNs: 100)
        // Non-writer-named, so ordering falls back to the decoded timestamp;
        // Int64.max * 1e6 would wrap far below any honest key.
        try Data(#"{"run_id": "\#(testRunID("CORRUPT"))", "started_at_ms": 9223372036854775807}"#.utf8)
            .write(to: runsDirectory.appendingPathComponent("foreign.run"))

        let runs = try snapshotRuns()
        XCTAssertEqual(runs.map(\.runID), [testRunID("CORRUPT"), testRunID("HONEST")])
    }

    func test_runs_groupsArtifactsByRunID() throws {
        let runID = "11111111-2222-3333-4444-555555555555"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, nil)])
        try writeUserInfo(runID: runID) { kskvs_setString($0, "k", "v") }

        let runs = try snapshotRuns()
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].runID, testRunID(runID))
        XCTAssertNotNil(runs[0].summaryFile)
        XCTAssertNotNil(runs[0].sessionsFile)
        XCTAssertNotNil(runs[0].sidecarDirectory)
    }

    func test_runs_includesArtifactOnlyRuns_afterSummaryRuns() throws {
        try writeSummary(makeSummary(runID: "WITHSUMMARY"), startNs: 100)
        writeSessions(runID: "ORPHAN", cuts: [(true, nil)])

        let runs = try snapshotRuns()
        XCTAssertEqual(runs.map(\.runID), [testRunID("WITHSUMMARY"), testRunID("ORPHAN")])
        XCTAssertNil(try summary(at: 1))
    }

    func test_runs_excludesLiveRun_evenArtifactOnly() throws {
        try writeSummary(makeSummary(runID: "DEAD"), startNs: 100)
        try writeSummary(makeSummary(runID: "LIVE"), startNs: 200)
        writeSessions(runID: "LIVEORPHAN", cuts: [(true, nil)])

        XCTAssertEqual(
            try snapshotRuns(liveRunID: testRunID("LIVE")).map(\.runID), [testRunID("DEAD"), testRunID("LIVEORPHAN")])
        XCTAssertEqual(
            try snapshotRuns(liveRunID: testRunID("LIVEORPHAN")).map(\.runID), [testRunID("LIVE"), testRunID("DEAD")])
    }

    func test_runs_skipsCorruptAndRunIDLessSummaries() throws {
        try Data("not json".utf8).write(to: runsDirectory.appendingPathComponent("0000000000000000050.run"))
        try Data(#"{"run_id": ""}"#.utf8).write(to: runsDirectory.appendingPathComponent("0000000000000000100.run"))
        try writeSummary(makeSummary(runID: "GOOD"), startNs: 200)

        let runs = try snapshotRuns()
        XCTAssertEqual(runs.map(\.runID), [testRunID("GOOD")])
        // Skipped files stay on disk for pruning.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: runsDirectory.path).filter { $0.hasSuffix(".run") }
                .count, 3)
    }

    // MARK: - Prune

    func test_prune_deletesOldestBeyondCap() throws {
        for ns in [100, 200, 300, 400] as [UInt64] {
            try writeSummary(makeSummary(runID: "RUN\(ns)"), startNs: ns)
        }
        // Legacy unpadded filenames parse by value, so this is the oldest.
        try JSONEncoder().encode(makeSummary(runID: "LEGACY")).write(
            to: runsDirectory.appendingPathComponent("5.run"))
        try Data("x".utf8).write(to: runsDirectory.appendingPathComponent("notdigits.run"))

        let store = makeStore()
        store.pruneRunSummaries(keepingNewest: 2)

        XCTAssertEqual(try store.snapshotRuns().map(\.runID), [testRunID("RUN400"), testRunID("RUN300")])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: runsDirectory.path).sorted()
        // Oldest three writer-named files pruned; the non-writer-named file is untouched.
        XCTAssertEqual(remaining, ["0000000000000000300.run", "0000000000000000400.run", "notdigits.run"])
    }

    func test_prune_zeroCap_keepsEverything() throws {
        for ns in [100, 200, 300] as [UInt64] {
            try writeSummary(makeSummary(runID: "RUN\(ns)"), startNs: ns)
        }
        let store = makeStore()
        store.pruneRunSummaries(keepingNewest: 0)
        XCTAssertEqual(try store.snapshotRuns().count, 3)
    }

    // MARK: - Sessions merge

    func test_summary_mergesSessionRecords() throws {
        let runID = "MERGE"
        try writeSummary(makeSummary(runID: runID, endedAtMs: .max), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, nil), (true, "alice"), (false, "alice")])

        let summary = try XCTUnwrap(summary())
        let records = summary.sessions.records
        XCTAssertEqual(records.count, 3)

        XCTAssertNil(records[0].userID)
        XCTAssertEqual(records[1].userID, "alice")
        XCTAssertEqual(records[2].userID, "alice")
        XCTAssertTrue(records[0].perceptible)
        XCTAssertTrue(records[1].perceptible)
        XCTAssertFalse(records[2].perceptible)

        // Each session ends where the next begins; the open final session's end
        // comes from the run's end, floored to its start.
        XCTAssertEqual(records[0].endedAtMs, records[1].startedAtMs)
        XCTAssertEqual(records[1].endedAtMs, records[2].startedAtMs)
        XCTAssertEqual(records[2].endedAtMs, .max)
    }

    func test_summary_finalSessionEnd_flooredToItsStart() throws {
        let runID = "FLOOR"
        // A run end far in the past: the floor keeps the end at the session start.
        try writeSummary(makeSummary(runID: runID, endedAtMs: 0), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, nil)])

        let record = try XCTUnwrap(summary()?.sessions.records.first)
        XCTAssertEqual(record.endedAtMs, record.startedAtMs)
    }

    func test_summary_skipsSessionRecordWithCorruptGUID() throws {
        let runID = "CORRUPTGUID"
        try writeSummary(makeSummary(runID: runID, endedAtMs: .max), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, nil), (true, "alice")])

        // Append a raw entry whose guid is not valid UTF-8; its start must not
        // regress, so use a far-future monotonic value.
        let sessionsPath = runsDirectory.appendingPathComponent("\(testRunID(runID)).sessions").path
        var badGUID: [CChar] = [CChar(bitPattern: 0xC3), CChar(bitPattern: 0x28), 0]
        kssession_testcode_appendRawEntry(sessionsPath, UInt64.max / 2, true, &badGUID, "bob", false)

        let records = try XCTUnwrap(summary()).sessions.records
        // The corrupt record is dropped; the valid ones survive, and the last
        // valid one's end still comes from its (corrupt) successor's start,
        // not from the run's end (which would be .max here).
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[1].userID, "alice")
        XCTAssertNotEqual(records[1].endedAtMs, .max)
    }

    func test_summary_sessionUserWithoutTerminator_isTruncatedNotRejected() throws {
        let runID = "NONULUSER"
        try writeSummary(makeSummary(runID: runID, endedAtMs: .max), startNs: 100)

        let sessionsPath = runsDirectory.appendingPathComponent("\(testRunID(runID)).sessions").path
        let writer = kssw_open(sessionsPath)
        kssw_update(writer, true, nil)
        kssw_close(writer)
        kssession_testcode_appendRawEntry(
            sessionsPath, UInt64.max / 2, true, "AAAA1111-2222-3333-4444-555555555555", nil, true)

        let records = try XCTUnwrap(summary()).sessions.records
        XCTAssertEqual(records.count, 2)
        // 128 un-terminated bytes on disk; the reader's forced terminator caps
        // the user at 127 characters.
        XCTAssertEqual(records[1].userID, String(repeating: "A", count: 127))
    }

    func test_summary_unreadableSessionsFile_throwsInsteadOfShippingEmpty() throws {
        let runID = "UNREADABLE"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, "alice")])

        let sessionsPath = runsDirectory.appendingPathComponent("\(testRunID(runID)).sessions").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sessionsPath)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionsPath) }

        // Unreadable is unknown, not absent: delivering would ship empty
        // records and then destroy the intact file.
        XCTAssertThrowsError(try summary()) { error in
            XCTAssertEqual(error as? RunSummaryReadError, .stitchFailed)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionsPath)
        let records = try XCTUnwrap(summary()).sessions.records
        XCTAssertEqual(records.map(\.userID), ["alice"])
    }

    func test_summary_unreadableRunFile_throwsInsteadOfReturningNil() throws {
        let runID = testRunID("UNREADABLE-RUN")
        let summaryFile = try writeSummary(makeSummary(runID: "UNREADABLE-RUN"), startNs: 100)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: summaryFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: summaryFile.path) }

        let run = Run(runID: runID, summaryFile: summaryFile, sessionsFile: nil, sidecarDirectory: nil)
        XCTAssertThrowsError(try makeStore().summary(of: run)) { error in
            XCTAssertEqual(error as? RunSummaryReadError, .stitchFailed)
        }
    }

    func test_summary_runFileGoneSinceTheSnapshot_isNilNotAnError() throws {
        let runID = testRunID("GONE-RUN")
        let summaryFile = try writeSummary(makeSummary(runID: "GONE-RUN"), startNs: 100)
        try FileManager.default.removeItem(at: summaryFile)

        let run = Run(runID: runID, summaryFile: summaryFile, sessionsFile: nil, sidecarDirectory: nil)
        XCTAssertNil(try makeStore().summary(of: run))
    }

    func test_summary_withoutSessionsFile_keepsEmptyRecords() throws {
        try writeSummary(makeSummary(runID: "NOSESSIONS"), startNs: 100)
        let summary = try XCTUnwrap(summary())
        XCTAssertEqual(summary.sessions.records.count, 0)
    }

    // MARK: - Metadata stitch

    func test_summary_stitchesMetadataFromUserInfoSidecar() throws {
        let runID = "STITCH"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        try writeUserInfo(runID: runID) { store in
            kskvs_setString(store, "name", "alice")
            kskvs_setInt64(store, "count", -42)
            kskvs_setUInt64(store, "big", 42)
            kskvs_setDouble(store, "ratio", 0.5)
            kskvs_setBool(store, "flag", true)
            kskvs_setDate(store, "when", 1_700_000_000_000_000_000)
            kskvs_setString(store, "gone", "x")
            kskvs_removeValue(store, "gone")
            let tags = "[\"a\",\"b\"]"
            XCTAssertTrue(tags.withCString { kskvs_setJSON(store, "tags", $0, strlen($0)) })
            let bad = "{broken"
            XCTAssertTrue(bad.withCString { kskvs_setJSON(store, "bad", $0, strlen($0)) })
        }

        let metadata = try XCTUnwrap(summary()?.metadata)
        XCTAssertEqual(metadata.value(forKey: "name", as: String.self), "alice")
        XCTAssertEqual(metadata.value(forKey: "count", as: Int64.self), -42)
        XCTAssertEqual(metadata.value(forKey: "big", as: UInt64.self), 42)
        XCTAssertEqual(metadata.value(forKey: "ratio", as: Double.self), 0.5)
        XCTAssertEqual(metadata.value(forKey: "flag", as: Bool.self), true)
        XCTAssertEqual(
            try XCTUnwrap(metadata.value(forKey: "when", as: Date.self)).timeIntervalSince1970,
            1_700_000_000, accuracy: 0.001)
        XCTAssertFalse(metadata.contains("gone"))
        XCTAssertEqual(metadata.value(forKey: "tags", as: [String].self), ["a", "b"])
        XCTAssertFalse(metadata.contains("bad"), "undecodable JSON bytes drop the entry")
    }

    func test_summary_metadata_dateMatchesUserInfoDateConversion() throws {
        let runID = "DATEMATCH"
        try writeSummary(makeSummary(runID: runID), startNs: 100)

        // Write with the exact conversion the metadata date setter uses.
        let original = Date(timeIntervalSince1970: 1_723_222_222.123456)
        let storedNs = Int64(original.timeIntervalSince1970 * 1e9)
        try writeUserInfo(runID: runID) { kskvs_setDate($0, "when", storedNs) }

        let stitched = try XCTUnwrap(summary()?.metadata?.value(forKey: "when", as: Date.self))
        // Identical to what the report userInfo stitch produces for the same key.
        XCTAssertEqual(stitched, Date(timeIntervalSince1970: Double(storedNs) / 1e9))
        XCTAssertEqual(stitched.timeIntervalSince1970, original.timeIntervalSince1970, accuracy: 1e-6)
    }

    func test_summary_metadata_nilWhenSidecarNetsEmpty() throws {
        let runID = "EMPTYBAG"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        try writeUserInfo(runID: runID) { store in
            kskvs_setString(store, "k", "v")
            kskvs_removeValue(store, "k")
        }
        let summary = try XCTUnwrap(summary())
        XCTAssertNil(summary.metadata)
    }

    func test_summary_metadata_nilWithoutSidecar() throws {
        try writeSummary(makeSummary(runID: "BARE"), startNs: 100)
        let summary = try XCTUnwrap(summary())
        XCTAssertNil(summary.metadata)
    }

    func test_summary_corruptUserInfoSidecar_deliversWithoutMetadata() throws {
        let runID = "TORNMETA"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        let directory = sidecarsDirectory.appendingPathComponent(testRunID(runID).description)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(KSCRS_USERINFO_RUN_SIDECAR_FILENAME)

        // A crash before the header write leaves a short file; no later read
        // can recover anything, so the summary still delivers.
        try Data([0x00, 0x01]).write(to: path)
        XCTAssertNil(try XCTUnwrap(summary()).metadata)

        // A crash after ftruncate but before the header write leaves a full
        // page of zeros (bad magic); same outcome.
        try Data(repeating: 0, count: 4096).write(to: path)
        XCTAssertNil(try XCTUnwrap(summary()).metadata)
    }

    func test_summary_unreadableUserInfoSidecar_throwsInsteadOfDroppingMetadata() throws {
        let runID = "LOCKEDMETA"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        try writeUserInfo(runID: runID) { kskvs_setString($0, "k", "v") }

        let path = sidecarsDirectory.appendingPathComponent(testRunID(runID).description)
            .appendingPathComponent(KSCRS_USERINFO_RUN_SIDECAR_FILENAME).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        // Unreadable is unknown, not absent: delivering would ship the
        // summary without its metadata and then delete the intact `.run`.
        XCTAssertThrowsError(try summary()) { error in
            XCTAssertEqual(error as? RunSummaryReadError, .stitchFailed)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let metadata = try XCTUnwrap(summary()?.metadata)
        XCTAssertEqual(metadata.value(forKey: "k", as: String.self), "v")
    }

    // MARK: - Ownership

    func test_removeSummary_runFileAlreadyGone_isNotAnError() throws {
        try writeSummary(makeSummary(runID: "GONE"), startNs: 100)
        let store = makeStore()
        let run = try store.snapshotRuns()[0]
        try FileManager.default.removeItem(at: try XCTUnwrap(run.summaryFile))

        XCTAssertNoThrow(try store.removeSummary(of: run))
    }

    func test_removeSummary_leavesSharedFilesAlone() throws {
        let runID = "OWNED"
        try writeSummary(makeSummary(runID: runID), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, nil)])
        try writeUserInfo(runID: runID) { kskvs_setString($0, "k", "v") }

        let store = makeStore()
        let run = try store.snapshotRuns()[0]
        try store.removeSummary(of: run)

        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(run.summaryFile).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(run.sessionsFile).path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: try XCTUnwrap(run.sidecarDirectory).appendingPathComponent(KSCRS_USERINFO_RUN_SIDECAR_FILENAME)
                    .path))

        // The next snapshot sees the run as artifact-only.
        let after = try store.snapshotRuns()
        XCTAssertEqual(after.count, 1)
        XCTAssertNil(try store.summary(of: after[0]))
    }

    func test_reclaimOrphans_invokesInjectedReclaim() {
        let called = expectation(description: "reclaim")
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            liveRunID: nil
        ) { called.fulfill() }
        store.reclaimOrphans()
        wait(for: [called], timeout: 1)
    }

    // MARK: - Reports

    private struct BridgeError: Error {}

    private func makeReportStore(
        _ reports: FakeReports, listFails: Bool = false, removeFails: Bool = false, takeInFails: Bool = false,
        maxReportCount: Int = 0, liveRunID: RunSummary.ID? = nil, runIDs: [Report.ID: RunSummary.ID] = [:]
    ) -> Store {
        Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            liveRunID: liveRunID,
            maxReportCount: maxReportCount,
            reports: ReportBridge(
                list: {
                    if listFails { throw BridgeError() }
                    return reports.ids
                },
                takeIn: { file, id, _ in
                    guard !takeInFails, let data = try? Data(contentsOf: file) else { return .retryLater }
                    // Already held is as good as taken, as in the C store.
                    _ = reports.insert(id, data)
                    return .taken
                },
                read: { reports.data(for: $0) },
                runID: { runIDs[$0] },
                remove: {
                    if removeFails { throw BridgeError() }
                    reports.remove($0)
                }
            )
        )
    }

    /// In-memory stand-in for the C report store.
    private final class FakeReports: Sendable {
        private let storage: UnfairLock<[Report.ID: Data]>

        init(_ contents: [Report.ID: Data]) {
            storage = UnfairLock(contents)
        }

        var ids: [Report.ID] { storage.withLock { $0.keys.sorted { $0.description < $1.description } } }
        func data(for id: Report.ID) -> Data? { storage.withLock { $0[id] } }
        func remove(_ id: Report.ID) { storage.withLock { _ = $0.removeValue(forKey: id) } }
        /// false when a report with `id` is already held.
        func insert(_ id: Report.ID, _ data: Data) -> Bool {
            storage.withLock { storage in
                guard storage[id] == nil else { return false }
                storage[id] = data
                return true
            }
        }
    }

    private func incoming(_ value: Int, _ data: Data = Data("{}".utf8), timestamp: Date? = nil) -> IncomingReport {
        IncomingReport(
            content: .data(data), id: testReportID(value),
            timestamp: timestamp ?? Date(timeIntervalSince1970: Double(value)))
    }

    /// A store over the real C report store in its own Reports directory. The
    /// returned closure releases the configuration.
    private func makeCStore(maxReportCount: Int32) throws -> (Store, URL, () -> Void) {
        let reportsDirectory = runsDirectory.deletingLastPathComponent().appendingPathComponent(
            "CStore-\(UUID().uuidString)/Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        configuration.pointee.runSidecarsPath = UnsafePointer(strdup(sidecarsDirectory.path))
        configuration.pointee.runSummariesPath = UnsafePointer(strdup(runsDirectory.path))
        configuration.pointee.maxReportCount = maxReportCount
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        return (
            store, reportsDirectory,
            {
                KSCrashReportStoreCConfiguration_Release(configuration)
                configuration.deallocate()
            }
        )
    }

    private func makeReportData(runID: String = "RUN") throws -> Data {
        try JSONEncoder().encode(
            Report(
                crash: .init(error: CrashError(type: .signal)),
                report: .init(id: testReportID(1), runId: testRunID(runID))
            ))
    }

    func test_snapshotReportIDs_newestFirst() throws {
        let reports = FakeReports([testReportID(3): Data(), testReportID(1): Data(), testReportID(2): Data()])
        XCTAssertEqual(
            try makeReportStore(reports).snapshotReportIDs(), [testReportID(3), testReportID(2), testReportID(1)])
    }

    func test_snapshotReportIDs_throwsWhenReportListFails() {
        XCTAssertThrowsError(try makeReportStore(FakeReports([:]), listFails: true).snapshotReportIDs())
    }

    func test_snapshotReportIDs_doesNotTouchTheRunsHalf() throws {
        try FileManager.default.removeItem(at: runsDirectory)
        try makeUnreadableDirectory(at: runsDirectory)
        let reports = FakeReports([testReportID(1): Data()])
        XCTAssertEqual(try makeReportStore(reports).snapshotReportIDs(), [testReportID(1)])
    }

    func test_snapshotRuns_doesNotTouchTheReportsHalf() throws {
        try writeSummary(makeSummary(runID: "RUN"), startNs: 100)
        let store = makeReportStore(FakeReports([:]), listFails: true)
        XCTAssertEqual(try store.snapshotRuns().map(\.runID), [testRunID("RUN")])
    }

    func test_report_decodesStitchedData() throws {
        let reports = FakeReports([testReportID(7): try makeReportData(runID: "SEVEN")])
        let report = try XCTUnwrap(makeReportStore(reports).report(testReportID(7)))
        XCTAssertEqual(report.report.runId, testRunID("SEVEN"))
    }

    func test_report_nilWhenMissing_throwsWhenUndecodable() throws {
        let reports = FakeReports([testReportID(5): Data("not json".utf8)])
        let store = makeReportStore(reports)
        XCTAssertNil(try store.report(testReportID(6)))
        XCTAssertThrowsError(try store.report(testReportID(5))) { error in
            XCTAssertTrue(error is DecodingError, "\(error)")
        }
    }

    func test_report_propagatesTheBridgeReadError() throws {
        struct NotAReport: Error {}
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            liveRunID: nil,
            reports: ReportBridge(
                list: { [testReportID(5)] }, read: { _ in throw NotAReport() }, runID: { _ in nil }, remove: { _ in })
        )
        XCTAssertThrowsError(try store.report(testReportID(5))) { error in
            XCTAssertTrue(error is NotAReport, "\(error)")
        }
    }

    // MARK: - Production bridge (C-backed report store)

    /// The production read must tell "not a report" (the C store read the file
    /// but found no JSON object) from "cannot read right now": the first is
    /// thrown, the second is nil.
    func test_productionBridge_throwsForANonReportFile_nilForAMissingOne() throws {
        let reportsDirectory = runsDirectory.deletingLastPathComponent().appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        // The C store's configuration, owned by the test for the store's lifetime.
        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        defer {
            KSCrashReportStoreCConfiguration_Release(configuration)
            configuration.deallocate()
        }
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        // Named like the C store names them: <20 digits of write time>-<id>.json.
        func reportURL(_ order: Int, _ id: Report.ID) -> URL {
            reportsDirectory.appendingPathComponent(String(format: "%020d-%@.json", order, id.description))
        }
        try makeReportData(runID: "REAL").write(to: reportURL(1, testReportID(1)))
        try Data("[1,2]".utf8).write(to: reportURL(2, testReportID(2)))
        try Data().write(to: reportURL(3, testReportID(3)))
        try Data("x".utf8).write(to: reportsDirectory.appendingPathComponent("notes.txt"))

        XCTAssertEqual(try store.snapshotReportIDs(), [testReportID(3), testReportID(2), testReportID(1)])
        XCTAssertEqual(try store.report(testReportID(1))?.report.runId, testRunID("REAL"))
        for id in [testReportID(2), testReportID(3)] {
            XCTAssertThrowsError(try store.report(id), "report \(id)") { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile, "\(error)")
            }
        }
        XCTAssertNil(try store.report(testReportID(4)))
        XCTAssertEqual(
            try store.snapshotReportIDs(), [testReportID(3), testReportID(2), testReportID(1)],
            "nothing is deleted by a read")
        XCTAssertEqual(store.runID(of: testReportID(1)), testRunID("REAL"))
        try store.removeReport(testReportID(1))
        XCTAssertEqual(try store.snapshotReportIDs(), [testReportID(3), testReportID(2)])
        XCTAssertThrowsError(try store.removeReport(testReportID(1)), "already gone")
    }

    /// A stitch that fails for a reason a later read can get past reaches the
    /// send as `ReportReadError.stitchFailed` and leaves the file as it was,
    /// and the report decodes once the stitch succeeds: the C read status, its
    /// mapping and the production read, end to end.
    func test_productionBridge_throwsStitchFailedAndKeepsTheReport_untilTheStitchSucceeds() throws {
        let base = runsDirectory.deletingLastPathComponent()
        let reportsDirectory = base.appendingPathComponent("Reports")
        let reportSidecars = base.appendingPathComponent("ReportSidecars")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        configuration.pointee.reportSidecarsPath = UnsafePointer(strdup(reportSidecars.path))
        defer {
            KSCrashReportStoreCConfiguration_Release(configuration)
            configuration.deallocate()
        }

        // A stitcher that fails in every scope. The final pass counts its NULL as nothing to
        // add, so only the report sidecar below makes the read fail.
        let monitorID = "StoreTestsStitch"
        let monitorIDC = strdup(monitorID)!
        var api = KSCrashMonitorAPI()
        api.monitorId = UnsafePointer(monitorIDC)
        api.createEditedReport = { _, _, _, _ in nil }
        XCTAssertTrue(monitortest_addPlugin(&api))
        defer {
            monitortest_remove(monitorID)
            free(monitorIDC)
        }

        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        let id = testReportID(1)
        let reportURL = reportsDirectory.appendingPathComponent(String(format: "%020d-%@.json", 1, id.description))
        try makeReportData().write(to: reportURL)
        let sidecar = reportSidecars.appendingPathComponent(monitorID)
            .appendingPathComponent("\(id.description).ksscr")
        try FileManager.default.createDirectory(
            at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("sidecar".utf8).write(to: sidecar)
        let before = try Data(contentsOf: reportURL)

        XCTAssertThrowsError(try store.report(id)) { error in
            XCTAssertEqual(error as? ReportReadError, .stitchFailed, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: reportURL), before, "the report is left as it was")

        // The registry keeps its own copy of a table, so the monitor is added again with a
        // stitch that succeeds.
        monitortest_remove(monitorID)
        api.createEditedReport = { report, _, _, _ in report.map { Unmanaged.passRetained($0) } }
        XCTAssertTrue(monitortest_addPlugin(&api))
        XCTAssertEqual(try store.report(id)?.report.id, id)
    }

    /// A stitch that never succeeds keeps the report for `maxStitchAttempts` reads, then
    /// hands it out without that monitor's data, so a failure that never clears cannot keep
    /// the report from being sent.
    func test_productionBridge_sendsAReportOnItsLastStitchAttempt() throws {
        let base = runsDirectory.deletingLastPathComponent()
        let reportsDirectory = base.appendingPathComponent("Reports")
        let reportSidecars = base.appendingPathComponent("ReportSidecars")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        configuration.pointee.reportSidecarsPath = UnsafePointer(strdup(reportSidecars.path))
        configuration.pointee.maxStitchAttempts = 2
        defer {
            KSCrashReportStoreCConfiguration_Release(configuration)
            configuration.deallocate()
        }

        let monitorID = "StoreTestsStitchAttempts"
        let monitorIDC = strdup(monitorID)!
        var api = KSCrashMonitorAPI()
        api.monitorId = UnsafePointer(monitorIDC)
        api.createEditedReport = { _, _, _, _ in nil }
        XCTAssertTrue(monitortest_addPlugin(&api))
        defer {
            monitortest_remove(monitorID)
            free(monitorIDC)
        }

        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        let id = testReportID(1)
        let reportURL = reportsDirectory.appendingPathComponent(String(format: "%020d-%@.json", 1, id.description))
        try makeReportData().write(to: reportURL)
        let sidecar = reportSidecars.appendingPathComponent(monitorID)
            .appendingPathComponent("\(id.description).ksscr")
        try FileManager.default.createDirectory(
            at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("sidecar".utf8).write(to: sidecar)

        XCTAssertThrowsError(try store.report(id)) { error in
            XCTAssertEqual(error as? ReportReadError, .stitchFailed, "\(error)")
        }
        XCTAssertEqual(try store.report(id)?.report.id, id, "the second read is the last try")
    }

    /// A run summary whose sessions stay unreadable is kept for `maxStitchAttempts` reads, then
    /// sent without its records; the count stays at the limit, a clean read forgets it, and the
    /// sweep drops the entry of a summary that is gone.
    func test_productionBridge_sendsARunSummaryOnItsLastStitchAttempt() throws {
        let base = runsDirectory.deletingLastPathComponent()
        let reportsDirectory = base.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        configuration.pointee.runSummariesPath = UnsafePointer(strdup(runsDirectory.path))
        configuration.pointee.maxStitchAttempts = 2
        defer {
            KSCrashReportStoreCConfiguration_Release(configuration)
            configuration.deallocate()
        }
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        let index = reportsDirectory.appendingPathComponent("store-index.json")

        let runID = "RUNATTEMPTS"
        let summaryFile = try writeSummary(makeSummary(runID: runID), startNs: 100)
        writeSessions(runID: runID, cuts: [(true, "alice")])
        let sessionsPath = runsDirectory.appendingPathComponent("\(testRunID(runID)).sessions").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sessionsPath)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionsPath) }
        let read = { try store.summary(of: store.snapshotRuns()[0]) }

        XCTAssertThrowsError(try read()) { error in
            XCTAssertEqual(error as? RunSummaryReadError, .stitchFailed, "\(error)")
        }
        XCTAssertEqual(try XCTUnwrap(read()).sessions.records.count, 0, "the second read is the last try")
        XCTAssertEqual(try XCTUnwrap(read()).sessions.records.count, 0, "a later read sends it at once")
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionsPath)
        XCTAssertEqual(try XCTUnwrap(read()).sessions.records.map(\.userID), ["alice"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path), "a clean read forgets the count")

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sessionsPath)
        XCTAssertThrowsError(try read())
        kscrs_reclaimAbandonedFiles(configuration)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path), "the sweep keeps a pending summary's entry")
        try store.removeSummary(of: store.snapshotRuns()[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: summaryFile.path))
        kscrs_reclaimAbandonedFiles(configuration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path), "the sweep drops a gone summary's entry")
    }

    /// The listing drains extension areas first: every bundle-id subdirectory
    /// of the area's namespace root contributes its Reports files, our own
    /// directory is skipped, an existing report is never replaced, and the
    /// pulled reports appear in the same listing.
    func test_takeIn_movesExtensionAreaReportsIntoTheStore() async throws {
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "AreaTests", container: .url(base))
        // Our own store is one bundle-id member of the area. It declares no
        // manifest, so it is not a source.
        let reportsDirectory = try area.processRoot.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)
        let extensionReports = try area.namespaceRoot
            .appendingPathComponent("com.example.extension", isDirectory: true)
            .appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: extensionReports, withIntermediateDirectories: true)
        // A sibling is a source only because its own install said so.
        try StoreManifest.write(
            kind: StoreManifest.corpseKind, atProcessRoot: extensionReports.deletingLastPathComponent())
        // A normal install sharing the container (a widget): writes in place,
        // keeps its own sidecars, declares no manifest, must be left alone.
        let widgetReports = try area.namespaceRoot
            .appendingPathComponent("com.example.widget", isDirectory: true)
            .appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: widgetReports, withIntermediateDirectories: true)

        let configuration = UnsafeMutablePointer<KSCrashReportStoreCConfiguration>.allocate(capacity: 1)
        configuration.initialize(to: KSCrashReportStoreCConfiguration_Default())
        configuration.pointee.reportsPath = UnsafePointer(strdup(reportsDirectory.path))
        defer {
            KSCrashReportStoreCConfiguration_Release(configuration)
            configuration.deallocate()
        }
        let store = Store(
            runsDirectory: runsDirectory,
            runSidecarsDirectory: sidecarsDirectory,
            reportsDirectory: reportsDirectory,
            liveRunID: nil,
            maxRunCount: 50,
            storeConfig: UnsafePointer(configuration)
        )
        func name(_ order: Int, _ id: Report.ID) -> String {
            String(format: "%020d-%@.json", order, id.description)
        }
        try makeReportData(runID: "OURS").write(to: reportsDirectory.appendingPathComponent(name(1, testReportID(1))))
        try makeReportData(runID: "EXT").write(to: extensionReports.appendingPathComponent(name(2, testReportID(2))))
        // Already held: the store keeps its own, and the area's copy is redundant.
        try makeReportData(runID: "OURS").write(to: reportsDirectory.appendingPathComponent(name(3, testReportID(3))))
        try makeReportData(runID: "EXT").write(to: extensionReports.appendingPathComponent(name(3, testReportID(3))))
        // Not report-shaped: stays put.
        try Data("x".utf8).write(to: extensionReports.appendingPathComponent("notes.txt"))
        try makeReportData(runID: "WIDGET").write(to: widgetReports.appendingPathComponent(name(4, testReportID(4))))

        await store.takeIn(from: [area], claims: ClaimSet())
        let ids = try store.snapshotReportIDs()
        XCTAssertEqual(ids, [testReportID(3), testReportID(2), testReportID(1)])
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: reportsDirectory.appendingPathComponent(name(2, testReportID(2))).path),
            "a taken report keeps the name the extension gave it")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: widgetReports.path), [name(4, testReportID(4))],
            "a sibling that declares no corpse store is left alone")
        XCTAssertEqual(try store.report(testReportID(2))?.report.runId, testRunID("EXT"))
        XCTAssertEqual(
            try store.report(testReportID(3))?.report.runId, testRunID("OURS"),
            "an existing report is never replaced by an incoming one")
        let leftBehind = try FileManager.default.contentsOfDirectory(atPath: extensionReports.path).sorted()
        XCTAssertEqual(
            leftBehind, ["notes.txt"],
            "the already-held copy is removed from the area, and the foreign file stays")
    }

    func test_snapshotReportIDs_leavesAStoreThatReportsForItselfAlone() throws {
        // What an ordinary install beside the app looks like: it declares itself, and the
        // declaration is a refusal. Its reports are stitched from sidecars living in its
        // own store, so one moved without them would arrive explaining nothing.
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "SelfKindTests", container: .url(base))
        let ownReports = try area.processRoot.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: ownReports, withIntermediateDirectories: true)

        let siblingRoot = try area.namespaceRoot.appendingPathComponent("com.example.widget", isDirectory: true)
        try FileManager.default.createDirectory(
            at: siblingRoot.appendingPathComponent("Reports", isDirectory: true), withIntermediateDirectories: true)
        try StoreManifest.write(kind: StoreManifest.selfKind, atProcessRoot: siblingRoot)

        XCTAssertEqual(try area.drainableReportsDirectories(), [])
    }

    func test_storeManifest_writeFailureIsThrown() throws {
        // The corpse install leans on this: it declares itself before creating the store,
        // so a store that cannot say what it is never comes into existence and never
        // collects reports the app will not come for.
        let parent = runsDirectory.deletingLastPathComponent().appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }

        XCTAssertThrowsError(
            try StoreManifest.write(
                kind: StoreManifest.corpseKind,
                atProcessRoot: parent.appendingPathComponent("child", isDirectory: true)))
    }

    func test_snapshotReportIDs_skipsADeclaredStoreWithNoReportsDirectory() throws {
        // A store mid-creation, or one whose reports were deleted: a declaration alone is
        // not a directory to drain.
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "NoReportsTests", container: .url(base))
        let ownReports = try area.processRoot.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: ownReports, withIntermediateDirectories: true)

        let siblingRoot = try area.namespaceRoot.appendingPathComponent("com.example.bare", isDirectory: true)
        try StoreManifest.write(kind: StoreManifest.corpseKind, atProcessRoot: siblingRoot)

        XCTAssertEqual(try area.drainableReportsDirectories(), [])
    }

    func test_storeManifest_unreadableBytesAreNoDeclarationAtAll() throws {
        let root = runsDirectory.deletingLastPathComponent().appendingPathComponent("Unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent(StoreManifest.filename))
        XCTAssertNil(StoreManifest.read(atProcessRoot: root))
    }

    func test_snapshotReportIDs_ignoresAStoreWhoseManifestItCannotHonor() throws {
        // A kind this version does not know, and a schema it does not know, are both
        // stores it was not invited into, so neither is drained.
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "ManifestTests", container: .url(base))
        let reportsDirectory = try area.processRoot.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)

        for (entry, manifest) in [
            ("com.example.future", StoreManifest(schema: StoreManifest.currentSchema, kind: "something-newer")),
            (
                "com.example.newer",
                StoreManifest(schema: StoreManifest.currentSchema + 1, kind: StoreManifest.corpseKind)
            ),
        ] {
            let processRoot = try area.namespaceRoot.appendingPathComponent(entry, isDirectory: true)
            let reports = processRoot.appendingPathComponent("Reports", isDirectory: true)
            try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
            try JSONEncoder().encode(manifest).write(to: processRoot.appendingPathComponent(StoreManifest.filename))
        }

        XCTAssertEqual(try area.drainableReportsDirectories(), [])
    }

    func test_takeIn_skipsAnAreaThatDoesNotResolve() async throws {
        // An app group this process is not entitled to does not resolve. The
        // app's own reports must still be listed and sent; the area is logged
        // and skipped rather than turning every send into a throw.
        let reports = FakeReports([testReportID(1): try makeReportData()])
        let store = makeReportStore(reports)
        // A non-file URL cannot be a container anywhere, unlike an app group,
        // which resolves for any identifier outside a device sandbox.
        let unresolvable = CorpseReportingConfiguration(
            namespace: "AreaTests", container: .url(URL(string: "https://example.invalid/area")!))
        XCTAssertThrowsError(try unresolvable.namespaceRoot, "the area must really not resolve")
        await store.takeIn(from: [unresolvable], claims: ClaimSet())
        XCTAssertEqual(try store.snapshotReportIDs(), [testReportID(1)])
    }

    func test_areaReader_throwsWhenTheAreaCannotBeRead() async throws {
        // An area that is missing has nothing in it yet; one that is there but
        // unreadable is a failure, never an empty area.
        let base = runsDirectory.deletingLastPathComponent().appendingPathComponent("UnreadableArea")
        let area = CorpseReportingConfiguration(namespace: "AreaTests", container: .url(base))
        var reader = area.makeReader()
        let missing = try await reader.next()
        XCTAssertNil(missing, "an area nothing installed into yet is empty")

        let root = try area.namespaceRoot
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeUnreadableDirectory(at: root)
        var unreadable = area.makeReader()
        do {
            _ = try await unreadable.next()
            XCTFail("an unreadable area must throw")
        } catch {}
    }

    func test_reclaimOrphans_keepsUnreferencedRunDataForTheRetentionWindow() throws {
        // Every send keeps run data nothing references yet, because a report
        // for that run can still arrive from a report source later.
        let (store, _, release) = try makeCStore(maxReportCount: 0)
        defer { release() }
        let runData = sidecarsDirectory.appendingPathComponent(testRunID("ORPHAN").description, isDirectory: true)
        try FileManager.default.createDirectory(at: runData, withIntermediateDirectories: true)
        try Data("sidecar".utf8).write(to: runData.appendingPathComponent("UserInfo.ksscr"))

        store.reclaimOrphans()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: runData.path), "run data younger than the window survives a send")
    }

    func test_takeIn_removesACopyACrashLeftBehind() async throws {
        let (store, reportsDirectory, release) = try makeCStore(maxReportCount: 0)
        defer { release() }
        let staged = reportsDirectory.appendingPathComponent(
            String(format: "%020d-%@.json.incoming", 1, testReportID(1).description))
        try Data("half a report".utf8).write(to: staged)

        await store.takeIn(from: [MemoryReportSource([])], claims: ClaimSet())

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func test_reclaimOrphans_leavesTakeInCopiesAndRemovesAbandonedWrites() throws {
        let (store, reportsDirectory, release) = try makeCStore(maxReportCount: 0)
        defer { release() }
        let staged = reportsDirectory.appendingPathComponent(
            String(format: "%020d-%@.json.incoming", 1, testReportID(1).description))
        try Data("half a report".utf8).write(to: staged)
        let abandonedWrite = reportsDirectory.appendingPathComponent(
            String(format: "%020d-%@.json.tmp", 2, testReportID(2).description))
        try Data("half a report".utf8).write(to: abandonedWrite)

        store.reclaimOrphans()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: staged.path),
            "only a take-in, under its claim, removes a take-in's copies")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: abandonedWrite.path), "a report write is judged under the lock")
    }

    func test_takeIn_aSelectiveSendDoesNotTakeIn() async throws {
        let source = MemoryReportSource([incoming(1)])
        _ = try await ReportSend.send(
            store: makeReportStore(FakeReports([:])), pipeline: [.init(ClosureStage { $0 })],
            reportSources: [source], only: [testReportID(1)], claims: ClaimSet())
        XCTAssertEqual(source.offers, 0, "a selective send names reports already in the store and never prunes")
    }

    func test_areaReader_skipsThisProcesssOwnDirectoryEvenWhenItIsDeclaredASource() throws {
        // A process never takes reports in from itself, whatever its own
        // directory in the area declares.
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "SelfSkipTests", container: .url(base))
        let ownRoot = try area.processRoot
        try FileManager.default.createDirectory(
            at: ownRoot.appendingPathComponent("Reports", isDirectory: true), withIntermediateDirectories: true)
        try StoreManifest.write(kind: StoreManifest.corpseKind, atProcessRoot: ownRoot)

        XCTAssertEqual(try area.drainableReportsDirectories(), [])
    }

    func test_takeIn_takesEachReportAndFinishesItTaken() async throws {
        let reports = FakeReports([:])
        let source = MemoryReportSource([incoming(1), incoming(2)])

        await makeReportStore(reports).takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(reports.ids, [testReportID(1), testReportID(2)])
        XCTAssertEqual(source.finished, [testReportID(1): .taken, testReportID(2): .taken])
        XCTAssertEqual(source.pendingIDs, [])
    }

    func test_takeIn_runsWhileAnotherSendReclaimsRunData() async throws {
        // The reclaim never holds the take-in claim, so a take-in that runs
        // while another send reclaims still takes its sources.
        let reports = FakeReports([:])
        let entered = expectation(description: "reclaim entered")
        let proceed = DispatchSemaphore(value: 0)
        // Released however the test ends, so a failure never leaves the
        // reclaim's thread blocked for the rest of the run.
        defer { proceed.signal() }
        let store = Store(
            runsDirectory: runsDirectory, runSidecarsDirectory: sidecarsDirectory, liveRunID: nil,
            reports: ReportBridge(
                list: { reports.ids },
                takeIn: { file, id, _ in
                    guard let data = try? Data(contentsOf: file) else { return .retryLater }
                    _ = reports.insert(id, data)
                    return .taken
                },
                read: { reports.data(for: $0) }, runID: { _ in nil }, remove: { reports.remove($0) }),
            reclaim: {
                entered.fulfill()
                proceed.wait()
            })
        Thread { store.reclaimOrphans() }.start()
        await fulfillment(of: [entered], timeout: 5)
        let source = MemoryReportSource([incoming(1)])

        await store.takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(reports.ids, [testReportID(1)])
        XCTAssertEqual(source.finished, [testReportID(1): .taken])
    }

    func test_takeIn_answersTakenForAReportTheStoreAlreadyHolds() async throws {
        // What makes a crash between the store's write and the reader's finish
        // harmless: the report is offered again, and the store already has it.
        let reports = FakeReports([testReportID(1): Data("ours".utf8)])
        let source = MemoryReportSource([incoming(1, Data("theirs".utf8))])

        await makeReportStore(reports).takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(reports.data(for: testReportID(1)), Data("ours".utf8), "never replaced")
        XCTAssertEqual(source.finished, [testReportID(1): .taken])
    }

    func test_takeIn_finishesAReportItCouldNotTakeAsRetryLater() async throws {
        let reports = FakeReports([:])
        let source = MemoryReportSource([incoming(1), incoming(2)])

        await makeReportStore(reports, takeInFails: true).takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(reports.ids, [])
        XCTAssertEqual(source.finished, [testReportID(1): .retryLater, testReportID(2): .retryLater])
        XCTAssertEqual(source.offers, 2, "each report offered once per pass, not again after a retryLater")
        XCTAssertEqual(source.pendingIDs, [testReportID(1), testReportID(2)], "the source keeps what was not taken")
    }

    func test_takeIn_takesEverythingInThenKeepsTheNewestUpToTheCap() async throws {
        // The cap applies after the take-in, so the store keeps its newest
        // reports whichever source they came from, and no source is left
        // holding a backlog nothing prunes.
        let (store, reportsDirectory, release) = try makeCStore(maxReportCount: 2)
        defer { release() }
        try Data("{}".utf8).write(
            to: reportsDirectory.appendingPathComponent(
                String(format: "%020d-%@.json", 1, testReportID(1).description)))
        let source = MemoryReportSource([
            incoming(3, timestamp: Date(timeIntervalSince1970: 3)),
            incoming(2, timestamp: Date(timeIntervalSince1970: 2)),
        ])

        await store.takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(try store.snapshotReportIDs(), [testReportID(3), testReportID(2)])
        XCTAssertEqual(source.finished, [testReportID(3): .taken, testReportID(2): .taken])
        XCTAssertEqual(source.pendingIDs, [])
    }

    func test_takeIn_prunesTheOldestOnlyAfterTakingSomethingNew() async throws {
        let reports = FakeReports([testReportID(1): Data()])
        let store = makeReportStore(reports, maxReportCount: 1)

        await store.takeIn(from: [MemoryReportSource([incoming(1)])], claims: ClaimSet())
        XCTAssertEqual(reports.ids, [testReportID(1)], "a report the store already held adds nothing to prune")

        await store.takeIn(from: [MemoryReportSource([incoming(2)])], claims: ClaimSet())
        XCTAssertEqual(reports.ids, [testReportID(2)], "the oldest report goes once a newer one comes in")
    }

    func test_takeIn_neverPrunesAReportFromTheCurrentRun() async throws {
        // A current-run report may still be updated (an unresolved hang), so
        // the bulk send leaves it alone and so does the prune.
        let reports = FakeReports([testReportID(1): Data()])
        let store = makeReportStore(
            reports, maxReportCount: 1, liveRunID: testRunID("LIVE"), runIDs: [testReportID(1): testRunID("LIVE")])

        await store.takeIn(from: [MemoryReportSource([incoming(2)])], claims: ClaimSet())

        XCTAssertEqual(reports.ids, [testReportID(1), testReportID(2)])
    }

    func test_takeIn_neverPrunesAReportAnotherSendHasClaimed() async throws {
        // Another send may be delivering it, and if its pipeline keeps the
        // report, the report must still be on disk.
        let reports = FakeReports([testReportID(1): Data()])
        let store = makeReportStore(reports, maxReportCount: 1)
        let claims = ClaimSet<Report.ID>()
        XCTAssertTrue(claims.claim(testReportID(1)))

        await store.takeIn(from: [MemoryReportSource([incoming(2)])], claims: claims)

        XCTAssertEqual(
            reports.ids, [testReportID(1), testReportID(2)],
            "the claimed report stays, and no newer report is deleted in its place")
        claims.release(testReportID(1))
    }

    func test_takeIn_aSendThatArrivesDuringAnotherSkipsTakingIn() async throws {
        // First wins: the arriving send does not wait for the other's take-in,
        // and its own sources keep their reports for a later send.
        let reports = FakeReports([:])
        let store = makeReportStore(reports)
        let blocked = BlockingReportSource(incoming(1))
        let other = MemoryReportSource([incoming(2)])

        let first = Task { await store.takeIn(from: [blocked], claims: ClaimSet()) }
        await blocked.waitUntilReading()
        await store.takeIn(from: [other], claims: ClaimSet())
        XCTAssertEqual(other.offers, 0, "the arriving send skips taking in")
        XCTAssertEqual(other.pendingIDs, [testReportID(2)])
        blocked.release()
        await first.value

        await store.takeIn(from: [other], claims: ClaimSet())
        XCTAssertEqual(reports.ids, [testReportID(1), testReportID(2)])
        XCTAssertEqual(other.finished, [testReportID(2): .taken], "a later send takes it in")
    }

    func test_areaReader_takesEveryReportOfALargeBacklog() async throws {
        // Enough entries to span several directory read buffers: a reader that
        // walked the directory while the store moved reports out of it would
        // skip some and leave them behind.
        let base = runsDirectory.deletingLastPathComponent()
        let area = CorpseReportingConfiguration(namespace: "BacklogTests", container: .url(base))
        let extensionRoot = try area.namespaceRoot.appendingPathComponent("com.example.extension", isDirectory: true)
        let extensionReports = extensionRoot.appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: extensionReports, withIntermediateDirectories: true)
        try StoreManifest.write(kind: StoreManifest.corpseKind, atProcessRoot: extensionRoot)
        for value in 1...300 {
            try Data("{}".utf8).write(
                to: extensionReports.appendingPathComponent(
                    String(format: "%020d-%@.json", value, testReportID(value).description)))
        }
        let (store, _, release) = try makeCStore(maxReportCount: 0)
        defer { release() }

        await store.takeIn(from: [area], claims: ClaimSet())

        XCTAssertEqual(try store.snapshotReportIDs().count, 300)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: extensionReports.path), [])
    }

    func test_takeIn_holdsOneIncomingReportAtATime() async throws {
        let reports = FakeReports([:])
        let source = MemoryReportSource((1...20).map { incoming($0) })

        await makeReportStore(reports).takeIn(from: [source], claims: ClaimSet())

        XCTAssertEqual(reports.ids.count, 20)
        XCTAssertEqual(source.maxOutstanding, 1)
    }

    func test_takeIn_skipsASourceThatThrowsAndTakesTheRest() async throws {
        let reports = FakeReports([:])
        let failing = MemoryReportSource([incoming(1)], failsOnNext: true)
        let working = MemoryReportSource([incoming(2)])

        await makeReportStore(reports).takeIn(from: [failing, working], claims: ClaimSet())

        XCTAssertEqual(reports.ids, [testReportID(2)])
        XCTAssertEqual(working.finished, [testReportID(2): .taken])
    }

    func test_takeIn_concurrentSendsTakeEachReportOnce() async throws {
        let reports = FakeReports([:])
        let source = MemoryReportSource((1...50).map { incoming($0) })
        let store = makeReportStore(reports)

        async let first: Void = store.takeIn(from: [source], claims: ClaimSet())
        async let second: Void = store.takeIn(from: [source], claims: ClaimSet())
        _ = await (first, second)

        XCTAssertEqual(reports.ids.count, 50)
        XCTAssertEqual(source.offers, 50, "no report was offered to two take-ins")
        XCTAssertEqual(source.maxOutstanding, 1)
    }

    func test_removeReport_removesAndPropagatesFailure() throws {
        let reports = FakeReports([testReportID(9): try makeReportData()])
        try makeReportStore(reports).removeReport(testReportID(9))
        XCTAssertNil(reports.data(for: testReportID(9)))

        XCTAssertThrowsError(try makeReportStore(reports, removeFails: true).removeReport(testReportID(9)))
    }
}
