//
//  MetricKitMonitor_Tests.swift
//
//  Created by Alexander Cohen on 2026-01-31.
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

import KSCrash
import KSCrashMonitorPlugins
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import XCTest

@testable import KSCrashCrashReportExtension
@testable import KSCrashMonitors

#if KSCRASH_HAS_METRICKIT_LEGACY

    final class MetricKitMonitorTests: XCTestCase {

        /// One bridge for the whole class, installed with an empty callbacks table the way
        /// `Monitor_Tests` drives the bridge, enough for every test here, none of which write
        /// an actual report through the host. (Constructing a second bridge is fine; only
        /// registering two with the same id is refused, and nothing here registers.)
        private static let bridge: Monitor<MetricKitMonitor> = {
            let bridge = MetricKitMonitor.plugin(.init())
            var callbacks = KSCrash_ExceptionHandlerCallbacks()
            withUnsafeMutablePointer(to: &callbacks) { bridge.api.pointee.`init`($0, bridge.api.pointee.context) }
            return bridge
        }()

        private var monitor: MetricKitMonitor { Self.bridge.monitor }

        override func setUp() {
            super.setUp()
            // The monitor is a shared singleton, so reset the accumulated diagnostic report ids
            // for test isolation.
            monitor.lock.withLock { $0.diagnosticReportIDs = [] }
        }

        // MARK: - Monitor API Lifecycle

        func testMonitorId() {
            let api = Self.bridge.api.pointee
            let monitorId = api.monitorId(api.context)
            XCTAssertNotNil(monitorId)
            XCTAssertEqual(String(cString: monitorId!), "MetricKit")
        }

        func testMonitorFlags() {
            let api = Self.bridge.api.pointee
            let flags = api.monitorFlags(api.context)
            XCTAssertEqual(flags, .plugin)
        }

        /// The system holds a plugin's enabled state, so these drive the bridge through a registry
        /// the way install does. A list of its own keeps the shared bridge out of the process-wide
        /// registry, which the end-to-end test below registers it in after install.
        private func withRegisteredBridge(_ body: (inout KSCrashMonitorAPIList) -> Void) {
            var list = KSCrashMonitorAPIList()
            XCTAssertTrue(kscmr_addPluginMonitor(&list, Self.bridge.api))
            body(&list)
            kscmr_removeMonitor(&list, MetricKitMonitor.id)
        }

        func testEnableDisable() {
            withRegisteredBridge { list in
                let id = MetricKitMonitor.id
                XCTAssertFalse(kscmr_isMonitorEnabled(&list, id))

                kscmr_setMonitorEnabled(&list, id, true)
                XCTAssertTrue(kscmr_isMonitorEnabled(&list, id))

                kscmr_setMonitorEnabled(&list, id, false)
                XCTAssertFalse(kscmr_isMonitorEnabled(&list, id))
            }
        }

        func testIdempotentEnable() {
            withRegisteredBridge { list in
                let id = MetricKitMonitor.id
                kscmr_setMonitorEnabled(&list, id, true)
                kscmr_setMonitorEnabled(&list, id, true)
                XCTAssertTrue(kscmr_isMonitorEnabled(&list, id))

                kscmr_setMonitorEnabled(&list, id, false)
                kscmr_setMonitorEnabled(&list, id, false)
                XCTAssertFalse(kscmr_isMonitorEnabled(&list, id))
            }
        }

        func testMonitorPlugin() {
            XCTAssertTrue(Self.bridge.isInstalled)
        }

        // MARK: - End-to-End Skeleton Pipeline
        //
        // Everything above drives `Self.bridge` with an empty callbacks table, exercising the
        // bridge's own lifecycle in isolation. This section instead hooks the SAME bridge (a
        // second `Monitor<MetricKitMonitor>` would trip the duplicate-id precondition) up to a
        // real, in-process report-writing pipeline and drives `writeSkeletonReport()` the way
        // the subscriber does for a diagnostic, proving the ported skeleton path actually
        // reaches a stored report: writeSkeletonReport -> host.handle -> real pipeline -> a
        // report the store can read back.

        /// The process-wide install is shared across every suite in this process (see
        /// .claude/rules/testing.md): whichever suite got there first, the pipeline and a
        /// store both exist, and the reports land in that install's Reports directory.
        private static let pipelineReportsDirectory: URL? = {
            // An ordinary install, because that is what an app running MetricKit has. The
            // extension install is not a lighter stand-in for one: it redirects the store
            // into a staging directory that only the capture path publishes out of, so a
            // report stored through any other path would never reach Reports.
            var configuration = InstallConfiguration(namespace: "MetricKitE2E")
            configuration.container = .url(
                URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString))
            configuration.monitors = []
            var reports: URL?
            letTheInstallSuiteClaimTheProcess()
            do {
                try KSCrash.shared.install(configuration)
                reports = try configuration.locations.reports
            } catch InstallError.alreadyInstalled {
                // Another suite installed first; read back from its report area, a sibling of
                // its Runs directory.
                guard let runs = kscrash_getRunSummariesPath() else { return nil }
                reports = URL(fileURLWithPath: String(cString: runs))
                    .deletingLastPathComponent().appendingPathComponent("Reports", isDirectory: true)
            } catch {
                return nil
            }
            // The bridge's `init` callback already ran once above with an empty callbacks
            // table; adding it to the live registry re-runs `init`, this time with the real
            // exception-handling callbacks the install brought up (see kscm_addPluginMonitor).
            kscm_addPluginMonitor(bridge.api)
            kscm_setMonitorEnabled(MetricKitMonitor.id, true)
            return reports
        }()

        func testWriteSkeletonReportEndToEnd() throws {
            let reportsDirectory = try XCTUnwrap(
                Self.pipelineReportsDirectory, "a report-writing pipeline should be available")

            guard let url = monitor.writeSkeletonReport() else {
                // When every test target shares one process, an earlier suite's simulated
                // fatal crash latches the pipeline's fatal state for the rest of the process
                // and further writes are dropped by design (see .claude/rules/testing.md).
                try XCTSkipIf(
                    kscm_testcode_isHandlingFatalException(),
                    "an earlier suite simulated a fatal crash in this process")
                XCTFail("writeSkeletonReport should produce a temp report URL once the pipeline is installed")
                return
            }
            defer { try? FileManager.default.removeItem(at: url) }

            let data = try Data(contentsOf: url)
            XCTAssertNotNil(
                try JSONSerialization.jsonObject(with: data) as? [String: Any],
                "the skeleton report file should contain a JSON object")

            // Mirror what the diagnostic handlers do after post-processing the skeleton (see
            // MetricKitMonitor+CrashDiagnostic.swift): add the resulting report to the store.
            // This is what proves the path reaches an actual stored report, not just a temp file.
            let reportID = try XCTUnwrap(addMetricKitReport(data), "the skeleton report should store")

            var config = KSCrashReportStoreCConfiguration_Default()
            let cReportsPath = strdup(reportsDirectory.path)
            config.reportsPath = UnsafePointer(cReportsPath)
            defer { free(cReportsPath) }
            let raw = try XCTUnwrap(kscrs_readReport(reportID.description, &config, nil))
            defer { free(raw) }
            let stored = try JSONSerialization.jsonObject(with: Data(bytes: raw, count: strlen(raw)))
            XCTAssertNotNil((stored as? [String: Any])?["report"], "the stored report should parse as JSON")
        }

        /// Drives `store` through the real pipeline and reads the stored report back.
        private func storedReport(_ store: () -> Report.ID?) throws -> Report {
            let reportsDirectory = try XCTUnwrap(
                Self.pipelineReportsDirectory, "a report-writing pipeline should be available")
            guard let reportID = store() else {
                try XCTSkipIf(
                    kscm_testcode_isHandlingFatalException(),
                    "an earlier suite simulated a fatal crash in this process")
                XCTFail("the diagnostic should be stored once the pipeline is installed")
                throw XCTSkip("no report")
            }

            var config = KSCrashReportStoreCConfiguration_Default()
            let cReportsPath = strdup(reportsDirectory.path)
            config.reportsPath = UnsafePointer(cReportsPath)
            defer { free(cReportsPath) }
            let raw = try XCTUnwrap(kscrs_readReport(reportID.description, &config, nil))
            defer { free(raw) }
            return try JSONDecoder().decode(Report.self, from: Data(bytes: raw, count: strlen(raw)))
        }

        private let runlessTree = CallStackTreeRepresentation(callStacks: [
            .init(
                threadAttributed: nil,
                callStackRootFrames: [
                    .init(
                        address: 6_587_906_320, binaryUUID: "32E28303-2AAD-3166-9D11-70E8BCF8E076",
                        binaryName: "libsystem_pthread.dylib", offsetIntoBinaryTextSegment: 2319, sampleCount: 12,
                        subFrames: nil)
                ])
        ])

        // A CPU exception's range from iOS 27.2: it ends 37 s after its run did.
        private let runlessRange = MetricKitTimeRange(
            begin: Date(timeIntervalSinceReferenceDate: 815_281_485.484),
            end: Date(timeIntervalSinceReferenceDate: 815_281_599.725))

        private func runlessSystemInfo(_ skeleton: Report) -> SystemInfo {
            SystemInfo(
                cfBundleIdentifier: "com.example.app", deviceAppHash: "abc", processID: 2191)
        }

        private func assertStoredRunlessProfile(_ report: Report, subtype: CrashErrorSubtype) throws {
            XCTAssertNil(report.report.runId)
            XCTAssertEqual(report.report.finalized, true)
            XCTAssertEqual(report.report.monitorId, MetricKitMonitor.id)
            XCTAssertEqual(
                try XCTUnwrap(report.report.timestamp).timeIntervalSince1970,
                runlessRange.end.timeIntervalSince1970, accuracy: 0.001)
            XCTAssertEqual(report.system?.processID, 2191)
            XCTAssertEqual(report.system?.deviceAppHash, "abc")
            let error = report.crash.error
            XCTAssertEqual(error.type, .profile)
            XCTAssertEqual(error.subtype, subtype)
            XCTAssertEqual(error.isFatal, false)
            XCTAssertEqual(error.profile?.threads.first?.samples.first?.count, 12)
        }

        func testWriteDiskWriteReportEndToEnd() throws {
            let report = try storedReport {
                monitor.processDiskWrite(
                    callStackTree: runlessTree, totalBytesWritten: Measurement(value: 1074.716672, unit: .megabytes),
                    timeRange: runlessRange, applicationVersion: "1.0", systemInfo: runlessSystemInfo)
            }
            try assertStoredRunlessProfile(report, subtype: .diskWrites)
            let data = try XCTUnwrap(
                try report.crash.error.monitorData(DiskWriteMonitorData.self, for: MetricKitMonitor.id))
            XCTAssertEqual(data.totalBytesWritten, 1_074_716_672)
            XCTAssertEqual(
                data.timeRange.begin.timeIntervalSince1970, runlessRange.begin.timeIntervalSince1970, accuracy: 0.001)
        }

        func testWriteCPUExceptionReportEndToEnd() throws {
            let report = try storedReport {
                monitor.processCPUException(
                    callStackTree: runlessTree, totalCPUTime: Measurement(value: 90.002322208, unit: .seconds),
                    totalSampledTime: Measurement(value: 97.388729833, unit: .seconds), timeRange: runlessRange,
                    applicationVersion: "1.0", systemInfo: runlessSystemInfo)
            }
            try assertStoredRunlessProfile(report, subtype: .cpuUsage)
            XCTAssertEqual(report.crash.error.profile?.duration, 97_388_729_833)
            let data = try XCTUnwrap(
                try report.crash.error.monitorData(CPUExceptionMonitorData.self, for: MetricKitMonitor.id))
            XCTAssertEqual(data.totalCPUTimeNs, 90_002_322_208)
            XCTAssertEqual(
                data.timeRange.begin.timeIntervalSince1970, runlessRange.begin.timeIntervalSince1970, accuracy: 0.001)
        }

        // MARK: - Diagnostic Report Notifications

        // Posts arrive asynchronously on the main queue, so a straggler from an
        // earlier wait can land here. Each test filters to its own unique id and
        // tolerates extra posts (assertForOverFulfill = false).

        func testNotificationPostedWhenDiagnosticReportRecorded() {
            let notificationExpectation = expectation(description: "Diagnostic report notification")
            notificationExpectation.assertForOverFulfill = false
            // Written by the observer, read only after the expectation is fulfilled.
            nonisolated(unsafe) var observedID: Report.ID?

            let observer = NotificationCenter.default.addObserver(
                forName: MetricKitMonitor.diagnosticReportAddedNotification,
                object: monitor,
                queue: nil
            ) { notification in
                guard let id = notification.userInfo?[MetricKitMonitor.diagnosticReportIDUserInfoKey] as? Report.ID,
                    id == testReportID(4242)
                else { return }
                observedID = id
                notificationExpectation.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            monitor.recordDiagnosticReport(testReportID(4242))

            wait(for: [notificationExpectation], timeout: 2.0)
            XCTAssertEqual(observedID, testReportID(4242))
        }

        func testNotificationPostedOnMainThread() {
            let notificationExpectation = expectation(description: "Notification received")
            notificationExpectation.assertForOverFulfill = false
            // Written by the observer, read only after the expectation is fulfilled.
            nonisolated(unsafe) var allOnMainThread = true

            let observer = NotificationCenter.default.addObserver(
                forName: MetricKitMonitor.diagnosticReportAddedNotification,
                object: monitor,
                queue: nil
            ) { _ in
                if !Thread.isMainThread {
                    allOnMainThread = false
                }
                notificationExpectation.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            let monitor = self.monitor
            DispatchQueue.global().async {
                monitor.recordDiagnosticReport(testReportID(1))
            }

            wait(for: [notificationExpectation], timeout: 2.0)
            XCTAssertTrue(allOnMainThread, "Notification should be posted on the main thread")
        }

        func testNotificationObjectIsPlugin() {
            let notificationExpectation = expectation(description: "Notification received")
            notificationExpectation.assertForOverFulfill = false
            // Written by the observer, read only after the expectation is fulfilled.
            nonisolated(unsafe) var objectIsPlugin = false
            let monitor = self.monitor

            let observer = NotificationCenter.default.addObserver(
                forName: MetricKitMonitor.diagnosticReportAddedNotification,
                object: nil,
                queue: nil
            ) { notification in
                objectIsPlugin = (notification.object as AnyObject) === monitor
                notificationExpectation.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            monitor.recordDiagnosticReport(testReportID(1))

            wait(for: [notificationExpectation], timeout: 2.0)
            XCTAssertTrue(objectIsPlugin, "Notification object should be the plugin instance")
        }

        // MARK: - Diagnostic Report IDs

        func testDiagnosticReportIDsInitiallyEmpty() {
            XCTAssertTrue(monitor.diagnosticReportIDs.isEmpty)
        }

        func testDiagnosticReportIDsAccumulateInOrder() {
            monitor.recordDiagnosticReport(testReportID(42))
            monitor.recordDiagnosticReport(testReportID(99))
            XCTAssertEqual(monitor.diagnosticReportIDs, [testReportID(42), testReportID(99)])
        }

        func testNotificationCarriesOnlyTheAddedID() {
            // Written by the observer, read only after the expectation is fulfilled.
            nonisolated(unsafe) var observedIDs: [Report.ID] = []
            let notificationExpectation = expectation(description: "Two notifications")
            notificationExpectation.expectedFulfillmentCount = 2
            notificationExpectation.assertForOverFulfill = false

            let observer = NotificationCenter.default.addObserver(
                forName: MetricKitMonitor.diagnosticReportAddedNotification,
                object: monitor,
                queue: nil
            ) { notification in
                guard let id = notification.userInfo?[MetricKitMonitor.diagnosticReportIDUserInfoKey] as? Report.ID,
                    id == testReportID(7707) || id == testReportID(1313)
                else { return }
                observedIDs.append(id)
                notificationExpectation.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            monitor.recordDiagnosticReport(testReportID(7707))
            monitor.recordDiagnosticReport(testReportID(1313))

            wait(for: [notificationExpectation], timeout: 2.0)
            // Each post carries exactly the id that was just added, never the accumulated array.
            XCTAssertEqual(Set(observedIDs), [testReportID(7707), testReportID(1313)])
        }

        // MARK: - Call Stack Tree Flattening

        private typealias Frame = CallStackTreeRepresentation.Frame

        func testFlattenFrames() {
            let frames: [Frame] = [
                Frame(
                    address: 0x1000,
                    binaryUUID: "ABC-123",
                    binaryName: "MyApp",
                    offsetIntoBinaryTextSegment: 0x100,
                    subFrames: [
                        Frame(
                            address: 0x2000,
                            binaryUUID: "ABC-123",
                            binaryName: "MyApp",
                            offsetIntoBinaryTextSegment: 0x100,
                            subFrames: [
                                Frame(
                                    address: 0x3000,
                                    binaryUUID: "DEF-456",
                                    binaryName: "Foundation",
                                    offsetIntoBinaryTextSegment: 0x200,
                                    subFrames: nil
                                )
                            ]
                        )
                    ]
                )
            ]

            let flattened = flattenFrames(frames)
            XCTAssertEqual(flattened.count, 3)
            XCTAssertEqual(flattened[0].address, 0x1000)
            XCTAssertEqual(flattened[1].address, 0x2000)
            XCTAssertEqual(flattened[2].address, 0x3000)
        }

        func testFlattenFramesDeduplication() {
            let frames: [Frame] = [
                Frame(
                    address: 0x1000, binaryUUID: "ABC-123", binaryName: "MyApp", offsetIntoBinaryTextSegment: 0x100,
                    subFrames: nil),
                Frame(
                    address: 0x2000, binaryUUID: "ABC-123", binaryName: "MyApp", offsetIntoBinaryTextSegment: 0x100,
                    subFrames: nil),
                Frame(
                    address: 0x5000, binaryUUID: "DEF-456", binaryName: "Foundation",
                    offsetIntoBinaryTextSegment: 0x200, subFrames: nil),
            ]

            let flattened = flattenFrames(frames)
            XCTAssertEqual(flattened.count, 3)

            XCTAssertEqual(flattened[0].binaryUUID, "ABC-123")
            XCTAssertEqual(flattened[1].binaryUUID, "ABC-123")
            XCTAssertEqual(flattened[2].binaryUUID, "DEF-456")
        }

        func testFlattenEmptyFrames() {
            let flattened = flattenFrames([Frame]())
            XCTAssertTrue(flattened.isEmpty)
        }

        func testFlattenFramesPreservesUUID() {
            let frames: [Frame] = [
                Frame(
                    address: 0x1000, binaryUUID: "ABC-123", binaryName: "MyApp",
                    offsetIntoBinaryTextSegment: 0x100,
                    subFrames: [
                        Frame(
                            address: 0x2000, binaryUUID: "DEF-456", binaryName: "Foundation",
                            offsetIntoBinaryTextSegment: 0x200, subFrames: nil)
                    ]),
                Frame(
                    address: 0x3000, binaryUUID: nil, binaryName: "Unknown",
                    offsetIntoBinaryTextSegment: nil, subFrames: nil),
            ]

            let flattened = flattenFrames(frames)
            XCTAssertEqual(flattened.count, 3)
            XCTAssertEqual(flattened[0].binaryUUID, "ABC-123")
            XCTAssertEqual(flattened[1].binaryUUID, "DEF-456")
            XCTAssertNil(flattened[2].binaryUUID)
        }

        // MARK: - Exit Code Parsing

        func testParseExitCodeHex() {
            let code = parseExitCode(from: "Namespace SIGNAL, Code 0xb")
            XCTAssertEqual(code, 0xb)
        }

        func testParseExitCodeHexUpperCase() {
            let code = parseExitCode(from: "Namespace SIGNAL, Code 0X8badf00d")
            XCTAssertEqual(code, 0x8bad_f00d)
        }

        func testParseExitCodeDecimal() {
            let code = parseExitCode(from: "Namespace SIGNAL, Code 5 Trace/BPT trap: 5")
            XCTAssertEqual(code, 5)
        }

        func testParseExitCodeDecimalAtEnd() {
            let code = parseExitCode(from: "Namespace CODESIGNING, Code 1")
            XCTAssertEqual(code, 1)
        }

        func testParseExitCodeNoCode() {
            let code = parseExitCode(from: "Some random termination reason")
            XCTAssertNil(code)
        }

        func testParseExitCodeEmpty() {
            let code = parseExitCode(from: "")
            XCTAssertNil(code)
        }

        // MARK: - Exit Code Parsing (RBSTerminateContext)

        func testParseExitCodeRBSTerminateContext() {
            let code = parseExitCode(
                from:
                    "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:scene-update-watchdog processVisibility:Foreground>"
            )
            XCTAssertEqual(code, 0x8BAD_F00D)
        }

        func testParseExitCodeRBSTerminateContextWithPrefix() {
            let code = parseExitCode(
                from:
                    "FRONTBOARD 2343432205 <RBSTerminateContext| domain:10 code:0x8BADF00D explanation:scene-update-watchdog>"
            )
            XCTAssertEqual(code, 0x8BAD_F00D)
        }

        func testParseExitCodeRBSTerminateContextDecimal() {
            let code = parseExitCode(
                from: "<RBSTerminateContext| domain:10 code:42 explanation:test>"
            )
            XCTAssertEqual(code, 42)
        }

        func testParseExitCodeRBSTerminateContextLowerHex() {
            let code = parseExitCode(
                from: "<RBSTerminateContext| domain:10 code:0xdead>"
            )
            XCTAssertEqual(code, 0xDEAD)
        }

        // MARK: - VM Region Address Parsing

        func testParseVMRegionAddressZero() {
            let addr = parseVMRegionAddress(
                from:
                    "0 is not in any region. Bytes before following region: 4000000000 REGION TYPE START - END"
            )
            XCTAssertEqual(addr, 0)
        }

        func testParseVMRegionAddressHex() {
            let addr = parseVMRegionAddress(from: "0x1234 is not in any region.")
            XCTAssertEqual(addr, 0x1234)
        }

        func testParseVMRegionAddressDecimal() {
            let addr = parseVMRegionAddress(from: "4096 is not in any region.")
            XCTAssertEqual(addr, 4096)
        }

        func testParseVMRegionAddressEmpty() {
            let addr = parseVMRegionAddress(from: "")
            XCTAssertNil(addr)
        }

        // MARK: - OS Version Parsing

        func testParseOSVersionFull() {
            let info = parseOSVersion("iPhone OS 26.2.1 (23C71)")
            XCTAssertEqual(info.name, "iPhone OS")
            XCTAssertEqual(info.version, "26.2.1")
            XCTAssertEqual(info.build, "23C71")
        }

        func testParseOSVersionMacOS() {
            let info = parseOSVersion("macOS 15.1 (24B83)")
            XCTAssertEqual(info.name, "macOS")
            XCTAssertEqual(info.version, "15.1")
            XCTAssertEqual(info.build, "24B83")
        }

        func testParseOSVersionUnparseable() {
            let info = parseOSVersion("17.0")
            XCTAssertNil(info.name)
            XCTAssertEqual(info.version, "17.0")
            XCTAssertNil(info.build)
        }

        func testParseOSVersionEmpty() {
            let info = parseOSVersion("")
            XCTAssertNil(info.name)
            XCTAssertEqual(info.version, "")
            XCTAssertNil(info.build)
        }

        // MARK: - MetricKitRunIdHandler Hash Tests

        func testComputeHashReturnsNonZero() {
            let addresses: [NSNumber] = [0x1000, 0x2000, 0x3000]
            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            XCTAssertNotEqual(hash, 0)
        }

        func testComputeHashIsConsistent() {
            let addresses: [NSNumber] = [0x1000, 0x2000, 0x3000]
            let hash1 = MetricKitRunIdHandler.computeHash(from: addresses)
            let hash2 = MetricKitRunIdHandler.computeHash(from: addresses)
            XCTAssertEqual(hash1, hash2)
        }

        func testComputeHashDiffersForDifferentAddresses() {
            let addresses1: [NSNumber] = [0x1000, 0x2000, 0x3000]
            let addresses2: [NSNumber] = [0x1000, 0x2000, 0x4000]
            let hash1 = MetricKitRunIdHandler.computeHash(from: addresses1)
            let hash2 = MetricKitRunIdHandler.computeHash(from: addresses2)
            XCTAssertNotEqual(hash1, hash2)
        }

        func testComputeHashDiffersForDifferentOrder() {
            let addresses1: [NSNumber] = [0x1000, 0x2000, 0x3000]
            let addresses2: [NSNumber] = [0x3000, 0x2000, 0x1000]
            let hash1 = MetricKitRunIdHandler.computeHash(from: addresses1)
            let hash2 = MetricKitRunIdHandler.computeHash(from: addresses2)
            XCTAssertNotEqual(hash1, hash2)
        }

        func testComputeHashEmptyArray() {
            let hash = MetricKitRunIdHandler.computeHash(from: [])
            XCTAssertEqual(hash, 0)
        }

        func testComputeHashSingleAddress() {
            let hash = MetricKitRunIdHandler.computeHash(from: [0xDEAD_BEEF])
            XCTAssertNotEqual(hash, 0)
        }

        func testComputeHashLargeAddresses() {
            let addresses: [NSNumber] = [
                NSNumber(value: UInt64.max),
                NSNumber(value: UInt64.max - 1),
                NSNumber(value: UInt64.max - 2),
            ]
            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            XCTAssertNotEqual(hash, 0)
        }

        // MARK: - MetricKitRunIdHandler Encode Tests

        func testEncodeWritesSidecarFile() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            var writtenURL: URL?
            let success = handler.encode(runId: "550e8400e29b41d4a716446655440000") { name, ext in
                let url = tempDir.appendingPathComponent("\(name).\(ext)")
                writtenURL = url
                return url
            }

            XCTAssertTrue(success)
            XCTAssertNotNil(writtenURL)
            if let url = writtenURL {
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                let contents = try? String(contentsOf: url, encoding: .utf8)
                XCTAssertEqual(contents, "550e8400e29b41d4a716446655440000")
            }
        }

        func testEncodeStripsHyphens() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            var writtenURL: URL?
            let success = handler.encode(runId: "550e8400-e29b-41d4-a716-446655440000") { name, ext in
                let url = tempDir.appendingPathComponent("\(name).\(ext)")
                writtenURL = url
                return url
            }

            XCTAssertTrue(success)
            if let url = writtenURL {
                let contents = try? String(contentsOf: url, encoding: .utf8)
                // The stored runId should be the original with hyphens
                XCTAssertEqual(contents, "550e8400-e29b-41d4-a716-446655440000")
            }
        }

        func testEncodeFailsWhenPathProviderReturnsNil() {
            let handler = MetricKitRunIdHandler()

            let success = handler.encode(runId: "abc123") { _, _ in
                nil
            }

            XCTAssertFalse(success)
        }

        func testEncodeCreatesFileWithStacksymExtension() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            var receivedExtension: String?
            _ = handler.encode(runId: UUID().uuidString) { _, ext in
                receivedExtension = ext
                return tempDir.appendingPathComponent("test.\(ext)")
            }

            XCTAssertEqual(receivedExtension, "stacksym")
        }

        func testEncodeUsesHexHashAsFilename() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            var receivedName: String?
            _ = handler.encode(runId: UUID().uuidString) { name, ext in
                receivedName = name
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            XCTAssertNotNil(receivedName)
            // Name should be a 16-character hex string (64-bit hash)
            if let name = receivedName {
                XCTAssertEqual(name.count, 16)
                XCTAssertTrue(name.allSatisfy { $0.isHexDigit })
            }
        }

        // MARK: - Round Trip Tests

        func testEncodeProducesConsistentHash() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            var name1: String?
            var name2: String?

            _ = handler.encode(runId: "550e8400e29b41d4a716446655440000") { name, ext in
                name1 = name
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            _ = handler.encode(runId: "550e8400e29b41d4a716446655440000") { name, ext in
                name2 = name
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            XCTAssertEqual(name1, name2, "Same run ID should produce same hash filename")
        }

        func testEncodeFailsWithWrongLengthRunId() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            // Too short (not 32 chars after stripping hyphens)
            let success1 = handler.encode(runId: "abc123") { name, ext in
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }
            XCTAssertFalse(success1, "Should fail with run ID shorter than 32 chars")

            // Too long
            let success2 = handler.encode(runId: "550e8400e29b41d4a716446655440000extra") { name, ext in
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }
            XCTAssertFalse(success2, "Should fail with run ID longer than 32 chars")
        }

        func testExpectedFrameCountMatchesUUIDLength() {
            // UUID without hyphens is 32 hex characters
            let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            XCTAssertEqual(uuid.count, MetricKitRunIdHandler.expectedDataFrameCount)
        }

        func testDecodeFindsEncodedRunId() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            let runId = UUID().uuidString
            let strippedRunId = runId.replacingOccurrences(of: "-", with: "")

            // Use a separate threadcrumb to get addresses for the same message
            let threadcrumb = KSCrashThreadcrumb(identifier: "test")
            let addresses = threadcrumb.log(strippedRunId)

            XCTAssertEqual(addresses.count, MetricKitRunIdHandler.expectedDataFrameCount)

            // Compute hash and write sidecar manually (simulating what encode does)
            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            let name = String(format: "%016llx", hash)
            let sidecarURL = tempDir.appendingPathComponent("\(name).stacksym")
            try? runId.write(to: sidecarURL, atomically: true, encoding: .utf8)

            // Create mock CallStackData with 39 frames (4 overhead + 32 data + 3 overhead)
            // Stack layout: indices 0-3 overhead, 4-35 data, 36-38 overhead
            var stackFrames: [StackFrame] = []

            // 4 overhead frames at top (indices 0-3)
            for i in 0..<4 {
                stackFrames.append(
                    StackFrame(
                        instructionAddr: UInt64(0xF000 + i),
                        objectAddr: nil,
                        objectName: "libsystem",
                        objectUUID: "OVERHEAD-UUID"
                    ))
            }

            // 32 data frames (indices 4-35)
            for addr in addresses {
                stackFrames.append(
                    StackFrame(
                        instructionAddr: addr.uint64Value,
                        objectAddr: nil,
                        objectName: "TestBinary",
                        objectUUID: "TEST-UUID-1234"
                    ))
            }

            // 3 overhead frames at bottom (indices 36-38)
            for i in 0..<3 {
                stackFrames.append(
                    StackFrame(
                        instructionAddr: UInt64(0xE000 + i),
                        objectAddr: nil,
                        objectName: "libpthread",
                        objectUUID: "PTHREAD-UUID"
                    ))
            }

            XCTAssertEqual(stackFrames.count, MetricKitRunIdHandler.expectedTotalFrameCount)

            let backtrace = Backtrace(contents: stackFrames, skipped: 0)
            let thread = Report.Thread(
                backtrace: backtrace,
                crashed: false,
                currentThread: false,
                index: 0
            )
            let callStackData = CallStackData(
                threads: [thread],
                crashedThreadIndex: 0,
                binaryImages: []
            )

            // Decode should find the run ID
            let decoded = handler.decode(from: callStackData) { name, ext in
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            XCTAssertEqual(decoded, runId, "Decode should return the encoded run ID")
        }

        func testDecodeReusesRunIdForRepeatedDiagnosticsFromSameRun() {
            // A single app run can deliver multiple diagnostics (e.g. several non-fatal hangs),
            // each sharing one threadcrumb sidecar. Decoding removes the sidecar, so the handler
            // must cache the run ID and keep resolving later diagnostics from the same run.
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let runId = UUID().uuidString
            let strippedRunId = runId.replacingOccurrences(of: "-", with: "")
            let threadcrumb = KSCrashThreadcrumb(identifier: "test")
            let addresses = threadcrumb.log(strippedRunId)

            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            let name = String(format: "%016llx", hash)
            let sidecarURL = tempDir.appendingPathComponent("\(name).stacksym")
            try? runId.write(to: sidecarURL, atomically: true, encoding: .utf8)

            var stackFrames: [StackFrame] = []
            for i in 0..<4 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xF000 + i), objectName: "libsystem"))
            }
            for addr in addresses {
                stackFrames.append(StackFrame(instructionAddr: addr.uint64Value, objectName: "TestBinary"))
            }
            for i in 0..<3 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xE000 + i), objectName: "libpthread"))
            }

            let thread = Report.Thread(
                backtrace: Backtrace(contents: stackFrames, skipped: 0),
                crashed: false, currentThread: false, index: 0)
            let callStackData = CallStackData(threads: [thread], crashedThreadIndex: 0, binaryImages: [])
            let provider: MetricKitRunIdHandler.SidecarPathProvider = { name, ext in
                tempDir.appendingPathComponent("\(name).\(ext)")
            }

            let first = handler.decode(from: callStackData, pathProvider: provider)
            XCTAssertEqual(first, runId)
            // The sidecar is consumed by the first decode.
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))

            // A second diagnostic from the same run still resolves, served from the cache.
            let second = handler.decode(from: callStackData, pathProvider: provider)
            XCTAssertEqual(second, runId, "Repeated diagnostics from the same run must keep the run ID")
        }

        func testConcurrentDecodesOfSameRunAllResolve() {
            // The legacy subscriber and the iOS 27 memory stream can decode diagnostics from the
            // same dead run on different threads at once. Decoding consumes the shared sidecar,
            // so every concurrent decode must still resolve (one from the file, the rest from
            // the cache), never nil.
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let runId = UUID().uuidString
            let strippedRunId = runId.replacingOccurrences(of: "-", with: "")
            let threadcrumb = KSCrashThreadcrumb(identifier: "test")
            let addresses = threadcrumb.log(strippedRunId)

            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            let name = String(format: "%016llx", hash)
            let sidecarURL = tempDir.appendingPathComponent("\(name).stacksym")
            try? runId.write(to: sidecarURL, atomically: true, encoding: .utf8)

            var stackFrames: [StackFrame] = []
            for i in 0..<4 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xF000 + i), objectName: "libsystem"))
            }
            for addr in addresses {
                stackFrames.append(StackFrame(instructionAddr: addr.uint64Value, objectName: "TestBinary"))
            }
            for i in 0..<3 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xE000 + i), objectName: "libpthread"))
            }

            let thread = Report.Thread(
                backtrace: Backtrace(contents: stackFrames, skipped: 0),
                crashed: false, currentThread: false, index: 0)
            let callStackData = CallStackData(threads: [thread], crashedThreadIndex: 0, binaryImages: [])
            let provider: @Sendable (String, String) -> URL? = { name, ext in
                tempDir.appendingPathComponent("\(name).\(ext)")
            }

            let iterations = 8
            let resultsLock = NSLock()
            // Guarded by resultsLock.
            nonisolated(unsafe) var results: [String?] = []
            DispatchQueue.concurrentPerform(iterations: iterations) { _ in
                let decoded = handler.decode(from: callStackData, pathProvider: provider)
                resultsLock.lock()
                results.append(decoded)
                resultsLock.unlock()
            }

            XCTAssertEqual(results.count, iterations)
            XCTAssertTrue(
                results.allSatisfy { $0 == runId },
                "Every concurrent decode of the same run must resolve its run ID, got \(results)")
        }

        func testDecodeReturnsNilWhenNoMatchingFrames() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            // Create CallStackData with random addresses (no matching sidecar)
            let stackFrames = (0..<32).map { i in
                StackFrame(
                    instructionAddr: UInt64(0x1000 + i),
                    objectAddr: nil,
                    objectName: "TestBinary",
                    objectUUID: "TEST-UUID-1234"
                )
            }
            let backtrace = Backtrace(contents: stackFrames, skipped: 0)
            let thread = Report.Thread(
                backtrace: backtrace,
                crashed: false,
                currentThread: false,
                index: 0
            )
            let callStackData = CallStackData(
                threads: [thread],
                crashedThreadIndex: 0,
                binaryImages: []
            )

            let decoded = handler.decode(from: callStackData) { name, ext in
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            XCTAssertNil(decoded, "Decode should return nil when no matching sidecar exists")
        }

        func testDecodeReturnsNilForEmptySidecar() {
            // An empty (or whitespace-only) sidecar is not a usable run ID; decode must treat
            // it as a miss rather than returning or caching the empty string.
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let threadcrumb = KSCrashThreadcrumb(identifier: "test")
            let addresses = threadcrumb.log(UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let hash = MetricKitRunIdHandler.computeHash(from: addresses)
            let name = String(format: "%016llx", hash)
            try? "  \n".write(
                to: tempDir.appendingPathComponent("\(name).stacksym"), atomically: true, encoding: .utf8)

            var stackFrames: [StackFrame] = []
            for i in 0..<4 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xF000 + i), objectName: "libsystem"))
            }
            for addr in addresses {
                stackFrames.append(StackFrame(instructionAddr: addr.uint64Value, objectName: "TestBinary"))
            }
            for i in 0..<3 {
                stackFrames.append(StackFrame(instructionAddr: UInt64(0xE000 + i), objectName: "libpthread"))
            }

            let thread = Report.Thread(
                backtrace: Backtrace(contents: stackFrames, skipped: 0),
                crashed: false, currentThread: false, index: 0)
            let callStackData = CallStackData(threads: [thread], crashedThreadIndex: 0, binaryImages: [])

            let sidecar = tempDir.appendingPathComponent("\(name).stacksym")

            let decoded = handler.decode(from: callStackData) { name, ext in
                tempDir.appendingPathComponent("\(name).\(ext)")
            }
            XCTAssertNil(decoded, "An empty sidecar must decode to nil, not an empty run ID")

            // Recreate the (still empty) sidecar and decode again. The cache lookup runs before
            // the file read, so the only way this returns non-nil is if the first pass cached the
            // empty string. It must stay a miss.
            try? "  \n".write(to: sidecar, atomically: true, encoding: .utf8)
            let decodedAgain = handler.decode(from: callStackData) { name, ext in
                tempDir.appendingPathComponent("\(name).\(ext)")
            }
            XCTAssertNil(decodedAgain, "An empty sidecar must not be cached and returned later")
        }

        func testDecodeReturnsNilWhenNotEnoughFrames() {
            let handler = MetricKitRunIdHandler()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            defer { try? FileManager.default.removeItem(at: tempDir) }

            // Create CallStackData with fewer than expectedFrameCount frames
            let stackFrames = (0..<10).map { i in
                StackFrame(
                    instructionAddr: UInt64(0x1000 + i),
                    objectAddr: nil,
                    objectName: "TestBinary",
                    objectUUID: "TEST-UUID-1234"
                )
            }
            let backtrace = Backtrace(contents: stackFrames, skipped: 0)
            let thread = Report.Thread(
                backtrace: backtrace,
                crashed: false,
                currentThread: false,
                index: 0
            )
            let callStackData = CallStackData(
                threads: [thread],
                crashedThreadIndex: 0,
                binaryImages: []
            )

            let decoded = handler.decode(from: callStackData) { name, ext in
                return tempDir.appendingPathComponent("\(name).\(ext)")
            }

            XCTAssertNil(decoded, "Decode should return nil when not enough frames")
        }
    }

    // MARK: - Monitor capabilities

    @available(iOS 14.0, macOS 12.0, *)
    final class MetricKitMonitorCapabilityTests: XCTestCase {
        func testMetricKitContributesNoReportSectionAndNoStitch() {
            // MetricKit builds whole reports of its own from a diagnostic payload; it writes
            // no section into someone else's report and stitches nothing. Declaring neither
            // capability keeps both C hooks NULL, so it costs no empty section on every
            // report and no pass through the stitch loop.
            let bridge = MetricKitMonitor.plugin(.init())
            XCTAssertNil(bridge.api.pointee.writeInReportSection)
            XCTAssertNil(bridge.api.pointee.createStitchedReport)
        }
    }

#endif

/// A report id for a small test number: one deterministic UUID per value.
private func testReportID(_ value: Int) -> Report.ID {
    Report.ID(
        uuid: UUID(
            uuid: (
                0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0,
                UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
                UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)
            )))
}

/// Lets the KSCrashTests bundle, when its suites are going to run in this
/// process, make its one install before this suite installs in
/// extension-reporting mode: those suites can only skip when they lose the
/// race, while this one attaches to a live pipeline and keeps running. Decided
/// on what the run selected, not on what the bundle holds, so a filtered run
/// of this suite alone still exercises the extension-reporting install. See
/// .claude/rules/testing.md.
private func letTheInstallSuiteClaimTheProcess() {
    // The runner names the selection in a `-XCTest` argument: `All`, or a
    // comma list of `Module.Class/test`. The default suite is no use here; it
    // holds every test in the bundle whatever was selected.
    let arguments = ProcessInfo.processInfo.arguments
    var runsInstallSuite = true
    if let index = arguments.firstIndex(of: "-XCTest"), index + 1 < arguments.count {
        let selection = arguments[index + 1]
        runsInstallSuite =
            selection == "All" || selection.split(separator: ",").contains { $0.hasPrefix("KSCrashTests.") }
    }
    guard runsInstallSuite, let claim = NSClassFromString("KSCrashTestsInstallClaim") as? NSObject.Type else {
        return
    }
    _ = claim.perform(NSSelectorFromString("claim"))
}
