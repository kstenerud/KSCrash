//
//  CrashReportExtensionMonitor+Stitch.swift
//
//  Created by Alexander Cohen on 2026-07-18.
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
import KSCrashMonitorPlugins
import KSCrashReportModel

extension CrashReportExtensionMonitor {

    /// In the final pass, completes a corpse report from the snapshot it carries: the values the
    /// corpse knew at death replace the ones stitched from its run, and a corpse that died of an
    /// uncaught Objective-C or C++ exception is typed the way an in-process report of the same
    /// crash is.
    public func editReport(_ report: inout ReportPatch, _ context: StitchContext) throws {
        // Key by key, never wholesale: keys the corpse has no equivalent for (memory_pressure,
        // memory_level) stay as stitched.
        guard context.scope == .final, case .object(let scratch)? = try? report.value(Self.scratchSection) else {
            return
        }
        if let snapshot = scratch["snapshot"], case .object = snapshot {
            // The snapshot describes the crashed process, not the error: the edits below read it
            // to fill in system, process and termination facts, so it belongs at the report's
            // root rather than nested in the error the way a monitor's own section is written.
            // It moves first and whatever follows, so a snapshot no edit can read is still kept.
            try report.set(snapshot, at: Self.rootSection)
            report.remove(Self.scratchSection)
            if let corpse = try? report.value(ReportPatch.Section<CorpseSnapshot>(Self.rootKey)) {
                Self.overlay(corpse, on: &report)
            }
        } else {
            // A snapshot-less capture: the writer still emitted the (empty) scratch section.
            // Cleanup belongs at read time, so sweep it here rather than special-case the
            // crash-time writer.
            guard scratch.isEmpty else { return }
            report.remove(Self.scratchSection)
        }
        Self.classifyLanguageException(in: &report)
    }

    /// The monitor's private scratch section, where the crash-time writer puts the snapshot.
    private static var scratchSection: ReportPatch.Section<MetadataValue> { .init("crash", "error", id) }

    private static var rootSection: ReportPatch.Section<MetadataValue> { .init(rootKey) }

    /// Each edit stands on its own: a section that does not decode is left as it was stitched,
    /// and the others still go in.
    private static func overlay(_ snapshot: CorpseSnapshot, on report: inout ReportPatch) {
        try? report.update(.appMemory) { memory in
            // The Resource sidecar's footprint is its last periodic sample; kcdata's rusage
            // carries the value at death.
            if let footprint = snapshot.rusage?.physFootprint {
                memory.memoryFootprint = footprint
            }
            // -1 means the kernel did not report a limit.
            if let remaining = snapshot.vmInfo?.limitBytesRemaining, remaining >= 0 {
                memory.memoryRemaining = UInt64(remaining)
            }
        }
        if let taskRole = snapshot.taskRole {
            try? report.update(.applicationStats) { $0.taskRole = taskRole }
        }
        // kcdata's exit reason knows the namespace and flags; the writer's version carries only
        // a code.
        if let exitReason = snapshot.crashInfo?.exitReason {
            try? report.update(.crashError) { error in
                error.exitReason = ExitReasonInfo(
                    code: exitReason.code.rawValue, namespace: exitReason.namespace, flags: exitReason.flags)
                // The same wire values the synthetic reports carry (Termination's strings,
                // MetricKit's enums), so one death reads the same across every narrative.
                // Only namespaces with a certain mapping; anything else stays untagged.
                switch exitReason.namespace {
                case .OS_REASON_JETSAM:
                    error.terminationReason = .memoryLimit
                    error.subtype = .memoryException
                case .OS_REASON_WATCHDOG:
                    error.terminationReason = .hang
                default:
                    break
                }
            }
        }
    }

    /// The signal number, all the classification needs of the signal section.
    private struct SignalNumber: Decodable {
        var signal: Int?
    }

    /// Gives a corpse that died of an uncaught language exception the type an in-process report of
    /// the same crash carries, with the fields the runtime's messages carry for it, so one crash
    /// reads the same whichever path captured it. The Mach and signal sections stay: in-process
    /// writes them for every type. Frames carry only their address, like the corpse's own thread
    /// frames, since nothing here can symbolicate another process's addresses.
    ///
    /// Only a corpse that died of SIGABRT is read. An uncaught exception ends the process through
    /// abort(), but CoreFoundation writes its message before calling the app's own handler, so a
    /// handler that keeps the process alive leaves the message behind for whatever kills it later.
    static func classifyLanguageException(in report: inout ReportPatch) {
        let signal = ReportPatch.Section<SignalNumber>("crash", "error", "signal")
        let images = ReportPatch.Section<[CorpseLanguageException.ImageMessage]>("binary_images")
        guard (try? report.value(signal))?.signal == Int(SIGABRT),
            let images = try? report.value(images),
            let exception = CorpseLanguageException.read(fromImages: images)
        else { return }
        switch exception {
        case .objC(let name, let reason, let throwAddresses):
            try? report.update(.crashError) { error in
                error.type = .nsexception
                error.nsexception = ExceptionInfo(name: name)
                error.reason = reason
            }
            if !throwAddresses.isEmpty {
                let backtrace = Backtrace(contents: throwAddresses.map { StackFrame(instructionAddr: $0) }, skipped: 0)
                try? report.set(backtrace, at: .init("crash", "last_exception_backtrace"))
            }
        case .cpp(let name, let reason):
            try? report.update(.crashError) { error in
                error.type = .cppException
                // An empty object for a bare std::terminate(), as in-process writes it.
                error.cppException = CppExceptionInfo(name: name)
                error.reason = reason
            }
        }
    }
}
