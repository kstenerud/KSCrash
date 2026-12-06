//
//  BootMonitor.swift
//
//  Created by Alexander Cohen on 2025-12-14.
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

/// The boot monitor: records the system's boot time on reports. Register
/// `BootMonitor.plugin()` in `InstallConfiguration.plugins`.
public final class BootMonitor: CrashMonitor, Sendable {
    public static let id = "BootTime"

    public init(host: MonitorHost<Void>, configuration: Void) {}

    // Before the run context is set up: reboot detection compares this run's
    // boot time against the previous run's. Boot time is constant for a run,
    // and the System sidecar is the report's one source for it.
    public func allMonitorsDidInstall() {
        let value = kssysctl_timevalForName("kern.boottime")
        if value.tv_sec > 0 {
            kscm_system_setBootTime(Int64(value.tv_sec))
        }
    }
}
