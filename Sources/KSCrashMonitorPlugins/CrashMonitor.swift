//
//  CrashMonitor.swift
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

import Foundation
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel

/// A plugin monitor written in Swift. Conform, then register `MyMonitor.plugin(configuration)`
/// (or `MyMonitor.plugin()` when `Configuration == Void`) in `config.plugins`; the system
/// instantiates the monitor immediately, handing it its `MonitorHost` and its configuration.
/// The notifications below `init(host:configuration:)` are optional and default to a no-op.
/// Writing report data is not: conform to `ReportSectionWriting`, `ReportStitching` or
/// `ReportEditing` to take part in it.
///
/// A monitor's Swift code never runs inside a crash handler; it takes part in a crash only through
/// `unsafeCallbacks`. Its callbacks arrive on whatever thread the system is working on, so a
/// monitor is used from more than one thread.
public protocol CrashMonitor: AnyObject, Sendable {
    /// Typed per-event payload, carried from `host.handle(payload:)` to
    /// `ReportSectionWriting.writeReportSection(payload:)`. `Void` for monitors that don't
    /// write report sections.
    associatedtype EventPayload = Void

    /// Whatever configuration this monitor needs, passed through `MyMonitor.plugin(config)`
    /// and delivered at instantiation. `Void` for monitors that need none.
    associatedtype Configuration = Void

    /// The monitor id, e.g. "Corpse". Also names the report's monitor section.
    static var id: String { get }

    /// Defaults to `.plugin`.
    static var flags: MonitorFlags { get }

    /// Called when the monitor is created by `.plugin(...)`, before the install. Keep the host
    /// and the configuration, and start nothing: starting is `install()`. The host cannot
    /// report events yet, and `host.handle` throws until the install has added the monitor.
    init(host: MonitorHost<EventPayload>, configuration: Configuration)

    /// Called once, during install, to tell the monitor to start. From here on the system
    /// wants it detecting.
    ///
    /// Do what the monitor needs to detect, and return whether it started. Return false when
    /// it could not start, having undone anything it began: the monitor is then not running,
    /// and neither its notifications nor `uninstall()` are called. A monitor never needs to
    /// ask whether it is running: it is, from a true return here until `uninstall()`.
    ///
    /// It runs on the app's launch path and never inside a crash handler. Do only what must
    /// happen before the monitor can detect. Defaults to doing nothing and returning true.
    func install() -> Bool

    /// Called when the system wants the monitor to stop reporting.
    ///
    /// Once it returns, the monitor raises no new events. An event it already started may
    /// finish. Give back what `install()` set up.
    ///
    /// It is called only after `install()` returned true, and never inside a crash handler.
    /// Defaults to doing nothing.
    func uninstall()

    /// Called once, during install, after every monitor has been started and before the
    /// system reads what the previous run left behind. What it works out next compares this
    /// run with the last one, so record this run's side here.
    ///
    /// It runs on the app's launch path, and only while this monitor is running.
    func allMonitorsDidInstall()

    /// Called once, during install, when the system knows how the previous run ended. A
    /// monitor that reports something about the previous run does it here.
    ///
    /// It runs on the app's launch path, and only while this monitor is running. It is not
    /// called in an install that reads no previous run.
    func runContextDidBecomeReady()

    /// What this monitor does inside a crash handler while it is running. Fixed for the
    /// monitor's lifetime: read once, when it is created. Defaults to nothing.
    var unsafeCallbacks: UnsafeMonitorCallbacks { get }
}

extension CrashMonitor {
    public static var flags: MonitorFlags { .plugin }
    public func install() -> Bool { true }
    public func uninstall() {}
    public func allMonitorsDidInstall() {}
    public func runContextDidBecomeReady() {}
    public var unsafeCallbacks: UnsafeMonitorCallbacks { UnsafeMonitorCallbacks() }
}

/// Runs inside the crash handler: other threads may be suspended and the process may be about to
/// die. Each callback must be a C function. Nothing here may allocate, lock, or touch the Swift or
/// Objective-C runtimes, and a Swift closure passed as `@convention(c)` is still Swift.
public struct UnsafeMonitorCallbacks: Sendable {
    /// Called when an event is about to be handled, to give the monitor a last moment to bring
    /// its recorded data up to date as of the event, or to add to the event's context. The event
    /// can be any monitor's, and it can still be dropped afterwards. Only called while the monitor
    /// is running. Keep it short: everything it does delays the report. The second argument
    /// carries nothing for the callback.
    ///
    /// Prefer a sidecar: record data as the app runs (`host.runSidecarURL()`) and add it to the
    /// report at delivery (`ReportStitching`). Use this only for a value that has to be read at
    /// the moment of the event.
    public typealias WillHandleEvent =
        @convention(c) (UnsafeMutablePointer<KSCrash_MonitorContext>?, UnsafeMutableRawPointer?) -> Void

    public var willHandleEvent: WillHandleEvent?

    public init(willHandleEvent: WillHandleEvent? = nil) {
        self.willHandleEvent = willHandleEvent
    }
}

/// A monitor that writes a section into the crash report as the report is written.
///
/// Conforming is the declaration that this monitor produces report data. A monitor that does
/// not conform is never called and contributes no section. That is also why this is a
/// conformance rather than another defaulted method: a default cannot tell a monitor that
/// meant to write a section and got the signature wrong from one that had nothing to say, and
/// the first of those writes nothing for the life of the monitor without a diagnostic.
public protocol ReportSectionWriting: CrashMonitor {
    /// Called while the system writes the report of an event this monitor raised through
    /// `host.handle`, to let the monitor add its own data to that report. `payload` is what was
    /// passed to `host.handle(payload:)`.
    ///
    /// Write only what describes this event. It lands in this monitor's section of the report.
    /// Use the writer only until this returns. It runs before `host.handle` returns.
    func writeReportSection(payload: EventPayload, writer: ReportSectionWriter)
}

/// A monitor that adds its own data to a report at delivery time.
///
/// Conforming is the declaration that this monitor stitches. A monitor that does not conform
/// takes no part in stitching, including the final pass. See `ReportSectionWriting` for why
/// this is a conformance and not a defaulted method.
public protocol ReportStitching: CrashMonitor {
    /// Called when a report is being completed for delivery, to let the monitor add data it
    /// recorded outside the report, as its own section of the report.
    ///
    /// It is called once for each sidecar this monitor has for the report, and once more with
    /// `context.scope` `.final` and no sidecar, for a monitor that completes a report from the
    /// report itself.
    ///
    /// Return the data, or nil for nothing to add. Its keys are set over the report's
    /// `monitor_data` section for this monitor's id, each call over the one before; keys it
    /// leaves out stay as they were. Data the report cannot carry adds nothing.
    ///
    /// In each pass it runs after KSCrash's own stitchers and before any other monitor's edit, in
    /// monitor id order. The data lands only under this monitor's id, so the order cannot change
    /// it.
    ///
    /// Take data only from the report and the sidecar: the report can be from an earlier run,
    /// so nothing in this process's memory describes it. A throw is nothing to add, except
    /// `StitchError.tryAgain`, which asks for another try.
    ///
    /// It is never called from inside a crash handler, and it must not call into the report
    /// store.
    func stitchData(_ context: StitchContext) throws -> Metadata?
}

/// A monitor that edits the whole report at delivery time. A monitor with only its own data to
/// add conforms to `ReportStitching` instead.
///
/// Conforming is the declaration that this monitor edits reports. See `ReportSectionWriting` for
/// why this is a conformance and not a defaulted method.
public protocol ReportEditing: CrashMonitor {
    /// Called when a report is being completed for delivery, to let the monitor edit it.
    ///
    /// It is called once for each sidecar this monitor has for the report, and once more with
    /// `context.scope` `.final` and no sidecar, for a monitor that completes a report from the
    /// report itself.
    ///
    /// Take data only from the report and the sidecar: the report can be from an earlier run,
    /// so nothing in this process's memory describes it. A throw discards the edit and is nothing
    /// to add, except `StitchError.tryAgain`, which asks for another try. An edit that changes
    /// the report's id, its run id or its monitor id is refused, and the report goes on as it
    /// came in.
    ///
    /// In each pass it runs after KSCrash's own stitchers and every monitor's data, with the other
    /// monitors' edits in monitor id order: of two edits to the same value, the later id's stands.
    /// A monitor that needs another monitor's data does that work in the final pass, when every
    /// sidecar's data is in the report.
    ///
    /// It is never called from inside a crash handler, and it must not call into the report
    /// store.
    func editReport(_ report: inout ReportPatch, _ context: StitchContext) throws
}

extension CrashMonitor {
    /// Registration shorthand: `config.plugins = [MyMonitor.plugin(configuration)]`.
    public static func plugin(_ configuration: Configuration) -> Monitor<Self> {
        Monitor(Self.self, configuration)
    }
}

/// The C types a conformer names, re-exported so it needs no `KSCrashRecordingCore` import.
public typealias MonitorFlags = KSCrashRecordingCore.MonitorFlags
public typealias SidecarScope = KSCrashRecordingCore.SidecarScope
public typealias EventRequirements = KSCrashRecordingCore.EventRequirements

extension CrashMonitor where Configuration == Void {
    /// Registration shorthand for configuration-less monitors.
    public static func plugin() -> Monitor<Self> {
        Monitor(Self.self, ())
    }
}
