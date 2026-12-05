//
//  CorpseReporting.swift
//
//  Created by Alexander Cohen on 2026-07-05.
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
import KSCrashMonitorPlugins
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashReportModel
import KSCrashSwiftCore

#if canImport(CrashReportExtension)
    import CrashReportExtension
#endif

/// The extension-reporting install's process-wide state: the kcdata options the install ran
/// with, which the capture flow reads.
enum CorpseReporting {
    struct Active {
        let savesKCData: Bool
        let kcdataDirectory: URL
    }

    /// Set once by the extension-reporting install, read by every capture.
    static let active = UnfairLock<Active?>(nil)

    /// The monitor bridge the extension process installs and captures through. App-side, the
    /// developer registers `CrashReportExtensionMonitor` through `config.plugins` instead.
    static let bridge = Monitor(CrashReportExtensionMonitor.self)

    /// Captures run one at a time: the crashed run's id travels from the corpse to the
    /// report writer through a process global, and the system makes no promise about
    /// delivering one corpse at a time. Recursive, since the raw-input capture runs the
    /// snapshot capture inside it.
    static let captureLock = NSRecursiveLock()
}

extension KSCrash {

    /// Install in extension-reporting mode: initializes the report store and the
    /// report-writing pipeline, registers the crash-report-extension monitor, and nothing
    /// else. No crash handlers, no app-lifecycle state, no console log. Call once, from the
    /// extension's init; each corpse is then reported with `captureCrashReport`.
    ///
    /// `area` is the same value the app lists in `SendConfiguration.reportSources`; both
    /// sides derive the report area's layout from it identically. Throws the area's own
    /// resolution errors: `InstallError.containerUnavailable` for an unresolvable app group,
    /// `InstallError.invalidConfiguration` when the area belongs to a normal install, and
    /// the install's own `InstallError` when the install itself fails. A failed install is
    /// final, as for `install(_:)`.
    ///
    /// ```swift
    /// struct MyCrashReporter: CrashReporterExtension {
    ///     init() {
    ///         let area = CorpseReportingConfiguration(
    ///             namespace: "MyApp", container: .appGroup("group.com.example.app"))
    ///         try? KSCrash.shared.installForCorpseReporting(with: area)
    ///     }
    ///
    ///     func processCrashReport(process: CrashedProcess) {
    ///         _ = try? KSCrash.shared.captureCrashReport(from: process)
    ///     }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - area: The shared report area to install into.
    ///   - savesKCData: Debugging aid: when true, each capture writes the corpse's raw kcdata
    ///     crash-info blob before parsing it, best effort. Off by default.
    ///   - kcdataDirectory: Where `savesKCData` dumps the blobs; the install root's `KCData`
    ///     directory when nil.
    public func installForCorpseReporting(
        with area: CorpseReportingConfiguration,
        savesKCData: Bool = false,
        kcdataDirectory: URL? = nil
    ) throws {
        let root = try area.processRoot
        // Declare what this store is before creating it: the app decides whether it may
        // drain an area by reading this, so a store that cannot say what it is must not
        // come into existence and collect reports nobody will come for.
        let manifestURL = root.appendingPathComponent(StoreManifest.filename)
        // An area a normal install declared is not this one's to claim: that store writes
        // its reports in place and stitches them from sidecars and run data beside them.
        // Refusing before anything is written names the misconfiguration, and keeps the
        // declaration below from standing over someone else's even for the moment before
        // the install itself is refused.
        if StoreManifest.read(atProcessRoot: root)?.kind == StoreManifest.selfKind {
            throw InstallError.invalidConfiguration(
                "the area for namespace \(area.namespace) is declared as a self-install store")
        }
        let previousDeclaration = try? Data(contentsOf: manifestURL)
        // The declaration is the first file this install creates, and a file created under the
        // container's default class cannot be written before the first unlock after a reboot. A
        // failed declaration fails the install, so the root is set to class D (no protection)
        // first, rather than in the C install below, which would never run.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ksfu_setDataProtectionAtPath(root.path, KSFUDataProtectionNone)
        try StoreManifest.write(kind: StoreManifest.corpseKind, atProcessRoot: root)
        let result = kscrash_installForCorpseReporting(root.path, CorpseReporting.bridge.api, 1)
        guard result == KSCrashInstallError.Code.none else {
            // Nothing was installed, so the declaration above outlives the call as a lie.
            // Left standing over a normal install's store sharing this container, it
            // invites another process to drain reports that are written in place and
            // stitched from sidecars and run data that would stay behind. Put back what
            // was there, including nothing.
            if let previousDeclaration {
                try? previousDeclaration.write(to: manifestURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: manifestURL)
            }
            throw InstallError.afterInstall(returning: result)
        }
        let active = CorpseReporting.Active(
            savesKCData: savesKCData,
            kcdataDirectory: kcdataDirectory ?? root.appendingPathComponent("KCData", isDirectory: true))
        CorpseReporting.active.withLock { $0 = active }
    }
}

#if canImport(CrashReportExtension)

    @available(iOS 27.0, macOS 27.0, *)
    extension KSCrash {

        /// Writes a standard KSCrash crash report for a crashed process, from inside a
        /// CrashReportExtension's `processCrashReport(process:)`. The report lands in the
        /// report area configured by `installForCorpseReporting(with:)`, stamped with the
        /// crashed run's ID when the process embedded KSCrash, and the app picks it up on a
        /// later launch. Returns the new report's ID.
        ///
        /// Each capture keeps the corpse threads' port rights for the process lifetime (by
        /// design for a short-lived extension; see `ksmc_getContextForTaskThread`).
        public func captureCrashReport(from process: CrashedProcess) throws -> Report.ID {
            let images = process.binaryImages.map { image in
                CorpseSnapshot.Image(
                    path: image.path,
                    uuid: image.uuid?.uuidString,
                    baseAddress: image.baseAddress,
                    size: image.size,
                    cpuType: image.cpuType,
                    cpuSubType: image.cpuSubType)
            }
            return try captureCrashReport(
                corpse: process.corpsePort, images: images, exception: process.reason.exception)
        }
    }

#endif
