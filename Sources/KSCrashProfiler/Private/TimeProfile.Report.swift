//
//  TimeProfile.Report.swift
//
//  Created by Alexander Cohen on 2025-12-17.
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
import KSCrash
import KSCrashRecordingCore
import KSCrashReportModel

extension ReportWriterID {
    /// The id the profiler's reports carry. Never rename it: readers find profile reports by it.
    static let profile: ReportWriterID = "profile"
}

// MARK: - Time Profile Report Writing

/// Writes a time-sampled profile as a report.
///
/// The profile is a report of its own, about this process: KSCrash captures the process and the
/// profile fills in the report's `profile` section. Frames are deduplicated to keep the report
/// small:
/// - Unique frames are collected and symbolicated once
/// - Each sample references frames by index rather than duplicating addresses
extension TimeProfile {

    /// Writes this profile as a report in the KSCrash store, synchronously.
    ///
    /// - Returns: The stored report's id.
    /// - Throws: ``ProfileReportError`` when no report was written.
    internal func _writeReport() throws -> Report.ID {
        do {
            // Profile frames already include their image's UUID, so the image list is redundant.
            return try KSCrash.shared.report(
                .profile, id: .profile, capturing: .snapshot(omitting: .binaryImages)
            ) { report in
                report.crash.error.profile = profileInfo()
            }
        } catch ReportError.notInstalled {
            throw ProfileReportError.notInstalled
        } catch ReportError.refused {
            throw ProfileReportError.refused
        } catch {
            throw ProfileReportError.notWritten
        }
    }

    /// This profile as the report model's profile section.
    ///
    /// Single-pass frame deduplication: samples are walked once, each new address gets an
    /// index in the frame table, and each sample keeps its sequence of indexes. Frames stay in
    /// insertion order rather than sorted, since no reader depends on the order and skipping
    /// the sort avoids an extra pass.
    func profileInfo() -> ProfileInfo {
        // A stopped PC can equal LR even within a single sample.
        struct Address: Hashable {
            let value: UInt
            let exact: Bool
        }
        var addrToIdx: [Address: Int] = [:]
        // One unique address per sample is a reasonable starting estimate;
        // the dictionary will grow on its own if the profile has more variety.
        addrToIdx.reserveCapacity(samples.count)
        var uniqueAddrs: [Address] = []
        uniqueAddrs.reserveCapacity(samples.count)
        var profileSamples: [ProfileSample] = []
        profileSamples.reserveCapacity(samples.count)

        // count is always 1: each captured backtrace is its own sample.
        for sample in samples {
            var idxs: [Int] = []
            idxs.reserveCapacity(sample.addresses.count)
            for (index, value) in sample.addresses.enumerated() {
                let addr = Address(value: value, exact: index == 0 && sample.startsWithInstructionPointer)
                if let i = addrToIdx[addr] {
                    idxs.append(i)
                } else {
                    let i = uniqueAddrs.count
                    addrToIdx[addr] = i
                    uniqueAddrs.append(addr)
                    idxs.append(i)
                }
            }
            profileSamples.append(
                ProfileSample(
                    count: 1,
                    timeStartUptime: sample.metadata.timestampBeginNs,
                    timeEndUptime: sample.metadata.timestampEndNs,
                    duration: sample.metadata.durationNs,
                    frames: idxs))
        }

        let frames = uniqueAddrs.map { addr -> StackFrame in
            // A fresh struct per address: ksbt_symbolicateAddress only writes the fields it can
            // resolve, so reusing one would leak a previous frame's symbol and image into a
            // frame whose address fails to resolve.
            var info = KSCrashRecordingCore.SymbolInformation()
            _ = symbolicate(address: addr.value, exact: addr.exact, result: &info)
            return StackFrame(
                instructionAddr: UInt64(info.callInstruction),
                instructionAddrKind: addr.exact ? "exact" : "normalized",
                objectAddr: UInt64(info.imageAddress),
                objectName: info.imageName.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent },
                objectUUID: info.imageUUID.map {
                    UUID(uuid: UnsafeRawPointer($0).loadUnaligned(as: uuid_t.self)).uuidString
                },
                symbolAddr: UInt64(info.symbolAddress),
                symbolName: info.symbolName.map { String(cString: $0) })
        }

        // A time profile observes a single thread, as a one-element `threads` array so the
        // report shape matches multi-thread profiles (e.g. hangs).
        return ProfileInfo(
            name: name,
            id: id.uuidString,
            timeStartEpoch: UInt64(startTime.timeIntervalSince1970 * 1_000_000_000.0),
            timeStartUptime: startTimestampNs,
            timeEndUptime: endTimestampNs,
            expectedSampleInterval: expectedSampleIntervalNs,
            duration: durationNs,
            truncatedCount: truncatedSampleCount,
            frames: frames,
            threads: [ProfileThread(index: 0, primary: true, samples: profileSamples)])
    }
}
