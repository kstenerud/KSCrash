//
//  SystemInfo.swift
//
//  Created by Alexander Cohen on 2024-12-09.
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

/// The build type of the application.
public enum BuildType: RawRepresentable, Codable, Sendable, Equatable {
    case simulator
    case debug
    case release
    case test
    case appStore
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "simulator": self = .simulator
        case "debug": self = .debug
        case "release": self = .release
        case "test": self = .test
        case "app store": self = .appStore
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .simulator: return "simulator"
        case .debug: return "debug"
        case .release: return "release"
        case .test: return "test"
        case .appStore: return "app store"
        case .unknown(let value): return value
        }
    }
}

/// Battery charging state.
public enum BatteryState: Int, Codable, Sendable, Equatable {
    case unknown = 0
    case unplugged = 1
    case charging = 2
    case full = 3
}

/// Device thermal state.
public enum ThermalState: Int, Codable, Sendable, Equatable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3
}

/// CPU state from sliding-window usage tracking.
public enum CPUState: String, Codable, Sendable, Equatable {
    case normal
    case warning
    case critical
}

/// System information at the time of crash.
public struct SystemInfo: Codable, Sendable, Equatable {
    /// Bundle executable name.
    public var cfBundleExecutable: String?

    /// Full path to the bundle executable.
    public var cfBundleExecutablePath: String?

    /// Bundle identifier.
    public var cfBundleIdentifier: String?

    /// Bundle display name.
    public var cfBundleName: String?

    /// Short version string (marketing version).
    public var cfBundleShortVersionString: String?

    /// Bundle version (build number).
    public var cfBundleVersion: String?

    /// Timestamp when the app was started. A report carries it to the whole second.
    public var appStartTime: Date?

    /// UUID of the app binary.
    public var appUUID: String?

    /// Application usage statistics.
    public var applicationStats: ApplicationStats?

    /// System boot time. A report carries it to the whole second.
    public var bootTime: Date?

    /// CPU architecture string (e.g., "arm64", "x86_64").
    public var cpuArch: String?

    /// CPU type code.
    public var cpuType: Int?

    /// CPU subtype code.
    public var cpuSubtype: Int?

    /// Binary CPU architecture (may differ from runtime on Rosetta).
    public var binaryArch: String?

    /// Binary CPU type.
    public var binaryCPUType: Int?

    /// Binary CPU subtype.
    public var binaryCPUSubtype: Int?

    /// Hash identifying the device and app combination.
    public var deviceAppHash: String?

    /// Whether the device is jailbroken.
    public var jailbroken: Bool?

    /// Whether the process is running under Rosetta translation.
    public var procTranslated: Bool?

    /// Whether a debugger was attached to the process.
    public var isBeingDebugged: Bool?

    /// Darwin kernel version string.
    public var kernelVersion: String?

    /// Machine identifier (e.g., "iPhone14,2").
    public var machine: String?

    /// Memory information.
    public var memory: MemoryInfo?

    /// Model identifier.
    public var model: String?

    /// OS build version.
    public var osVersion: String?

    /// Parent process ID.
    public var parentProcessID: Int?

    /// Parent process name.
    public var parentProcessName: String?

    /// Process ID.
    public var processID: Int?

    /// Process name.
    public var processName: String?

    /// Process start time as wall-clock nanoseconds since the Unix epoch.
    public var processStartWallClockNs: UInt64?

    /// Process start time on the monotonic clock, in nanoseconds.
    public var processStartMonotonicNs: UInt64?

    /// System name (e.g., "iOS", "macOS").
    public var systemName: String?

    /// System version (e.g., "17.0").
    public var systemVersion: String?

    /// Timezone identifier.
    public var timeZone: String?

    /// Total storage in bytes.
    public var storage: Int64?

    /// Free storage in bytes.
    public var freeStorage: Int64?

    /// Build type of the application.
    public var buildType: BuildType?

    /// Clang version used to compile the app.
    public var clangVersion: String?

    /// App memory information.
    public var appMemory: AppMemoryInfo?

    /// Whether Low Power Mode was enabled at the time of the event.
    public var lowPowerModeEnabled: Bool?

    /// Battery level (0–100), nil if unavailable.
    public var batteryLevel: Int?

    /// Battery charging state.
    public var batteryState: BatteryState?

    /// Number of active CPU cores.
    public var cpuCoreCount: Int?

    /// App user-space CPU usage in permil of one core (e.g., 1500 = 1.5 cores worth of user time).
    public var cpuUsageUser: Int?

    /// App kernel-space CPU usage in permil of one core (e.g., 200 = 0.2 cores worth of kernel time).
    public var cpuUsageSystem: Int?

    /// CPU state from sliding-window usage tracking.
    public var cpuState: CPUState?

    /// Sliding-window average CPU usage in permil of total capacity.
    public var cpuAverageUsagePermil: Int?

    /// CPU seconds accumulated in the active threshold window.
    public var cpuTimeInWindow: TimeInterval?

    /// Wall seconds of the active threshold window.
    public var cpuWallTimeInWindow: TimeInterval?

    /// Device thermal state.
    public var thermalState: ThermalState?

    /// Process thread count.
    public var threadCount: Int?

    /// Whether protected data was available (device unlocked).
    public var dataProtectionActive: Bool?

    public init(
        cfBundleExecutable: String? = nil,
        cfBundleExecutablePath: String? = nil,
        cfBundleIdentifier: String? = nil,
        cfBundleName: String? = nil,
        cfBundleShortVersionString: String? = nil,
        cfBundleVersion: String? = nil,
        appStartTime: Date? = nil,
        appUUID: String? = nil,
        applicationStats: ApplicationStats? = nil,
        bootTime: Date? = nil,
        cpuArch: String? = nil,
        cpuType: Int? = nil,
        cpuSubtype: Int? = nil,
        binaryArch: String? = nil,
        binaryCPUType: Int? = nil,
        binaryCPUSubtype: Int? = nil,
        deviceAppHash: String? = nil,
        jailbroken: Bool? = nil,
        procTranslated: Bool? = nil,
        isBeingDebugged: Bool? = nil,
        kernelVersion: String? = nil,
        machine: String? = nil,
        memory: MemoryInfo? = nil,
        model: String? = nil,
        osVersion: String? = nil,
        parentProcessID: Int? = nil,
        parentProcessName: String? = nil,
        processID: Int? = nil,
        processName: String? = nil,
        processStartWallClockNs: UInt64? = nil,
        processStartMonotonicNs: UInt64? = nil,
        systemName: String? = nil,
        systemVersion: String? = nil,
        timeZone: String? = nil,
        storage: Int64? = nil,
        freeStorage: Int64? = nil,
        buildType: BuildType? = nil,
        clangVersion: String? = nil,
        appMemory: AppMemoryInfo? = nil,
        lowPowerModeEnabled: Bool? = nil,
        batteryLevel: Int? = nil,
        batteryState: BatteryState? = nil,
        cpuCoreCount: Int? = nil,
        cpuUsageUser: Int? = nil,
        cpuUsageSystem: Int? = nil,
        cpuState: CPUState? = nil,
        cpuAverageUsagePermil: Int? = nil,
        cpuTimeInWindow: TimeInterval? = nil,
        cpuWallTimeInWindow: TimeInterval? = nil,
        thermalState: ThermalState? = nil,
        threadCount: Int? = nil,
        dataProtectionActive: Bool? = nil
    ) {
        self.cfBundleExecutable = cfBundleExecutable
        self.cfBundleExecutablePath = cfBundleExecutablePath
        self.cfBundleIdentifier = cfBundleIdentifier
        self.cfBundleName = cfBundleName
        self.cfBundleShortVersionString = cfBundleShortVersionString
        self.cfBundleVersion = cfBundleVersion
        self.appStartTime = appStartTime
        self.appUUID = appUUID
        self.applicationStats = applicationStats
        self.bootTime = bootTime
        self.cpuArch = cpuArch
        self.cpuType = cpuType
        self.cpuSubtype = cpuSubtype
        self.binaryArch = binaryArch
        self.binaryCPUType = binaryCPUType
        self.binaryCPUSubtype = binaryCPUSubtype
        self.deviceAppHash = deviceAppHash
        self.jailbroken = jailbroken
        self.procTranslated = procTranslated
        self.isBeingDebugged = isBeingDebugged
        self.kernelVersion = kernelVersion
        self.machine = machine
        self.memory = memory
        self.model = model
        self.osVersion = osVersion
        self.parentProcessID = parentProcessID
        self.parentProcessName = parentProcessName
        self.processID = processID
        self.processName = processName
        self.processStartWallClockNs = processStartWallClockNs
        self.processStartMonotonicNs = processStartMonotonicNs
        self.systemName = systemName
        self.systemVersion = systemVersion
        self.timeZone = timeZone
        self.storage = storage
        self.freeStorage = freeStorage
        self.buildType = buildType
        self.clangVersion = clangVersion
        self.appMemory = appMemory
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.batteryLevel = batteryLevel
        self.batteryState = batteryState
        self.cpuCoreCount = cpuCoreCount
        self.cpuUsageUser = cpuUsageUser
        self.cpuUsageSystem = cpuUsageSystem
        self.cpuState = cpuState
        self.cpuAverageUsagePermil = cpuAverageUsagePermil
        self.cpuTimeInWindow = cpuTimeInWindow
        self.cpuWallTimeInWindow = cpuWallTimeInWindow
        self.thermalState = thermalState
        self.threadCount = threadCount
        self.dataProtectionActive = dataProtectionActive
    }

    enum CodingKeys: String, CodingKey {
        case cfBundleExecutable = "CFBundleExecutable"
        case cfBundleExecutablePath = "CFBundleExecutablePath"
        case cfBundleIdentifier = "CFBundleIdentifier"
        case cfBundleName = "CFBundleName"
        case cfBundleShortVersionString = "CFBundleShortVersionString"
        case cfBundleVersion = "CFBundleVersion"
        case appStartTime = "app_start_time"
        case appUUID = "app_uuid"
        case applicationStats = "application_stats"
        case bootTime = "boot_time"
        case cpuArch = "cpu_arch"
        case cpuType = "cpu_type"
        case cpuSubtype = "cpu_subtype"
        case binaryArch = "binary_arch"
        case binaryCPUType = "binary_cpu_type"
        case binaryCPUSubtype = "binary_cpu_subtype"
        case deviceAppHash = "device_app_hash"
        case jailbroken
        case procTranslated = "proc_translated"
        case isBeingDebugged = "is_being_debugged"
        case kernelVersion = "kernel_version"
        case machine
        case memory
        case model
        case osVersion = "os_version"
        case parentProcessID = "parent_process_id"
        case parentProcessName = "parent_process_name"
        case processID = "process_id"
        case processName = "process_name"
        case processStartWallClockNs = "process_start_wall_clock_ns"
        case processStartMonotonicNs = "process_start_monotonic_ns"
        case systemName = "system_name"
        case systemVersion = "system_version"
        case timeZone = "time_zone"
        case storage
        case freeStorage
        case buildType = "build_type"
        case clangVersion = "clang_version"
        case appMemory = "app_memory"
        case lowPowerModeEnabled = "low_power_mode_enabled"
        case batteryLevel = "battery_level"
        case batteryState = "battery_state"
        case cpuCoreCount = "cpu_core_count"
        case cpuUsageUser = "cpu_usage_user"
        case cpuUsageSystem = "cpu_usage_system"
        case cpuState = "cpu_state"
        case cpuAverageUsagePermil = "cpu_average_usage_permil"
        case cpuTimeInWindow = "cpu_time_in_window"
        case cpuWallTimeInWindow = "cpu_wall_time_in_window"
        case thermalState = "thermal_state"
        case threadCount = "thread_count"
        case dataProtectionActive = "data_protection_active"
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cfBundleExecutable = try c.decodeIfPresent(String.self, forKey: .cfBundleExecutable)
        cfBundleExecutablePath = try c.decodeIfPresent(String.self, forKey: .cfBundleExecutablePath)
        cfBundleIdentifier = try c.decodeIfPresent(String.self, forKey: .cfBundleIdentifier)
        cfBundleName = try c.decodeIfPresent(String.self, forKey: .cfBundleName)
        cfBundleShortVersionString = try c.decodeIfPresent(String.self, forKey: .cfBundleShortVersionString)
        cfBundleVersion = try c.decodeIfPresent(String.self, forKey: .cfBundleVersion)
        appUUID = try c.decodeIfPresent(String.self, forKey: .appUUID)
        applicationStats = try c.decodeIfPresent(ApplicationStats.self, forKey: .applicationStats)
        cpuArch = try c.decodeIfPresent(String.self, forKey: .cpuArch)
        cpuType = try c.decodeIfPresent(Int.self, forKey: .cpuType)
        cpuSubtype = try c.decodeIfPresent(Int.self, forKey: .cpuSubtype)
        binaryArch = try c.decodeIfPresent(String.self, forKey: .binaryArch)
        binaryCPUType = try c.decodeIfPresent(Int.self, forKey: .binaryCPUType)
        binaryCPUSubtype = try c.decodeIfPresent(Int.self, forKey: .binaryCPUSubtype)
        deviceAppHash = try c.decodeIfPresent(String.self, forKey: .deviceAppHash)
        jailbroken = try c.decodeIfPresent(Bool.self, forKey: .jailbroken)
        procTranslated = try c.decodeIfPresent(Bool.self, forKey: .procTranslated)
        isBeingDebugged = try c.decodeIfPresent(Bool.self, forKey: .isBeingDebugged)
        kernelVersion = try c.decodeIfPresent(String.self, forKey: .kernelVersion)
        machine = try c.decodeIfPresent(String.self, forKey: .machine)
        memory = try c.decodeIfPresent(MemoryInfo.self, forKey: .memory)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        osVersion = try c.decodeIfPresent(String.self, forKey: .osVersion)
        parentProcessID = try c.decodeIfPresent(Int.self, forKey: .parentProcessID)
        parentProcessName = try c.decodeIfPresent(String.self, forKey: .parentProcessName)
        processID = try c.decodeIfPresent(Int.self, forKey: .processID)
        processName = try c.decodeIfPresent(String.self, forKey: .processName)
        processStartWallClockNs = try c.decodeIfPresent(UInt64.self, forKey: .processStartWallClockNs)
        processStartMonotonicNs = try c.decodeIfPresent(UInt64.self, forKey: .processStartMonotonicNs)
        systemName = try c.decodeIfPresent(String.self, forKey: .systemName)
        systemVersion = try c.decodeIfPresent(String.self, forKey: .systemVersion)
        timeZone = try c.decodeIfPresent(String.self, forKey: .timeZone)
        storage = try c.decodeIfPresent(Int64.self, forKey: .storage)
        freeStorage = try c.decodeIfPresent(Int64.self, forKey: .freeStorage)
        buildType = try c.decodeIfPresent(BuildType.self, forKey: .buildType)
        clangVersion = try c.decodeIfPresent(String.self, forKey: .clangVersion)
        appMemory = try c.decodeIfPresent(AppMemoryInfo.self, forKey: .appMemory)
        lowPowerModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .lowPowerModeEnabled)
        batteryLevel = try c.decodeIfPresent(Int.self, forKey: .batteryLevel)
        batteryState = try c.decodeIfPresent(BatteryState.self, forKey: .batteryState)
        cpuCoreCount = try c.decodeIfPresent(Int.self, forKey: .cpuCoreCount)
        cpuUsageUser = try c.decodeIfPresent(Int.self, forKey: .cpuUsageUser)
        cpuUsageSystem = try c.decodeIfPresent(Int.self, forKey: .cpuUsageSystem)
        cpuState = try c.decodeIfPresent(CPUState.self, forKey: .cpuState)
        cpuAverageUsagePermil = try c.decodeIfPresent(Int.self, forKey: .cpuAverageUsagePermil)
        cpuTimeInWindow = try c.decodeIfPresent(TimeInterval.self, forKey: .cpuTimeInWindow)
        cpuWallTimeInWindow = try c.decodeIfPresent(TimeInterval.self, forKey: .cpuWallTimeInWindow)
        thermalState = try c.decodeIfPresent(ThermalState.self, forKey: .thermalState)
        threadCount = try c.decodeIfPresent(Int.self, forKey: .threadCount)
        dataProtectionActive = try c.decodeIfPresent(Bool.self, forKey: .dataProtectionActive)

        // Dates arrive as ISO 8601 strings from the system stitch
        if let str = try c.decodeIfPresent(String.self, forKey: .appStartTime) {
            appStartTime = Self.parseISO8601(str)
        } else {
            appStartTime = nil
        }
        if let str = try c.decodeIfPresent(String.self, forKey: .bootTime) {
            bootTime = Self.parseISO8601(str)
        } else {
            bootTime = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(cfBundleExecutable, forKey: .cfBundleExecutable)
        try c.encodeIfPresent(cfBundleExecutablePath, forKey: .cfBundleExecutablePath)
        try c.encodeIfPresent(cfBundleIdentifier, forKey: .cfBundleIdentifier)
        try c.encodeIfPresent(cfBundleName, forKey: .cfBundleName)
        try c.encodeIfPresent(cfBundleShortVersionString, forKey: .cfBundleShortVersionString)
        try c.encodeIfPresent(cfBundleVersion, forKey: .cfBundleVersion)
        try c.encodeIfPresent(appUUID, forKey: .appUUID)
        try c.encodeIfPresent(applicationStats, forKey: .applicationStats)
        try c.encodeIfPresent(cpuArch, forKey: .cpuArch)
        try c.encodeIfPresent(cpuType, forKey: .cpuType)
        try c.encodeIfPresent(cpuSubtype, forKey: .cpuSubtype)
        try c.encodeIfPresent(binaryArch, forKey: .binaryArch)
        try c.encodeIfPresent(binaryCPUType, forKey: .binaryCPUType)
        try c.encodeIfPresent(binaryCPUSubtype, forKey: .binaryCPUSubtype)
        try c.encodeIfPresent(deviceAppHash, forKey: .deviceAppHash)
        try c.encodeIfPresent(jailbroken, forKey: .jailbroken)
        try c.encodeIfPresent(procTranslated, forKey: .procTranslated)
        try c.encodeIfPresent(isBeingDebugged, forKey: .isBeingDebugged)
        try c.encodeIfPresent(kernelVersion, forKey: .kernelVersion)
        try c.encodeIfPresent(machine, forKey: .machine)
        try c.encodeIfPresent(memory, forKey: .memory)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(osVersion, forKey: .osVersion)
        try c.encodeIfPresent(parentProcessID, forKey: .parentProcessID)
        try c.encodeIfPresent(parentProcessName, forKey: .parentProcessName)
        try c.encodeIfPresent(processID, forKey: .processID)
        try c.encodeIfPresent(processName, forKey: .processName)
        try c.encodeIfPresent(processStartWallClockNs, forKey: .processStartWallClockNs)
        try c.encodeIfPresent(processStartMonotonicNs, forKey: .processStartMonotonicNs)
        try c.encodeIfPresent(systemName, forKey: .systemName)
        try c.encodeIfPresent(systemVersion, forKey: .systemVersion)
        try c.encodeIfPresent(timeZone, forKey: .timeZone)
        try c.encodeIfPresent(storage, forKey: .storage)
        try c.encodeIfPresent(freeStorage, forKey: .freeStorage)
        try c.encodeIfPresent(buildType, forKey: .buildType)
        try c.encodeIfPresent(clangVersion, forKey: .clangVersion)
        try c.encodeIfPresent(appMemory, forKey: .appMemory)
        try c.encodeIfPresent(lowPowerModeEnabled, forKey: .lowPowerModeEnabled)
        try c.encodeIfPresent(batteryLevel, forKey: .batteryLevel)
        try c.encodeIfPresent(batteryState, forKey: .batteryState)
        try c.encodeIfPresent(cpuCoreCount, forKey: .cpuCoreCount)
        try c.encodeIfPresent(cpuUsageUser, forKey: .cpuUsageUser)
        try c.encodeIfPresent(cpuUsageSystem, forKey: .cpuUsageSystem)
        try c.encodeIfPresent(cpuState, forKey: .cpuState)
        try c.encodeIfPresent(cpuAverageUsagePermil, forKey: .cpuAverageUsagePermil)
        try c.encodeIfPresent(cpuTimeInWindow, forKey: .cpuTimeInWindow)
        try c.encodeIfPresent(cpuWallTimeInWindow, forKey: .cpuWallTimeInWindow)
        try c.encodeIfPresent(thermalState, forKey: .thermalState)
        try c.encodeIfPresent(threadCount, forKey: .threadCount)
        try c.encodeIfPresent(dataProtectionActive, forKey: .dataProtectionActive)

        if let appStartTime {
            try c.encode(Self.formatISO8601(appStartTime), forKey: .appStartTime)
        }
        if let bootTime {
            try c.encode(Self.formatISO8601(bootTime), forKey: .bootTime)
        }
    }

    /// The wire form of `app_start_time` and `boot_time`: whole seconds, which is what the
    /// System stitch writes from the run's sidecar. A report encoded from the model then
    /// carries the same string as the stored report it was decoded from. A fraction of a
    /// second is dropped, as the sidecar's integer seconds drop it.
    private static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)))
    }
}
