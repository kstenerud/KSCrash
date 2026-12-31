//
//  Monitor.swift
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
import KSCrashSwiftCore
import os

/// The non-generic half of the bridge, owning everything C-facing (the api table, the id
/// string, the callbacks) plus type-erased hooks that `Monitor<M>` fills
/// with closures. The C trampolines recover this class from the api's opaque context pointer.
///
/// Consumers use `Monitor<M>`; `api` is this class's only public member.
///
/// `@unchecked Sendable`: the pointers are immutable for the bridge's lifetime, and the only
/// mutable state is the lock-guarded callbacks.
public class MonitorCore: NSObject, MonitorPlugin, @unchecked Sendable {

    /// The C monitor api, alive for the bridge's lifetime (bridges live in `config.plugins`
    /// or as statics, effectively forever).
    public let api: UnsafeMutablePointer<KSCrashMonitorAPI>

    let monitorIdC: UnsafeMutablePointer<CChar>

    struct BridgeState {
        var callbacks: KSCrash_ExceptionHandlerCallbacks? = nil
    }
    private let lock = UnfairLock(BridgeState())

    var callbacks: KSCrash_ExceptionHandlerCallbacks? {
        lock.withLock { $0.callbacks }
    }

    /// True once the bridge has been added to the pipeline; handle() refuses before then. It
    /// says nothing about whether the monitor is running.
    var isRegistered: Bool { lock.withLock { $0.callbacks != nil } }

    // Type-erased hooks, filled by Monitor<M> at init. All run on whatever thread the
    // pipeline calls the C table from.
    fileprivate var installHandler: () -> Bool = { true }
    fileprivate var uninstallHandler: () -> Void = {}
    fileprivate var allMonitorsDidInstallHandler: () -> Void = {}
    fileprivate var runContextDidBecomeReadyHandler: () -> Void = {}
    fileprivate var writeSectionHandler:
        (UnsafePointer<KSCrash_MonitorContext>?, UnsafePointer<ReportWriter>?) -> Void = {
            _, _ in
        }
    /// The stitchData slot: false asks for another try. The path is nil for the final pass,
    /// which has no sidecar file.
    fileprivate var stitchDataHandler:
        (CFDictionary, UnsafePointer<CChar>?, SidecarScope, UnsafeMutablePointer<KSCrashStitchPayload>) -> Bool = {
            _, _, _, _ in true
        }
    /// The createEditedReport slot, CF Create Rule: returns +1 (the no-op default retains and
    /// returns the input); nil asks for another try.
    fileprivate var editHandler: (CFDictionary, UnsafePointer<CChar>?, SidecarScope) -> Unmanaged<CFDictionary>? = {
        dict, _, _ in
        Unmanaged.passRetained(dict)
    }

    fileprivate init(id: String, flags: MonitorFlags) {
        self.monitorIdC = strdup(id)
        self.api = UnsafeMutablePointer<KSCrashMonitorAPI>.allocate(capacity: 1)
        super.init()

        // Trampolines must be literal non-capturing closures; each recovers the bridge from
        // the opaque context pointer. None of them runs inside a crash handler, which is why the
        // event hook is not one of them: it is the monitor's own C function, or NULL (see
        // Monitor<M>.init).
        self.api.initialize(
            to:
                KSCrashMonitorAPI(
                    monitorId: UnsafePointer(monitorIdC),
                    flags: flags,
                    context: nil,
                    init: { callbacks, context in
                        guard let bridge = MonitorCore.from(context) else { return }
                        bridge.lock.withLock { $0.callbacks = callbacks?.pointee }
                    },
                    onInstall: { context in
                        MonitorCore.from(context)?.installHandler() ?? false
                    },
                    onUninstall: { context in
                        MonitorCore.from(context)?.uninstallHandler()
                    },
                    willHandleEvent: nil,
                    notifyAllMonitorsInstalled: { context in
                        MonitorCore.from(context)?.allMonitorsDidInstallHandler()
                    },
                    notifyRunContextReady: { context in
                        MonitorCore.from(context)?.runContextDidBecomeReadyHandler()
                    },
                    writeInReportSection: { eventContext, writer, context in
                        MonitorCore.from(context)?.writeSectionHandler(eventContext, writer)
                    },
                    stitchData: { report, sidecarPath, scope, out, context in
                        // sidecarPath is NULL for the final pass; the report and out are required.
                        guard let bridge = MonitorCore.from(context), let report, let out else {
                            return false
                        }
                        return bridge.stitchDataHandler(report, sidecarPath, scope, out)
                    },
                    createEditedReport: { reportDict, sidecarPath, scope, context in
                        // sidecarPath is NULL for the final pass; only the report is required.
                        guard let bridge = MonitorCore.from(context), let reportDict else {
                            return nil
                        }
                        return bridge.editHandler(reportDict, sidecarPath, scope)
                    }
                )
        )
        self.api.pointee.context = Unmanaged.passUnretained(self).toOpaque()
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> MonitorCore? {
        context.map { Unmanaged<MonitorCore>.fromOpaque($0).takeUnretainedValue() }
    }

    deinit {
        // The registry's copy of the table carries this bridge as its context, so releasing the
        // bridge while still registered leaves the next event calling into freed memory,
        // possibly in a crash handler. Asking the registry is the real question; `isRegistered`
        // stays true after a correct removal, which only calls onUninstall on the way out.
        assert(
            kscm_getMonitor(monitorIdC)?.pointee.context != api.pointee.context,
            "a monitor bridge was released while still registered; bridges must outlive their registration")
        api.deinitialize(count: 1)
        api.deallocate()
        free(monitorIdC)
    }
}

/// Hosts a `CrashMonitor` on the C monitor pipeline. Register it with `MyMonitor.plugin(...)`,
/// or pass its `api` to an install function directly. The monitor is instantiated with the
/// bridge and reachable via `monitor` right away; `isRegistered` reports whether it has been
/// added to the pipeline yet.
public final class Monitor<M: CrashMonitor>: MonitorCore, @unchecked Sendable {

    /// Backing storage for `monitor`, set before `init` returns. Not a `let`, because building
    /// the monitor needs `self`, which is unavailable until `super.init()` has returned.
    private var _monitor: M!

    /// The hosted monitor.
    public var monitor: M { _monitor }

    /// True once the bridge has been added to the pipeline; `host.handle` refuses before then.
    /// It says nothing about whether the monitor is running.
    public override var isRegistered: Bool { super.isRegistered }

    /// Hosts `type`, instantiating it immediately with `configuration`.
    public init(_ type: M.Type, _ configuration: M.Configuration) {
        super.init(id: M.id, flags: M.flags)

        // `super.init` escapes self through api.context; the C side only calls back after
        // registration, which cannot happen before this initializer returns.
        self._monitor = M(host: MonitorHost(bridge: self), configuration: configuration)

        // Read once: what a monitor does inside a crash handler is fixed when it is created.
        if let willHandleEvent = monitor.unsafeCallbacks.willHandleEvent {
            api.pointee.willHandleEvent = willHandleEvent
        }

        // The bridge outlives the hooks' every invocation; unowned avoids the cycle
        // bridge → hook → bridge.
        installHandler = { [unowned self] in
            self.monitor.install()
        }
        uninstallHandler = { [unowned self] in
            self.monitor.uninstall()
        }
        allMonitorsDidInstallHandler = { [unowned self] in
            self.monitor.allMonitorsDidInstall()
        }
        runContextDidBecomeReadyHandler = { [unowned self] in
            self.monitor.runContextDidBecomeReady()
        }

        // A monitor declares report work by conformance, so the C hook it does not implement
        // stays NULL and its callers skip it outright: the report writer opens no section for
        // it, and the stitch passes leave it out. Each hook is guarded on NULL by the C
        // side, which is what makes a non-conforming monitor cost nothing rather than cost an
        // empty object and a dictionary round trip on every report.
        if let stitcher = monitor as? any ReportStitching {
            stitchDataHandler = { dict, path, scope, out in
                guard let report = dict as? [String: Any] else { return false }
                let context = StitchContext(report: report, scope: scope, sidecarURL: Self.sidecarURL(path))
                let data: Metadata?
                do {
                    data = try stitcher.stitchData(context)
                } catch {
                    return Self.isDone(after: error)
                }
                guard let data else { return true }
                guard let json = try? JSONEncoder.forReports().encode(data), let bytes = malloc(json.count) else {
                    os_log(.error, "The %{public}@ stitch's data cannot be written as JSON; adding nothing", M.id)
                    return true
                }
                json.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: json.count)
                out.pointee.json = bytes.assumingMemoryBound(to: CChar.self)
                out.pointee.length = json.count
                return true
            }
        } else {
            api.pointee.stitchData = nil
        }

        if let editor = monitor as? any ReportEditing {
            editHandler = { dict, path, scope in
                guard let report = dict as? [String: Any] else { return nil }
                let context = StitchContext(report: report, scope: scope, sidecarURL: Self.sidecarURL(path))
                var patch = ReportPatch(report)
                do {
                    try editor.editReport(&patch, context)
                } catch {
                    return Self.isDone(after: error) ? Unmanaged.passRetained(dict) : nil
                }
                return Unmanaged.passRetained(patch.dictionary as CFDictionary)
            }
        } else {
            api.pointee.createEditedReport = nil
        }

        if let sectionWriter = monitor as? any ReportSectionWriting {
            writeSectionHandler = { eventContext, writerPointer in
                // The crash-time writer opens this callback's enclosing section itself, so
                // values are written straight into it; opening another object here would
                // double-nest every section written through the layer.
                guard let writer = ReportSectionWriter(writerPointer) else { return }
                // callbackContext on this monitor's events belongs to MonitorHost.handle,
                // which only ever puts a PayloadBox there (nil for payload-less events).
                let payload = eventContext?.pointee.callbackContext.map {
                    Unmanaged<PayloadBox>.fromOpaque($0).takeUnretainedValue().value
                }
                writeSection(sectionWriter, payload: payload, writer: writer)
            }
        } else {
            api.pointee.writeInReportSection = nil
        }
    }
}

extension Monitor {
    fileprivate static func sidecarURL(_ path: UnsafePointer<CChar>?) -> URL? {
        path.map { URL(fileURLWithPath: String(cString: $0)) }
    }

    /// Whether a stitch that threw is done with the report: every throw is nothing to add except
    /// `StitchError.tryAgain`, which asks for another try.
    fileprivate static func isDone(after error: any Error) -> Bool {
        if case StitchError.tryAgain = error {
            return false
        }
        os_log(.error, "The %{public}@ stitch threw %{public}@; adding nothing", M.id, "\(error)")
        return true
    }
}

/// Calls `writeReportSection` with the payload typed as the monitor's own `EventPayload`.
///
/// A free generic function because the bridge holds the monitor as `any ReportSectionWriting`,
/// whose `EventPayload` cannot be named at that point; passing it here opens the existential
/// so the payload can be cast to the concrete type the monitor declared.
private func writeSection<M: ReportSectionWriting>(
    _ monitor: M, payload: Any?, writer: ReportSectionWriter
) {
    if let payload {
        guard let typed = payload as? M.EventPayload else { return }
        monitor.writeReportSection(payload: typed, writer: writer)
    } else if let unit = () as? M.EventPayload {
        // Payload-less event of a Void-payload monitor: the callback still fires.
        monitor.writeReportSection(payload: unit, writer: writer)
    }
}

extension Monitor where M.Configuration == Void {
    /// Hosts a monitor that needs no configuration.
    public convenience init(_ type: M.Type) {
        self.init(type, ())
    }
}
