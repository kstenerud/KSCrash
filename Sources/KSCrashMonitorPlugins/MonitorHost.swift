//
//  MonitorHost.swift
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

import Darwin
import Foundation
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import KSCrashSwiftCore

/// A monitor's typed connection to the exception-handling pipeline, injected through
/// `CrashMonitor.init(host:configuration:)`.
///
/// The host goes live when the bridge is added to the pipeline; before then `handle` throws
/// `.notRegistered` and
/// the sidecar accessors return nil.
public struct MonitorHost<Payload>: Sendable {
    /// The bridge, which owns the callbacks and the api identity. Unowned
    /// to break the cycle: the bridge owns the monitor that holds this host, and a host lives
    /// exactly as long as its bridge.
    private unowned let bridge: MonitorCore

    init(bridge: MonitorCore) {
        self.bridge = bridge
    }

    public enum EventError: Error {
        /// The event was raised before the monitor's bridge joined the pipeline, so there
        /// was nothing to raise it to. A caller error: wait for the install.
        case notRegistered
        /// A report was already being written and this event declared
        /// ``EventRequirements/yieldsToReportInFlight``, so it was dropped.
        ///
        /// The event asked to be dropped in this case, so nothing went wrong.
        case yielded
        /// The pipeline is not accepting events: it is shutting down, or handling a recrash
        /// flood whose bail-out context must not be touched.
        case refused
        /// The pipeline accepted the event but produced no report.
        case notWritten
        /// The event asked to record every thread of this process, which means suspending
        /// them while the report is written. A monitor's own code runs during that write, and
        /// a suspended thread can hold a lock it needs, so such an event is never raised. A
        /// caller error: record all threads only for a subject other than this process.
        case suspendsThisProcess
    }

    /// A report the pipeline wrote for one handled event.
    public struct WrittenReport {
        /// The store's ID for the report, or nil when the event wrote to a file of its own
        /// (the store mints no ID there).
        public let id: Report.ID?
        /// The report file's location, when the pipeline reported one.
        public let url: URL?
    }

    /// Runs one event through the pipeline: notify → monitor-context fill → `configure` for the
    /// raw per-event fields → payload boxing → handle. Returns the written report.
    ///
    /// A nil `payload` writes the report without this monitor's values:
    /// `writeReportSection` never runs for the event. The writer still opens the monitor's
    /// section, so the key is present and empty unless a stitch sweeps it, which is what the
    /// corpse monitor does for its snapshot-less captures.
    ///
    /// `configure` sets the raw per-event fields on the monitor context: mach codes, machine
    /// context, provided images, processName.
    ///
    /// `finalize` stitches the report and marks it finalized before `handle` returns; without
    /// it the same stitch runs when the report is next read. It applies only to reports the
    /// store minted an ID for, so an event whose `configure` gives its file a path of its own never
    /// finalizes, and neither does a locally fatal event, where the process is terminating.
    ///
    /// `offendingThread` is the thread of this process that faulted, or nil when none did,
    /// which is the case for an event about a healthy process. For an event that is fatal to
    /// this process, it decides whether the event is handled as a crash of a report handler
    /// already running, so never pass such an event a thread it only observes (one being
    /// sampled or watched): if that thread is writing a report of its own, the event is
    /// mistaken for that handler crashing. A non-fatal event's thread is not checked.
    public func handle(
        payload: Payload?,
        requirements: EventRequirements,
        offendingThread: thread_t? = nil,
        finalize: Bool = false,
        configure: (UnsafeMutablePointer<KSCrash_MonitorContext>) -> Void
    ) throws -> WrittenReport {
        guard let payload else {
            return try handle(
                boxedPayload: nil, requirements: requirements, offendingThread: offendingThread,
                finalize: finalize, configure: configure)
        }
        // Retained across the write, released after; the bridge unboxes it for
        // writeReportSection.
        let box = Unmanaged.passRetained(PayloadBox(payload)).toOpaque()
        defer { Unmanaged<PayloadBox>.fromOpaque(box).release() }
        return try handle(
            boxedPayload: box, requirements: requirements, offendingThread: offendingThread,
            finalize: finalize, configure: configure)
    }

    private func handle(
        boxedPayload: UnsafeMutableRawPointer?,
        requirements: EventRequirements,
        offendingThread: thread_t?,
        finalize: Bool,
        configure: (UnsafeMutablePointer<KSCrash_MonitorContext>) -> Void
    ) throws -> WrittenReport {
        if requirements.shouldRecordAllThreads != 0 && !kscexc_isRemoteSubject(requirements) {
            throw EventError.suspendsThisProcess
        }
        guard let callbacks = bridge.callbacks else { throw EventError.notRegistered }
        guard let context = callbacks.notify(offendingThread ?? thread_t(MACH_PORT_NULL), requirements) else {
            throw EventError.refused
        }
        // Both bail-out contexts are shared slots with the same contract: do nothing, touch
        // nothing, get out. They are told apart because a caller reacts differently, one
        // being routine and the other not.
        if context.pointee.requirements.refusedReportInFlight != 0 {
            throw EventError.yielded
        }
        if context.pointee.requirements.shouldExitImmediately != 0 {
            throw EventError.refused
        }
        kscm_fillMonitorContext(context, bridge.monitorIdC)
        configure(context)
        // Assigned explicitly (nil included) so no stale pointer survives from a previous
        // event in this slot, and after `configure` so a monitor setting `callbackContext`
        // itself (what the hand-rolled monitors did) cannot leave something here that the
        // write side would read back as a PayloadBox.
        context.pointee.callbackContext = boxedPayload

        var result = KSCrash_ReportResult()
        callbacks.handleWithResult(context, &result, finalize)
        let path = withUnsafePointer(to: &result.path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(PATH_MAX)) { String(cString: $0) }
        }
        let reportId = withUnsafePointer(to: &result.reportId) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(KSID_SIZE)) { String(cString: $0) }
        }
        if let id = Report.ID(reportId) {
            return WrittenReport(id: id, url: path.isEmpty ? nil : URL(fileURLWithPath: path))
        }
        if !path.isEmpty {
            // A write to the event's own file: the pipeline reports the path but the store
            // mints no ID.
            return WrittenReport(id: nil, url: URL(fileURLWithPath: path))
        }
        // Neither an ID nor a path: the pipeline accepted the event but wrote nothing (vetoed
        // by a callback, or the report file could not be created).
        throw EventError.notWritten
    }

    /// This monitor's per-report sidecar path for `reportID`, or nil when sidecars are not
    /// configured.
    public func reportSidecarURL(reportID: Report.ID) -> URL? {
        guard let provider = bridge.callbacks?.getReportSidecarPath else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(KSCRS_MAX_PATH_LENGTH))
        guard provider(bridge.monitorIdC, reportID.description, &buffer, buffer.count) else { return nil }
        return URL(fileURLWithPath: String(nulTerminated: buffer))
    }

    /// This monitor's named per-report sidecar path (`Sidecars/<id>/<name>.<extension>`),
    /// or nil when sidecars are not configured.
    public func reportSidecarURL(name: String, extension ext: String) -> URL? {
        guard let provider = bridge.callbacks?.getReportSidecarFilePath else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(KSCRS_MAX_PATH_LENGTH))
        guard provider(bridge.monitorIdC, name, ext, &buffer, buffer.count) else { return nil }
        return URL(fileURLWithPath: String(nulTerminated: buffer))
    }

    /// This monitor's run-scoped sidecar path, or nil when sidecars are not configured.
    public func runSidecarURL() -> URL? {
        guard let provider = bridge.callbacks?.getRunSidecarPath else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(KSCRS_MAX_PATH_LENGTH))
        guard provider(bridge.monitorIdC, &buffer, buffer.count) else { return nil }
        return URL(fileURLWithPath: String(nulTerminated: buffer))
    }
}

extension MonitorHost where Payload == Void {
    /// The payload-less variant for monitors with no per-event payload; their
    /// `writeReportSection(payload:)` still runs for the event. The parameters mean what they
    /// mean on ``handle(payload:requirements:offendingThread:finalize:configure:)``.
    public func handle(
        requirements: EventRequirements,
        offendingThread: thread_t? = nil,
        finalize: Bool = false,
        configure: (UnsafeMutablePointer<KSCrash_MonitorContext>) -> Void
    ) throws -> WrittenReport {
        try handle(
            payload: nil, requirements: requirements, offendingThread: offendingThread,
            finalize: finalize, configure: configure)
    }
}

/// Carries a monitor's per-event payload through `KSCrash_MonitorContext.callbackContext`
/// from `MonitorHost.handle(payload:)` to the bridge's writeInReportSection trampoline.
final class PayloadBox {
    let value: Any
    init(_ value: Any) { self.value = value }
}

extension EventRequirements {
    /// A fatal event about a subject other than this process (a corpse): all of the subject's
    /// threads are recorded, and no process-local effect fires.
    public static let fatalRemoteSubject = EventRequirements(
        shouldRecordAllThreads: 1,
        shouldWriteReport: 1,
        isFatal: 1,
        isCleanExit: 0,
        asyncSafety: 0,
        asyncSafetyBecauseThreadsSuspended: 0,
        crashedDuringExceptionHandling: 0,
        shouldExitImmediately: 0,
        isRemoteSubject: 1,
        yieldsToReportInFlight: 0,
        refusedReportInFlight: 0
    )

    /// A non-fatal report about this process that the app asked for; the app keeps running.
    ///
    /// Written whether or not another report is in flight, and never delayed by one.
    public static let nonFatal = EventRequirements(
        shouldRecordAllThreads: 0,
        shouldWriteReport: 1,
        isFatal: 0,
        isCleanExit: 0,
        asyncSafety: 0,
        asyncSafetyBecauseThreadsSuspended: 0,
        crashedDuringExceptionHandling: 0,
        shouldExitImmediately: 0,
        isRemoteSubject: 0,
        yieldsToReportInFlight: 0,
        refusedReportInFlight: 0
    )

    /// A non-fatal report that may be dropped rather than written alongside one already
    /// being written.
    ///
    /// Use it where losing the event costs nothing. `handle` throws
    /// ``MonitorHost/EventError/yielded`` when it is dropped.
    public static let opportunistic = EventRequirements(
        shouldRecordAllThreads: 0,
        shouldWriteReport: 1,
        isFatal: 0,
        isCleanExit: 0,
        asyncSafety: 0,
        asyncSafetyBecauseThreadsSuspended: 0,
        crashedDuringExceptionHandling: 0,
        shouldExitImmediately: 0,
        isRemoteSubject: 0,
        yieldsToReportInFlight: 1,
        refusedReportInFlight: 0
    )
}
