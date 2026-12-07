//
//  MetricKitMonitor+Subscriber.swift
//
//  Created by Alexander Cohen on 2026-02-05.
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
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import os.log

#if KSCRASH_HAS_METRICKIT_LEGACY
    import MetricKit
#endif

// MARK: - Subscription
//
// The legacy `MXMetricManagerSubscriber`, used before 27 and in builds without the 27 SDKs (the
// 27 streams live in MetricKitMonitor+DiagnosticStream). Each kind's handling lives in its own
// MetricKitMonitor+<Kind>Diagnostic.swift; this file only delivers payloads and dispatches into
// those handlers, plus the report machinery shared across kinds.

#if KSCRASH_HAS_METRICKIT_LEGACY

    @available(tvOS, unavailable)
    @available(watchOS, unavailable)
    extension MetricKitMonitor: MXMetricManagerSubscriber {

        public func didReceive(_ payloads: [MXDiagnosticPayload]) {
            os_log(.default, log: metricKitLog, "[MONITORS] Received %d diagnostic payload(s)", payloads.count)

            for payload in payloads {
                let timestamp = payload.timeStampEnd
                let timeRange = MetricKitTimeRange(begin: payload.timeStampBegin, end: payload.timeStampEnd)
                if let diagnostics = payload.crashDiagnostics {
                    for diagnostic in diagnostics {
                        if let reportID = processCrashDiagnostic(diagnostic, timestamp: timestamp) {
                            recordDiagnosticReport(reportID)
                        }
                    }
                }
                if let diagnostics = payload.hangDiagnostics {
                    for diagnostic in diagnostics {
                        if let reportID = processHangDiagnostic(diagnostic, timestamp: timestamp) {
                            recordDiagnosticReport(reportID)
                        }
                    }
                }
                if let diagnostics = payload.cpuExceptionDiagnostics {
                    for diagnostic in diagnostics {
                        if let reportID = processCPUExceptionDiagnostic(diagnostic, timeRange: timeRange) {
                            recordDiagnosticReport(reportID)
                        }
                    }
                }
                if let diagnostics = payload.diskWriteExceptionDiagnostics {
                    for diagnostic in diagnostics {
                        if let reportID = processDiskWriteDiagnostic(diagnostic, timeRange: timeRange) {
                            recordDiagnosticReport(reportID)
                        }
                    }
                }
                if configuration.dumpsPayloadsToDocuments {
                    payload.dump()
                }
            }
        }

        public func didReceive(_ payloads: [MXMetricPayload]) {
            os_log(.default, log: metricKitLog, "[MONITORS] Received %d metric payload(s)", payloads.count)

            for payload in payloads {
                if configuration.dumpsPayloadsToDocuments {
                    payload.dump()
                }
            }
        }

        // MARK: - Shared Report Machinery

        /// Stores a profile report about a diagnostic that carries no run ID (disk writes, CPU).
        ///
        /// The report is non-fatal and describes a stretch of a run that kept going, so it is
        /// stored finalized and touches no current-run state.
        ///
        /// - Parameters:
        ///   - error: The report's error.
        ///   - kind: The diagnostic kind, for logging.
        ///   - timestamp: The report's timestamp.
        ///   - applicationVersion: The app's version, for logging.
        ///   - systemInfo: Builds the report's system info; it receives the report being completed.
        /// - Returns: The stored report's id, or nil when it could not be written.
        func storeRunlessProfileReport(
            _ error: CrashError,
            kind: String,
            timestamp: Date,
            applicationVersion: String,
            systemInfo: (Report) -> SystemInfo
        ) -> Report.ID? {
            guard
                let reportID = storeMetricKitReport(
                    crash: Report.Crash(diagnosis: nil, error: error), binaryImages: [], timestamp: timestamp,
                    runId: nil, finalized: true, systemInfo: systemInfo)
            else { return nil }
            os_log(
                .default, log: metricKitLog,
                "[MONITORS] Added MetricKit %{public}@ report (id=%{public}@, app %{public}@)",
                kind, reportID.description, applicationVersion)
            return reportID
        }

        /// Builds system info from MetricKit metadata, never from this process, which is not
        /// the one the diagnostic describes. The bundle ID comes from the diagnostic (its JSON before 26, or
        /// this app when it names none). The device ID,
        /// the one value every run of the app shares, comes from this run (see deviceID).
        /// Used by the legacy crash, hang, CPU and disk write paths; the 27 streams build it from the
        /// typed environment.
        func buildSystemInfo(for diagnostic: MXDiagnostic) -> SystemInfo {
            let meta = diagnostic.metaData
            let applicationVersion = diagnostic.applicationVersion
            var processID: Int?
            var buildType: BuildType = .appStore
            var lowPowerMode: Bool?
            if #available(iOS 17.0, macOS 14.0, *) {
                let pid = meta.pid
                processID = pid >= 0 ? Int(pid) : nil
                if meta.isTestFlightApp {
                    buildType = .test
                }
                lowPowerMode = meta.lowPowerModeEnabled
            }
            var bundleIdentifier: String?
            if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *), !meta.bundleIdentifier.isEmpty {
                bundleIdentifier = meta.bundleIdentifier
            }
            // Before 26 MXMetaData has no bundleIdentifier property, but the diagnostic's JSON
            // carries it (seen in an iOS 18.3.1 payload).
            bundleIdentifier =
                bundleIdentifier ?? diagnosticBundleIdentifier(fromJSON: diagnostic.jsonRepresentation())
                ?? Bundle.main.bundleIdentifier
            let osInfo = parseOSVersion(meta.osVersion)
            return SystemInfo(
                cfBundleIdentifier: bundleIdentifier,
                cfBundleShortVersionString: applicationVersion,
                cfBundleVersion: meta.applicationBuildVersion,
                cpuArch: meta.platformArchitecture,
                deviceAppHash: deviceID(forDiagnosticBundleID: bundleIdentifier),
                machine: meta.deviceType,
                osVersion: osInfo.build,
                processID: processID,
                systemName: osInfo.name,
                systemVersion: osInfo.version,
                buildType: buildType,
                lowPowerModeEnabled: lowPowerMode
            )
        }
    }

#endif
