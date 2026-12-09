//
//  DiskMonitor.swift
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
import KSCrashSwiftCore

/// The disk monitor: records total and free storage on reports. Register
/// `DiskMonitor.plugin()` in `InstallConfiguration.plugins`.
///
/// Storage sizes are recorded when the monitor is installed and re-sampled
/// periodically, and free storage is refreshed at event time so a report
/// carries the value from its own moment.
public final class DiskMonitor: CrashMonitor, Sendable {
    public static let id = "DiscSpace"

    private let poller = UnfairLock<Poller?>(nil)

    public init(host: MonitorHost<Void>, configuration: Void) {}

    /// The free-storage refresh runs inside the crash handler, so it is C.
    public var unsafeCallbacks: UnsafeMonitorCallbacks {
        UnsafeMonitorCallbacks(willHandleEvent: kscm_system_refreshFreeStorageAtEvent)
    }

    public func install() -> Bool {
        Self.record()
        let started = Poller(every: 60, queue: DispatchQueue(label: "com.kscrash.diskmonitor", qos: .utility)) {
            Self.record()
        }
        started?.start()
        poller.withLock { $0 = started }
        return true
    }

    // Stopping the poller ends every later fire. One already running finishes, and is left to:
    // all it does is record the sizes once more, which is safe at any time.
    public func uninstall() {
        poller.withLock { poller in
            poller?.stop()
            poller = nil
        }
    }

    private static func record() {
        var status = Darwin.statfs()
        guard statfs("/", &status) == 0 else { return }
        kscm_system_setDiscSpace(
            UInt64(status.f_blocks) * UInt64(status.f_bsize),
            UInt64(status.f_bfree) * UInt64(status.f_bsize))
    }
}
