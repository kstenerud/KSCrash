//
//  DiskAndBootMonitorTests.swift
//
//  Created by Alexander Cohen on 2026-12-06.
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

import KSCrashBootMonitor
import KSCrashDiskMonitor
import KSCrashMonitorPlugins
import KSCrashRecording
import KSCrashRecordingCore
import XCTest

/// The two monitors record into the System sidecar, which the System monitor
/// and its stitch cover. What is theirs is how they sit on the monitor layer.
final class DiskAndBootMonitorTests: XCTestCase {

    /// The bridge owns its table and frees it when released, so every read of the table
    /// happens while the bridge is held.
    private func withTable<P: MonitorPlugin, R>(of plugin: P, _ body: (KSCrashMonitorAPI) -> R) -> R {
        withExtendedLifetime(plugin) { body(plugin.api.pointee) }
    }

    func test_diskMonitor_keepsItsId_andDoesNotCountTowardAWorkingInstall() {
        withTable(of: DiskMonitor.plugin()) { api in
            XCTAssertEqual(String(cString: api.monitorId), "DiscSpace")
            XCTAssertEqual(api.flags, MonitorFlags.plugin)
        }
    }

    func test_diskMonitor_handsOverItsCFunctionForTheCrashHandler() {
        let refresh =
            kscm_system_refreshFreeStorageAtEvent
            as (@convention(c) (UnsafeMutablePointer<KSCrash_MonitorContext>?, UnsafeMutableRawPointer?) -> Void)?
        withTable(of: DiskMonitor.plugin()) { api in
            let hook = unsafeBitCast(api.addContextualInfoToEvent, to: UnsafeRawPointer?.self)
            XCTAssertNotNil(hook)
            XCTAssertEqual(hook, unsafeBitCast(refresh, to: UnsafeRawPointer?.self))
        }
    }

    func test_diskMonitor_startsAndStops() {
        withTable(of: DiskMonitor.plugin()) { api in
            XCTAssertTrue(api.onInstall(api.context))
            api.onUninstall(api.context)
        }
    }

    func test_bootMonitor_keepsItsId_andDoesNotCountTowardAWorkingInstall() {
        withTable(of: BootMonitor.plugin()) { api in
            XCTAssertEqual(String(cString: api.monitorId), "BootTime")
            XCTAssertEqual(api.flags, MonitorFlags.plugin)
        }
    }

    func test_bootMonitor_runsNothingInTheCrashHandler() {
        withTable(of: BootMonitor.plugin()) { api in
            XCTAssertNil(api.addContextualInfoToEvent)
        }
    }

    func test_bootMonitor_recordsOnceEveryMonitorIsInstalled() {
        withTable(of: BootMonitor.plugin()) { api in
            XCTAssertTrue(api.onInstall(api.context), "it has nothing to start")
            api.notifyAllMonitorsInstalled(api.context)
            api.onUninstall(api.context)
        }
    }

    func test_neitherWritesAReportSectionNorStitches() {
        withTable(of: DiskMonitor.plugin()) { api in
            XCTAssertNil(api.writeInReportSection)
            XCTAssertNil(api.createStitchedReport)
        }
        withTable(of: BootMonitor.plugin()) { api in
            XCTAssertNil(api.writeInReportSection)
            XCTAssertNil(api.createStitchedReport)
        }
    }

    func test_plugins_areDistinctInstances() {
        XCTAssertTrue(DiskMonitor.plugin() !== DiskMonitor.plugin())
        XCTAssertTrue(BootMonitor.plugin() !== BootMonitor.plugin())
    }
}
