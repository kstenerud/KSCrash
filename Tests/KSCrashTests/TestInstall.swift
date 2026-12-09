//
//  TestInstall.swift
//
//  Created by Alexander Cohen on 2026-08-22.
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
import KSCrashBootMonitor
import KSCrashDiskMonitor
import KSCrashMonitorPlugins
import KSCrashRecording
import KSCrashRecordingCore
import XCTest

@testable import KSCrash

/// The one install the test process makes: the C core installs once, so every
/// test that needs an installed reporter shares this one.
///
/// Under `swift test` every bundle shares one process, and the suites that
/// install in extension-reporting mode sort ahead of this one. They look this
/// class up by name through the runtime before installing and let it claim
/// the process first, so the install this bundle's suites need always wins
/// and they attach to it instead of the other way round.
@objc(KSCrashTestsInstallClaim)
final class InstallClaim: NSObject {
    @objc static func claim() {
        _ = try? TestInstall.ensure()
    }
}

/// The last report id the did-write crash-time callback delivered; the
/// callback must stay non-capturing, so this is file scope.
///
/// Guarded because the callback genuinely fires on more than one thread: a monitor
/// writing a report on its own thread (the watchdog does) can overlap a report the
/// test thread is writing.
private nonisolated(unsafe) var didWriteWitnessStorage: String?
private let didWriteWitnessLock = NSLock()

var didWriteWitness: String? {
    get { didWriteWitnessLock.withLock { didWriteWitnessStorage } }
    set { didWriteWitnessLock.withLock { didWriteWitnessStorage = newValue } }
}

/// What the plugin's enable saw when it read `KSCrash.shared` mid-install
/// (outer nil until enable runs). Plugin callbacks may reasonably touch the
/// shared reporter, so install must not hold its lock across them.
nonisolated(unsafe) var installTimeConfigurationWitness: InstallConfiguration??

/// What the report call answered when the plugin tried it from its run-context callback, part
/// way through the install (nil until that callback runs). The writer gives up, so nothing is
/// stored either way: the outcome only says whether the call was taken.
nonisolated(unsafe) var installTimeReportOutcome: KSCrashReportOutcome?

enum TestInstall {
    /// A plugin over a minimal C monitor table, to prove registration round-trips.
    final class Plugin: MonitorPlugin, @unchecked Sendable {
        // Written once by strdup and never mutated or freed.
        nonisolated(unsafe) private static let monitorID: UnsafePointer<CChar> = UnsafePointer(
            strdup("KSCrashTestsPlugin")!)
        let api: UnsafeMutablePointer<KSCrashMonitorAPI>

        init() {
            api = .allocate(capacity: 1)
            api.initialize(to: KSCrashMonitorAPI())
            api.pointee.monitorId = Plugin.monitorID
            api.pointee.flags = .plugin
            api.pointee.onInstall = { _ in
                if installTimeConfigurationWitness == nil {
                    installTimeConfigurationWitness = .some(KSCrash.shared.installConfiguration)
                }
                return true
            }
            api.pointee.addContextualInfoToEvent = { _, _ in }
            api.pointee.notifyRunContextReady = { _ in
                installTimeReportOutcome = kscrash_reportIdentity(
                    "com.kscrash.tests.install-time", "test", { _, _, _, _ in false }, nil)
            }
            // Writes a marker, so a test can see whether the system asked this monitor for its
            // section.
            api.pointee.writeInReportSection = { _, writer, _ in
                writer?.pointee.addBooleanElement(writer, "written", true)
            }
        }
    }

    /// A monitor on the Swift layer that only keeps its host, so a test can ask what a plugin
    /// registered through install is given.
    final class HostProbe: CrashMonitor, Sendable {
        static let id = "KSCrashTestsHostProbe"
        let host: MonitorHost<Void>

        init(host: MonitorHost<Void>, configuration: Void) {
            self.host = host
        }
    }

    static let plugin = Plugin()
    static let hostProbe = HostProbe.plugin()
    static let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("KSCrashTests-\(UUID().uuidString)", isDirectory: true)
    static let configuration: InstallConfiguration = {
        var config = InstallConfiguration(namespace: "Tests")
        config.container = .url(base)
        // Explicitly empty, not left at its default, which includes hangs: the
        // hang monitor is process-global, so an install that arms it freezes
        // every thread and writes a report for any main-thread stall past its
        // threshold, anywhere in the bundle. A test that wants one arms it
        // itself (see hangtest_arm).
        config.monitors = []
        config.plugins = [plugin, hostProbe, DiskMonitor.plugin(), BootMonitor.plugin()]
        var callbacks = UnsafeCrashTimeCallbacks()
        callbacks.didWriteReport = { _, reportID in
            didWriteWitness = String(cString: reportID)
        }
        config.unsafeCrashTimeCallbacks = callbacks
        return config
    }()

    private static let result: Result<Void, Error> = Result { try KSCrash.shared.install(configuration) }

    /// Installs on first use; rethrows the install's error on every use after a failure.
    /// Losing the one-per-process install to another suite (the corpse tests' extension-mode
    /// install, when every test target shares a process) is a skip, not a failure: these
    /// suites need this install's configuration, and each bundle still runs fully in its own
    /// process under xcodebuild.
    static func ensure() throws {
        do {
            try result.get()
        } catch InstallError.alreadyInstalled {
            throw XCTSkip(
                """
                SKIPPED, not failed: another test suite already claimed this process's one \
                KSCrash install (the crash-extension suite installs in extension-reporting \
                mode when it runs first). Under `swift test` every bundle shares one process, \
                so whichever suite installs first wins. For full coverage run this bundle \
                alone (`swift test --filter KSCrashTests`) or via xcodebuild, where bundles \
                get their own processes. See .claude/rules/testing.md.
                """)
        }
    }
}
