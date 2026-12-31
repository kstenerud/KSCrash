//
//  KSCrash+Report.swift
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
import os

extension KSCrash {
    /// Report something: KSCrash builds the report, `complete` fills in what is the writer's
    /// own, and KSCrash stores it to be sent like any other report.
    ///
    /// Any code may call this at any time after install, on any thread. It never ends the
    /// process. What the report describes is separate from that: it may describe a fatal event,
    /// and the writer says so in the report.
    ///
    /// The report counts toward the store's report cap. A send skips reports of the current
    /// run; to send this one in the run that wrote it, name the returned id in
    /// `sendReports(with:only:)`.
    ///
    /// - Parameters:
    ///   - type: The report's error type.
    ///   - id: The code writing the report.
    ///   - capture: What KSCrash captures to build the report `complete` receives.
    ///   - complete: Receives the report to change in place. The report keeps the id and the
    ///     writer's id it arrives with. Nothing is stored when it throws. It runs while the report is being written,
    ///     so a report it asks for is refused (``ReportError/refused``).
    /// - Returns: The stored report's id.
    /// - Throws: ``ReportError``, or whatever `complete` throws.
    @discardableResult
    public func report(
        _ type: CrashErrorType,
        id: ReportWriterID,
        capturing capture: ReportCapture = .snapshot(),
        complete: (inout Report) throws -> Void
    ) throws -> Report.ID {
        try withoutActuallyEscaping(complete) { complete in
            let completion = ReportCompletion(writer: id, complete: complete)
            let context = Unmanaged.passUnretained(completion).toOpaque()
            let outcome = withExtendedLifetime(completion) {
                switch capture {
                case .snapshot(let omitting):
                    kscrash_reportSnapshot(id.rawValue, type.rawValue, omitting, completeReport, context)
                case .identity:
                    kscrash_reportIdentity(id.rawValue, type.rawValue, completeReport, context)
                }
            }
            // What the completion threw says more than the outcome it led to.
            if let error = completion.error { throw error }
            switch outcome {
            case KSCrashReportOutcomeStored:
                guard let reportID = completion.reportID else { throw ReportError.notStored }
                return reportID
            case KSCrashReportOutcomeNotInstalled: throw ReportError.notInstalled
            case KSCrashReportOutcomeInvalidArgument: throw ReportError.invalidArgument
            case KSCrashReportOutcomeRefused: throw ReportError.refused
            // A completion that never ran had no report to complete.
            default: throw completion.reportID == nil ? ReportError.notCaptured : ReportError.notStored
            }
        }
    }
}

/// One `report` call's side of the completion callout: the writer's closure going in, and
/// what came of running it coming out.
private final class ReportCompletion {
    let writer: ReportWriterID
    let complete: (inout Report) throws -> Void
    /// The report's id, once the report KSCrash built has been decoded.
    var reportID: Report.ID?
    var error: (any Error)?

    init(writer: ReportWriterID, complete: @escaping (inout Report) throws -> Void) {
        self.writer = writer
        self.complete = complete
    }

    /// The report to store, from the report KSCrash built.
    func completed(_ built: Data) throws -> Data {
        var report: Report
        do {
            report = try JSONDecoder.forReports().decode(Report.self, from: built)
        } catch {
            os_log(.error, "The report built for %{public}@ does not decode: %{public}@", writer.rawValue, "\(error)")
            throw ReportError.notCaptured
        }
        // The id is KSCrash's to give: the store files the report under the id it carries, and
        // a report stored under an id already in use would replace that report. The writer's id
        // was checked on the way in (no built-in monitor's), so the report keeps that one too.
        let id = report.report.id
        reportID = id
        try complete(&report)
        guard report.report.id == id, report.report.monitorId == writer.rawValue else {
            throw ReportError.identityChanged
        }
        do {
            // The library's report encoder, so a Date a type leaves to its coder is written as
            // every other reader of a report reads it. Sorted keys make the same report the same
            // bytes.
            let encoder = JSONEncoder.forReports()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(report)
        } catch {
            os_log(.error, "Could not encode the report from %{public}@: %{public}@", writer.rawValue, "\(error)")
            throw ReportError.notStored
        }
    }
}

/// The completion KSCrash calls with the report it built. For a snapshot this runs inside the
/// report pipeline's handler pass.
private func completeReport(
    _ report: UnsafePointer<CChar>?, _ length: Int,
    _ completed: UnsafePointer<KSCrashReportDestination>?, _ context: UnsafeMutableRawPointer?
) -> Bool {
    guard let report, let completed, let context else { return false }
    let completion = Unmanaged<ReportCompletion>.fromOpaque(context).takeUnretainedValue()
    do {
        let built = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: report), count: length, deallocator: .none)
        let encoded = try completion.completed(built)
        let written = encoded.withUnsafeBytes { buffer -> Bool in
            guard let bytes = buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                let count = Int32(exactly: buffer.count),
                let open = completed.pointee.open, let write = completed.pointee.write
            else { return false }
            // Opened only now, with the report in hand: a writer that threw left nothing behind.
            return open(completed.pointee.context) && write(bytes, count, completed.pointee.context)
        }
        guard written else { throw ReportError.notStored }
        return true
    } catch {
        completion.error = error
        return false
    }
}
