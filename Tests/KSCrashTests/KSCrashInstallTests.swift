//
//  KSCrashInstallTests.swift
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
import KSCrashMonitorPlugins
import KSCrashRecording
import KSCrashRecordingCore
import KSCrashTestTools
import XCTest

@testable import KSCrash

/// The one place the test process installs KSCrash: the C core installs once
/// per process, so every assertion about the installed state lives here.
final class KSCrashInstallTests: XCTestCase {
    override func setUpWithError() throws {
        try TestInstall.ensure()
    }

    func test_installConfiguration_isTheOneInstalledWith() throws {
        let installed = try XCTUnwrap(KSCrash.shared.installConfiguration)
        XCTAssertEqual(installed.namespace, TestInstall.configuration.namespace)
        XCTAssertEqual(installed.container, .url(TestInstall.base))
        XCTAssertEqual(installed.monitors, TestInstall.configuration.monitors)
    }

    /// The hang monitor is process-global and this install is the bundle's only
    /// one, so arming it here leaves it watching for the rest of the run,
    /// suspending every thread and writing a report for any main-thread stall
    /// past its threshold in whatever test is running at the time.
    func test_install_leavesTheHangMonitorUnarmed() {
        XCTAssertFalse(hangtest_isArmed())
    }

    func test_install_createsTheStoresAtTheLocations() throws {
        let locations = try TestInstall.configuration.locations
        XCTAssertTrue(locations.root.path.hasPrefix(TestInstall.base.path), "the custom base carries the layout")
        for url in [locations.reports, locations.runs, locations.data] {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), url.path)
            XCTAssertTrue(isDirectory.boolValue, url.path)
        }
        XCTAssertTrue(kscrash_isInstalled())
    }

    /// The C install derives its directories and Swift derives its Locations
    /// from the same constants; this pins them to each other.
    func test_locations_matchTheCStoresPaths() throws {
        let locations = try TestInstall.configuration.locations
        let storeConfig = try XCTUnwrap(kscrash_getReportStoreConfiguration())
        XCTAssertEqual(String(cString: storeConfig.pointee.reportsPath), locations.reports.path)
        XCTAssertEqual(String(cString: kscrash_getRunSummariesPath()), locations.runs.path)
        XCTAssertEqual(String(cString: kscrash_getRunSidecarsPath()), locations.runSidecars.path)
        let store = kscrash_getReportStoreConfiguration().pointee
        XCTAssertEqual(String(cString: store.reportSidecarsPath), locations.reportSidecars.path)
    }

    func test_invalidConfiguration_throwsBeforeTouchingAnything() {
        var bad = InstallConfiguration(namespace: "Tests")
        bad.maxReportCount = -1
        XCTAssertThrowsError(try KSCrash.shared.install(bad)) { error in
            guard case .invalidConfiguration? = error as? InstallError else {
                return XCTFail("\(error)")
            }
        }
    }

    // MARK: - The error carries what the install knew

    func test_aRefusedPlugin_isNamedInTheSwiftError() {
        "TestPlugin".withCString { id in
            let failure = KSCrashInstallFailure(
                code: .couldNotRegisterPlugin, path: nil, systemError: 0, monitorID: id, callCount: 1)
            let error = InstallError(code: .couldNotRegisterPlugin, failure: failure)
            XCTAssertEqual(error, .couldNotRegisterPlugin(id: "TestPlugin"))
            XCTAssertTrue("\(error)".contains("\"TestPlugin\""), "\(error)")
        }
        XCTAssertEqual(InstallError(code: .couldNotRegisterPlugin), .couldNotRegisterPlugin(id: nil))
    }

    func test_aFolderThatCouldNotBeCreated_carriesItsPathAndTheSystemsReason() {
        "/var/nowhere/KSCrash/Data".withCString { path in
            let failure = KSCrashInstallFailure(
                code: .couldNotCreatePath, path: path, systemError: EACCES, monitorID: nil, callCount: 1)
            let error = InstallError(code: .couldNotCreatePath, failure: failure)
            XCTAssertEqual(error, .couldNotCreatePath("/var/nowhere/KSCrash/Data", errno: EACCES))
            XCTAssertTrue("\(error)".contains("/var/nowhere/KSCrash/Data"), "\(error)")
            XCTAssertTrue("\(error)".contains(String(cString: strerror(EACCES))), "\(error)")
        }
    }

    func test_aPathThatIsTooLong_carriesThePath() {
        "/a/very/long/path".withCString { path in
            let failure = KSCrashInstallFailure(
                code: .pathTooLong, path: path, systemError: 0, monitorID: nil, callCount: 1)
            let error = InstallError(code: .pathTooLong, failure: failure)
            XCTAssertEqual(error, .pathTooLong("/a/very/long/path"))
            XCTAssertTrue("\(error)".contains("/a/very/long/path"), "\(error)")
        }
    }

    func test_aStoreThatCouldNotBeSetUp_carriesTheSystemsReason() {
        let failure = KSCrashInstallFailure(
            code: .couldNotInitializeStore, path: nil, systemError: ENOMEM, monitorID: nil, callCount: 1)
        let error = InstallError(code: .couldNotInitializeStore, failure: failure)
        XCTAssertEqual(error, .couldNotInitializeStore(errno: ENOMEM))
        XCTAssertTrue("\(error)".contains(String(cString: strerror(ENOMEM))), "\(error)")
    }

    func test_aFailureAboutAnotherCode_saysNothingAboutThisOne() {
        "/some/path".withCString { path in
            let stale = KSCrashInstallFailure(
                code: .couldNotCreatePath, path: path, systemError: EACCES, monitorID: nil, callCount: 1)
            XCTAssertEqual(InstallError(code: .alreadyInstalled, failure: stale), .alreadyInstalled)
            XCTAssertEqual(
                InstallError(code: .couldNotRegisterPlugin, failure: stale), .couldNotRegisterPlugin(id: nil))
        }
    }

    func test_aCallAfterTheInstallFailed_saysItDidNotTryAgain() {
        "/var/nowhere/KSCrash/Data".withCString { path in
            let failure = KSCrashInstallFailure(
                code: .couldNotCreatePath, path: path, systemError: EACCES, monitorID: nil, callCount: 3)
            let error = InstallError(code: .couldNotCreatePath, failure: failure)
            XCTAssertEqual(
                error, .failedEarlier(.couldNotCreatePath("/var/nowhere/KSCrash/Data", errno: EACCES), call: 3))
            XCTAssertTrue("\(error)".contains("not tried again"), "\(error)")
            XCTAssertTrue("\(error)".contains("install call 3"), "\(error)")
            XCTAssertTrue("\(error)".contains("/var/nowhere/KSCrash/Data"), "the first failure is still told: \(error)")
        }
    }

    func test_aPathFailureThatCameWithoutItsPath_keepsTheRawCode() {
        let code = KSCrashInstallError.Code.couldNotCreatePath
        XCTAssertEqual(InstallError(code: code), .unknown(code.rawValue))
    }

    func test_theErrorDescribesItselfTheSameWayEverywhere() {
        let error: any Error = InstallError.couldNotCreatePath("/p", errno: ENOENT)
        XCTAssertEqual(error.localizedDescription, "\(error)")
        XCTAssertEqual(String(describing: error), "\(error)")
    }

    func test_secondInstall_throwsAlreadyInstalled() {
        XCTAssertThrowsError(try KSCrash.shared.install(InstallConfiguration(namespace: "Again"))) { error in
            XCTAssertEqual(error as? InstallError, .alreadyInstalled)
        }
    }

    func test_pluginEnable_readsKSCrashShared_withoutDeadlocking() throws {
        try TestInstall.ensure()
        let seen = try XCTUnwrap(installTimeConfigurationWitness, "the plugin's enable ran")
        XCTAssertNil(seen, "install is not finished while plugins enable")
    }

    // A bridge copies the pipeline's callbacks when it is added, so they have to be complete by
    // then, the sidecar path functions included.
    func test_aPluginRegisteredThroughInstall_isGivenItsSidecarPaths() throws {
        try TestInstall.ensure()
        let host = TestInstall.hostProbe.monitor.host
        let id = TestInstall.HostProbe.id

        let run = try XCTUnwrap(host.runSidecarURL())
        XCTAssertTrue(run.path.hasPrefix(TestInstall.base.path), run.path)
        XCTAssertTrue(run.path.contains(id), run.path)

        let named = try XCTUnwrap(host.reportSidecarURL(name: "probe", extension: "bin"))
        XCTAssertTrue(named.path.hasPrefix(TestInstall.base.path), named.path)
        XCTAssertTrue(named.path.contains(id), named.path)
        XCTAssertEqual(named.lastPathComponent, "probe.bin")
    }

    func test_installedPlugin_returnsTheRegisteredOne() {
        XCTAssertTrue(KSCrash.shared.installedPlugin(TestInstall.Plugin.self) === TestInstall.plugin)
        XCTAssertNil(KSCrash.shared.installedPlugin(NeverRegistered.self))
    }

    /// Conforms but is never registered; its table is never read.
    private final class NeverRegistered: MonitorPlugin, @unchecked Sendable {
        let api: UnsafeMutablePointer<KSCrashMonitorAPI> = .allocate(capacity: 1)
    }
}
