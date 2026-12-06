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

/// A plugin monitor written in Swift. Conform, then register `MyMonitor.plugin(configuration)`
/// (or `MyMonitor.plugin()` when `Configuration == Void`) in `config.plugins`; the system
/// instantiates the monitor immediately, handing it its `MonitorHost` and its configuration.
/// The notifications below `init(host:configuration:)` are optional and default to a no-op.
/// Writing report data is not: conform to `ReportSectionWriting` or `ReportStitching` to take
/// part in it.
///
/// A monitor's Swift code never runs inside a crash handler; it takes part in a crash only through
/// `unsafeCallbacks`.
public protocol CrashMonitor: AnyObject {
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

    /// Sidecar stitch ordering; higher wins on overlapping keys. Defaults to 0. Values outside
    /// the `Int32` range are clamped.
    static var stitchPriority: Int { get }

    /// Called when the bridge is created, before installation. An event raised from inside
    /// `init` is written without this monitor's report section.
    init(host: MonitorHost<EventPayload>, configuration: Configuration)

    /// Starts the monitor's work. The system calls it once, when it installs its monitors.
    ///
    /// Return true when the monitor is running, and false when it could not start. A monitor
    /// that returns false must have left itself stopped, and `uninstall()` is not called for
    /// it. A monitor never needs to ask whether it is running: it is, from a true return here
    /// until `uninstall()`. Defaults to doing nothing and returning true.
    func install() -> Bool

    /// Stops the monitor's work. Defaults to doing nothing.
    func uninstall()

    /// Every monitor has been installed, and the run context is not set up yet: the moment to
    /// record current-run data it needs. Only called while this monitor is running.
    func allMonitorsDidInstall()

    /// The run context is ready, so the previous run's data can be read. Only called while
    /// this monitor is running, and never in an extension-reporting install, which has no run
    /// context.
    func runContextDidBecomeReady()

    /// What this monitor does inside a crash handler while it is running. Fixed for the
    /// monitor's lifetime: read once, when it is created. Defaults to nothing.
    var unsafeCallbacks: UnsafeMonitorCallbacks { get }
}

extension CrashMonitor {
    public static var flags: MonitorFlags { .plugin }
    public static var stitchPriority: Int { 0 }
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
    /// Called for each event while the monitor is running, before the event is handled: the moment
    /// to bring the monitor's own data up to date, or to fill in the event's context. The second
    /// argument carries nothing for the callback.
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
    /// Runs during the report write, inside the error section's object for this monitor's id,
    /// with the payload that was passed to `host.handle(payload:)` for this event.
    func writeReportSection(payload: EventPayload, writer: ReportSectionWriter)
}

/// A monitor that modifies a report at delivery time.
///
/// Conforming is the declaration that this monitor stitches. A monitor that does not conform
/// takes no part in stitching, including the final pass. See `ReportSectionWriting` for why
/// this is a conformance and not a defaulted method.
public protocol ReportStitching: CrashMonitor {
    /// Stitches this monitor's sidecar data into a report at delivery time. Runs at normal app
    /// startup, not during crash handling. Return the (possibly modified) report; throw to
    /// signal a stitch error (finalization aborts the write-back so the report is retried on
    /// the next read; normal reads keep the original silently).
    ///
    /// For `.final` there is no sidecar (`sidecarURL` is nil): after all sidecar stitching,
    /// every stitching monitor gets one last chance to modify the report, drawing on the
    /// report itself. Throwing there is the same as returning `report` unchanged: with no
    /// sidecar to reread, a retry could not go differently.
    func stitchedReport(_ report: [String: Any], sidecarURL: URL?, scope: SidecarScope) throws -> [String: Any]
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
