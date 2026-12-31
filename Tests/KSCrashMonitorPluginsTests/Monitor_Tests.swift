//
//  Monitor_Tests.swift
//
//  Created by Alexander Cohen on 2026-07-11.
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

import KSCrashRecordingCore
import KSCrashReportModel
import KSCrashSwiftCore
import KSCrashTestTools
import XCTest

@testable import KSCrashMonitorPlugins

/// The Monitor wrapper's C-facing lifecycle, driven the way the monitor pipeline drives it:
/// through the api table's function pointers. The payload roundtrip (host.handle →
/// writeReportSection) is covered end-to-end by the corpse capture tests.
final class Monitor_Tests: XCTestCase {

    final class TestMonitor: CrashMonitor {
        typealias EventPayload = String
        static let id = "TestMonitor"

        let host: MonitorHost<String>

        struct State {
            /// true for each install, false for each uninstall, in order.
            var changes: [Bool] = []
            /// What the system said while each change was being delivered.
            var systemStateDuringChanges: [Bool] = []
            var allInstalledCount = 0
            var runContextReadyCount = 0
        }
        let state = UnfairLock(State())
        var changes: [Bool] { state.withLock { $0.changes } }
        var systemStateDuringChanges: [Bool] { state.withLock { $0.systemStateDuringChanges } }
        var allInstalledCount: Int { state.withLock { $0.allInstalledCount } }
        var runContextReadyCount: Int { state.withLock { $0.runContextReadyCount } }

        init(host: MonitorHost<String>, configuration: Void) { self.host = host }
        func install() -> Bool {
            let running = kscm_isMonitorRunning(Self.id)
            state.withLock {
                $0.changes.append(true)
                $0.systemStateDuringChanges.append(running)
            }
            return true
        }
        func uninstall() {
            let running = kscm_isMonitorRunning(Self.id)
            state.withLock {
                $0.changes.append(false)
                $0.systemStateDuringChanges.append(running)
            }
        }
        func allMonitorsDidInstall() { state.withLock { $0.allInstalledCount += 1 } }
        func runContextDidBecomeReady() { state.withLock { $0.runContextReadyCount += 1 } }
    }

    private func install(_ core: MonitorCore) {
        var callbacks = KSCrash_ExceptionHandlerCallbacks()
        withUnsafeMutablePointer(to: &callbacks) { core.api.pointee.`init`($0, core.api.pointee.context) }
    }

    func testIdentityComesFromTheMonitorType() {
        let monitor = Monitor(TestMonitor.self)
        let api = monitor.api.pointee
        XCTAssertEqual(api.monitorId.map { String(cString: $0) }, "TestMonitor")
        XCTAssertEqual(api.flags, .plugin)
    }

    func testMonitorExistsBeforeInstall() {
        let monitor = Monitor(TestMonitor.self)
        XCTAssertFalse(monitor.isRegistered)
        _ = monitor.monitor  // non-optional: reachable immediately, eager instantiation.
        install(monitor)
        XCTAssertTrue(monitor.isRegistered)
    }

    func testEachInstallAndUninstallIsDeliveredOnce() {
        let monitor = Monitor(TestMonitor.self)
        let api = monitor.api.pointee
        XCTAssertTrue(monitortest_addPlugin(monitor.api))
        defer { monitortest_remove(TestMonitor.id) }

        XCTAssertFalse(kscm_isMonitorRunning(TestMonitor.id))
        monitortest_install(TestMonitor.id)
        monitortest_install(TestMonitor.id)  // repeat: already running, so not told again
        monitortest_uninstall(TestMonitor.id)

        XCTAssertEqual(monitor.monitor.changes, [true, false])
        XCTAssertFalse(kscm_isMonitorRunning(TestMonitor.id))

        api.notifyAllMonitorsInstalled(api.context)
        XCTAssertEqual(monitor.monitor.allInstalledCount, 1)
        XCTAssertEqual(monitor.monitor.runContextReadyCount, 0)
        api.notifyRunContextReady(api.context)
        XCTAssertEqual(monitor.monitor.runContextReadyCount, 1)
        XCTAssertEqual(monitor.monitor.allInstalledCount, 1)
    }

    final class ConfiguredMonitor: CrashMonitor {
        struct Options { let name: String }
        static let id = "ConfiguredMonitor"

        let host: MonitorHost<Void>
        let options: Options

        init(host: MonitorHost<Void>, configuration: Options) {
            self.host = host
            self.options = configuration
        }
    }

    func testConfigurationIsDeliveredAtInstantiation() {
        let monitor = Monitor(ConfiguredMonitor.self, .init(name: "configured"))
        install(monitor)
        XCTAssertEqual(monitor.monitor.options.name, "configured")
    }

    // The monitor exists from construction, so it hears an install even when that lands
    // before the bridge is registered.
    func testAnInstallBeforeRegistrationReachesTheMonitor() {
        let monitor = Monitor(TestMonitor.self)
        let api = monitor.api.pointee
        XCTAssertTrue(api.onInstall(api.context))
        XCTAssertEqual(
            monitor.monitor.changes, [true],
            "the monitor exists from construction, so it hears every change")
    }

    func testRemovedMonitorLeavesTheRegistryAndItsIDFree() {
        do {
            let monitor = Monitor(TestMonitor.self)
            XCTAssertTrue(monitortest_addPlugin(monitor.api))
            XCTAssertNotNil(kscm_getMonitor(TestMonitor.id))
            monitortest_remove(TestMonitor.id)
        }
        XCTAssertNil(kscm_getMonitor(TestMonitor.id))
        // The id is free again: a second bridge with the same id registers.
        let again = Monitor(TestMonitor.self)
        XCTAssertTrue(monitortest_addPlugin(again.api))
        monitortest_remove(TestMonitor.id)
    }

    final class SectionMonitor: ReportSectionWriting {
        static let id = "SectionMonitor"
        init(host: MonitorHost<Void>, configuration: Void) {}
        func writeReportSection(payload: Void, writer: ReportSectionWriter) {
            writer.add("custom_key", "custom_value")
        }
    }

    func testReportSectionIsWrittenDirectlyIntoTheWritersFence() {
        // The crash-time writer opens the monitor's section itself (KSCrashReportC_Tests
        // pins that side). A bridge that opened a section of its own would double-nest
        // every section written through the layer.
        let bridge = Monitor(SectionMonitor.self)
        recordedWriterEvents = []
        var writer = makeRecordingWriter()
        var context = KSCrash_MonitorContext()
        withUnsafePointer(to: &context) { context in
            withUnsafePointer(to: &writer) { writer in
                bridge.api.pointee.writeInReportSection(context, writer, bridge.api.pointee.context)
            }
        }
        XCTAssertEqual(recordedWriterEvents, ["string custom_key=custom_value"])
    }

    final class ConfiguringSectionMonitor: ReportSectionWriting {
        static let id = "ConfiguringSectionMonitor"
        let host: MonitorHost<String>
        init(host: MonitorHost<String>, configuration: Void) { self.host = host }
        func writeReportSection(payload: String, writer: ReportSectionWriter) {
            writer.add("payload", payload)
        }
    }

    func testConfigureCannotClobberThePayloadBox() {
        // `configure` receives the raw context, and setting callbackContext on it is exactly
        // what the hand-rolled monitors did, so a port will reach for it. The box has to be
        // written after configure runs, or the write side reinterprets whatever was left
        // there as a PayloadBox.
        //
        // The section is written from inside handleWithResult, where the real pipeline
        // writes it: the box only lives for the duration of the handle call.
        let bridge = Monitor(ConfiguringSectionMonitor.self)
        var context = KSCrash_MonitorContext()
        var writer = makeRecordingWriter()
        var decoy = 0xDEAD_BEEF
        recordedWriterEvents = []

        withUnsafeMutablePointer(to: &context) { contextPointer in
            withUnsafePointer(to: &writer) { writerPointer in
                eventContext = contextPointer
                sectionWriterUnderTest = writerPointer
                bridgeUnderTest = bridge.api

                var callbacks = KSCrash_ExceptionHandlerCallbacks()
                callbacks.notify = { _, _ in eventContext }
                callbacks.handleWithResult = { ctx, _, _ in
                    // The report id is left unset, so handle() ends up throwing .notWritten.
                    // The section is written before that, which is all this test is about.
                    let api = bridgeUnderTest!
                    api.pointee.writeInReportSection(ctx, sectionWriterUnderTest, api.pointee.context)
                }
                withUnsafeMutablePointer(to: &callbacks) {
                    bridge.api.pointee.`init`($0, bridge.api.pointee.context)
                }

                withUnsafeMutableBytes(of: &decoy) { decoyBytes in
                    _ = try? bridge.monitor.host.handle(payload: "kept", requirements: .nonFatal) { ctx in
                        ctx.pointee.callbackContext = decoyBytes.baseAddress
                    }
                }
            }
        }
        XCTAssertEqual(recordedWriterEvents, ["string payload=kept"])
    }

    func testAnEventThatWouldSuspendThisProcessIsRefusedBeforeItReachesThePipeline() {
        // Raising it would suspend every other thread, then run this monitor's Swift while they
        // stay suspended. The bridge is never installed, so an event that gets as far as the
        // pipeline throws .notRegistered instead.
        let bridge = Monitor(TestMonitor.self)
        var local = EventRequirements.nonFatal
        local.shouldRecordAllThreads = 1
        XCTAssertThrowsError(try bridge.monitor.host.handle(payload: nil, requirements: local) { _ in }) {
            XCTAssertEqual($0 as? MonitorHost<String>.EventError, .suspendsThisProcess)
        }

        // About another process, recording all threads suspends nothing here.
        XCTAssertThrowsError(
            try bridge.monitor.host.handle(payload: nil, requirements: .fatalRemoteSubject) { _ in }
        ) {
            XCTAssertEqual($0 as? MonitorHost<String>.EventError, .notRegistered)
        }
    }

    /// How a test stitcher's next call ends.
    enum Outcome {
        case succeed
        case tryAgain
        case fail
    }

    struct OtherError: Error {}

    static func name(of scope: SidecarScope) -> String {
        switch scope {
        case .report: return "report"
        case .run: return "run"
        case .final: return "final"
        }
    }

    final class StitchMonitor: ReportStitching {
        static let id = "StitchMonitor"
        let host: MonitorHost<Void>
        let outcome = UnfairLock(Outcome.succeed)
        init(host: MonitorHost<Void>, configuration: Void) { self.host = host }

        func stitchData(_ context: StitchContext) throws -> Metadata? {
            switch outcome.withLock({ $0 }) {
            case .tryAgain: throw StitchError.tryAgain
            case .fail: throw OtherError()
            case .succeed: break
            }
            var data = Metadata()
            data["sidecar"] = context.sidecarURL?.lastPathComponent ?? "none"
            data["scope"] = Monitor_Tests.name(of: context.scope)
            data["run"] = context.runID?.description
            data["integral"] = 2.0
            return data
        }
    }

    final class EditMonitor: ReportEditing {
        static let id = "EditMonitor"
        let host: MonitorHost<Void>
        let outcome = UnfairLock(Outcome.succeed)
        init(host: MonitorHost<Void>, configuration: Void) { self.host = host }

        func editReport(_ report: inout ReportPatch, _ context: StitchContext) throws {
            try report.set(Monitor_Tests.name(of: context.scope), at: .init("scope"))
            switch outcome.withLock({ $0 }) {
            case .tryAgain: throw StitchError.tryAgain
            case .fail: throw OtherError()
            case .succeed: break
            }
        }
    }

    /// Calls the stitchData slot the way the store does, and decodes what it handed back.
    private func stitchData(
        _ api: KSCrashMonitorAPI, _ report: [String: Any], path: String?, scope: SidecarScope
    ) throws -> (done: Bool, data: [String: Any]?, text: String?) {
        var payload = KSCrashStitchPayload()
        let done: Bool
        if let path {
            done = path.withCString { api.stitchData(report as CFDictionary, $0, scope, &payload, api.context) }
        } else {
            done = api.stitchData(report as CFDictionary, nil, scope, &payload, api.context)
        }
        defer { free(payload.json) }
        guard let json = payload.json else { return (done, nil, nil) }
        let data = Data(bytes: json, count: payload.length)
        return (
            done, try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]),
            String(data: data, encoding: .utf8)
        )
    }

    func testStitchDataHandsBackTheMonitorsDataAsJSON() throws {
        let monitor = Monitor(StitchMonitor.self)
        let api = monitor.api.pointee
        install(monitor)

        let runID = "4c1b2f3e-0000-4000-8000-000000000001"
        let result = try stitchData(api, ["report": ["run_id": runID]], path: "/x/run.ksscr", scope: .run)
        XCTAssertTrue(result.done)
        let data = try XCTUnwrap(result.data)
        XCTAssertEqual(data["sidecar"] as? String, "run.ksscr")
        XCTAssertEqual(data["scope"] as? String, "run")
        XCTAssertEqual(data["run"] as? String, runID, "the context carries the report's run id")
        let text = try XCTUnwrap(result.text)
        XCTAssertTrue(text.contains("\"integral\":2"), text)
        XCTAssertFalse(text.contains("2.0"), "JSON makes no difference between 2.0 and 2: \(text)")

        let final = try stitchData(api, [:], path: nil, scope: .final)
        XCTAssertEqual(final.data?["sidecar"] as? String, "none", "the final pass has no sidecar file")
    }

    func testOnlyTryAgainMakesStitchDataAskForAnotherTry() throws {
        let monitor = Monitor(StitchMonitor.self)
        let api = monitor.api.pointee
        install(monitor)

        monitor.monitor.outcome.withLock { $0 = .fail }
        let failed = try stitchData(api, [:], path: "/x/run.ksscr", scope: .run)
        XCTAssertTrue(failed.done, "any other throw is nothing to add")
        XCTAssertNil(failed.data)

        monitor.monitor.outcome.withLock { $0 = .tryAgain }
        let retried = try stitchData(api, [:], path: "/x/run.ksscr", scope: .run)
        XCTAssertFalse(retried.done)
        XCTAssertNil(retried.data)
    }

    func testEditReportEditsThroughAPatch() throws {
        let monitor = Monitor(EditMonitor.self)
        let api = monitor.api.pointee
        install(monitor)

        let edited = api.createEditedReport(["a": 1] as CFDictionary, nil, SidecarScope.final, api.context)
        let report = try XCTUnwrap(edited?.takeRetainedValue() as? [String: Any])
        XCTAssertEqual(report["a"] as? Int, 1)
        XCTAssertEqual(report["scope"] as? String, "final")
    }

    func testAThrowingEditIsDiscardedAndOnlyTryAgainAsksForAnotherTry() throws {
        let monitor = Monitor(EditMonitor.self)
        let api = monitor.api.pointee
        install(monitor)

        monitor.monitor.outcome.withLock { $0 = .fail }
        let failed = api.createEditedReport(["a": 1] as CFDictionary, nil, SidecarScope.run, api.context)
        let report = try XCTUnwrap(failed?.takeRetainedValue() as? [String: Any])
        XCTAssertEqual(report as NSDictionary, ["a": 1], "the edit made before the throw is gone")

        monitor.monitor.outcome.withLock { $0 = .tryAgain }
        XCTAssertNil(api.createEditedReport(["a": 1] as CFDictionary, nil, SidecarScope.run, api.context))
    }

    func testAMonitorCountsAsRunningOnlyBetweenItsInstallAndItsUninstall() {
        // Running once it has finished starting, and no longer running once it starts stopping.
        let monitor = Monitor(TestMonitor.self)
        XCTAssertTrue(monitortest_addPlugin(monitor.api))
        defer { monitortest_remove(TestMonitor.id) }
        XCTAssertFalse(kscm_isMonitorRunning(TestMonitor.id))

        monitortest_install(TestMonitor.id)
        XCTAssertTrue(kscm_isMonitorRunning(TestMonitor.id))
        monitortest_uninstall(TestMonitor.id)
        XCTAssertFalse(kscm_isMonitorRunning(TestMonitor.id))
        XCTAssertEqual(monitor.monitor.changes, [true, false])
        XCTAssertEqual(monitor.monitor.systemStateDuringChanges, [false, false])
    }

    func testTheBridgeFindsTheRegisteredCopyOfItsTable() {
        // Install registers a copy of each plugin's table, not the bridge's own.
        let monitor = Monitor(TestMonitor.self)
        let copy = UnsafeMutablePointer<KSCrashMonitorAPI>.allocate(capacity: 1)
        copy.initialize(to: monitor.api.pointee)
        defer { copy.deallocate() }
        XCTAssertTrue(monitortest_addPlugin(copy))
        defer { monitortest_remove(TestMonitor.id) }

        monitortest_install(TestMonitor.id)
        XCTAssertTrue(kscm_isMonitorRunning(TestMonitor.id))
        XCTAssertEqual(monitor.monitor.changes, [true], "the copy carries the bridge as its context")
    }

    func testWithoutUnsafeCallbacksThereIsNoHook() {
        // A crash handler calls this slot for every running plugin, so it must never be Swift.
        let monitor = Monitor(TestMonitor.self)
        XCTAssertNil(monitor.api.pointee.willHandleEvent)
    }

    final class UnsafeCallbacksMonitor: CrashMonitor {
        static let id = "UnsafeCallbacksMonitor"
        // Stands in for a C function; a test is not a crash handler.
        static let hook: UnsafeMonitorCallbacks.WillHandleEvent = { eventContext, _ in
            eventContext?.pointee.omitBinaryImages = true
        }
        init(host: MonitorHost<Void>, configuration: Void) {}
        var unsafeCallbacks: UnsafeMonitorCallbacks {
            UnsafeMonitorCallbacks(willHandleEvent: Self.hook)
        }
    }

    func testWillHandleEventRunsInsideTheCrashHandlerWhileEnabled() {
        let monitor = Monitor(UnsafeCallbacksMonitor.self)
        XCTAssertEqual(
            unsafeBitCast(monitor.api.pointee.willHandleEvent, to: UnsafeRawPointer?.self),
            unsafeBitCast(UnsafeCallbacksMonitor.hook, to: UnsafeRawPointer?.self))

        var list = KSCrashMonitorAPIList()
        XCTAssertTrue(kscmr_addPluginMonitor(&list, monitor.api))
        defer { kscmr_removeMonitor(&list, UnsafeCallbacksMonitor.id) }
        var context = KSCrash_MonitorContext()
        context.requirements.asyncSafety = 1

        kscmr_willHandleEvent(&list, &context)
        XCTAssertFalse(context.omitBinaryImages, "the hook stays off while the monitor is disabled")

        kscmr_installMonitor(&list, UnsafeCallbacksMonitor.id)
        kscmr_willHandleEvent(&list, &context)
        XCTAssertTrue(context.omitBinaryImages)
    }

    func testAMonitorDeclaringNoReportWorkLeavesBothHooksNull() {
        // TestMonitor conforms to neither capability, so the C side skips it outright: the
        // report writer opens no section for it and the stitch passes leave it out. Both
        // callers guard on NULL, which is what makes silence free rather than an empty
        // object and a dictionary round trip on every report.
        let monitor = Monitor(TestMonitor.self)
        install(monitor)
        XCTAssertNil(monitor.api.pointee.writeInReportSection)
        XCTAssertNil(monitor.api.pointee.stitchData)
        XCTAssertNil(monitor.api.pointee.createEditedReport)
    }

    func testDeclaredCapabilitiesInstallTheirHooks() {
        // Held in locals: the bridge owns `api`, so reading through a temporary's pointer
        // would be reading freed memory.
        let writes = Monitor(SectionMonitor.self)
        XCTAssertNotNil(writes.api.pointee.writeInReportSection)
        XCTAssertNil(
            writes.api.pointee.createEditedReport, "writing a section says nothing about stitching")
        XCTAssertNil(writes.api.pointee.stitchData)

        let stitches = Monitor(StitchMonitor.self)
        XCTAssertNotNil(stitches.api.pointee.stitchData)
        XCTAssertNil(stitches.api.pointee.createEditedReport, "adding data says nothing about editing")
        XCTAssertNil(
            stitches.api.pointee.writeInReportSection, "stitching says nothing about writing a section")

        let edits = Monitor(EditMonitor.self)
        XCTAssertNotNil(edits.api.pointee.createEditedReport)
        XCTAssertNil(edits.api.pointee.stitchData, "editing says nothing about adding data")
    }
}

// MARK: - Recording writer

/// What the bridge asked of a `ReportWriter`. File scope, because the writer's function
/// pointers must be non-capturing closures.
private nonisolated(unsafe) var recordedWriterEvents: [String] = []

/// The context `notify` hands back, for the same reason: the callbacks table's function
/// pointers must be non-capturing closures.
private nonisolated(unsafe) var eventContext: UnsafeMutablePointer<KSCrash_MonitorContext>?
private nonisolated(unsafe) var sectionWriterUnderTest: UnsafePointer<ReportWriter>?
private nonisolated(unsafe) var bridgeUnderTest: UnsafeMutablePointer<KSCrashMonitorAPI>?

private func makeRecordingWriter() -> ReportWriter {
    var writer = ReportWriter()
    writer.beginObject = { _, name in
        recordedWriterEvents.append("begin " + (name.map { String(cString: $0) } ?? ""))
    }
    writer.beginArray = { _, name in
        recordedWriterEvents.append("array " + (name.map { String(cString: $0) } ?? ""))
    }
    writer.endContainer = { _ in recordedWriterEvents.append("end") }
    writer.addStringElement = { _, name, value in
        recordedWriterEvents.append("string \(String(cString: name!))=\(String(cString: value!))")
    }
    return writer
}
