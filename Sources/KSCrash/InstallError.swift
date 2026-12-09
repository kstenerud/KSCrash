//
//  InstallError.swift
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
import KSCrashRecording

/// Why `KSCrash.install(_:)` failed. Its description says so in a sentence, with everything
/// the case carries.
public enum InstallError: Error, Equatable, Sendable {
    case alreadyInstalled
    /// A path KSCrash needs is too long for it to use; the string is the path.
    case pathTooLong(String)
    /// A folder KSCrash needs could not be created; the string is its path, and `errno` is
    /// the system's reason.
    case couldNotCreatePath(String, errno: Int32)
    /// The report store could not be set up; `errno` is the system's reason.
    case couldNotInitializeStore(errno: Int32)
    /// None of the crash monitors could be installed.
    case couldNotInitializeCrashState
    /// A plugin's monitor could not be registered; `id` is the monitor's id, when it is known.
    case couldNotRegisterPlugin(id: String?)
    /// The app group container could not be resolved; the string is the group identifier.
    case containerUnavailable(String)
    /// The configuration cannot be installed as given; the string says why.
    case invalidConfiguration(String)
    /// The live metadata store could not be created; the string says why.
    case metadataStoreUnavailable(String)
    /// An install error with no case of its own, or one that came without what its case
    /// carries; the value is the raw code.
    case unknown(Int)
    /// The install had already failed, and a failed install is final, so this call did not
    /// try again. Carries that failure, and `call` counts the install calls that have got it:
    /// 2 for the first call after the one that failed.
    indirect case failedEarlier(InstallError, call: Int)

    /// The error for a failed C install.
    ///
    /// - Parameters:
    ///   - code: What the install call returned.
    ///   - failure: What the install recorded about its failure, when it recorded one.
    package init(code: KSCrashInstallError.Code, failure: KSCrashInstallFailure? = nil) {
        // An install refused as already installed returns its code and records nothing, so a
        // failure that is not about this code says nothing about it.
        let failure = failure?.code == code ? failure : nil
        let path = failure?.path.map { String(cString: $0) }
        let failed: InstallError
        switch code {
        case .alreadyInstalled:
            failed = .alreadyInstalled
        case .pathTooLong:
            failed = path.map { .pathTooLong($0) } ?? .unknown(code.rawValue)
        case .couldNotCreatePath:
            failed = path.map { .couldNotCreatePath($0, errno: failure?.systemError ?? 0) } ?? .unknown(code.rawValue)
        case .couldNotInitializeStore:
            failed = .couldNotInitializeStore(errno: failure?.systemError ?? 0)
        case .couldNotInitializeCrashState:
            failed = .couldNotInitializeCrashState
        case .couldNotRegisterPlugin:
            failed = .couldNotRegisterPlugin(id: failure?.monitorID.map { String(cString: $0) })
        default:
            failed = .unknown(code.rawValue)
        }
        // The call that failed is the first to get the failure. Any call after it got the same
        // failure back without running.
        if let failure, failure.callCount > 1 {
            self = .failedEarlier(failed, call: Int(failure.callCount))
        } else {
            self = failed
        }
    }

    /// The error for a C install call that has just returned `code`.
    package static func afterInstall(returning code: KSCrashInstallError.Code) -> InstallError {
        var failure = KSCrashInstallFailure()
        return InstallError(code: code, failure: kscrash_getInstallFailure(&failure) ? failure : nil)
    }
}

extension InstallError: CustomStringConvertible, LocalizedError {
    public var description: String {
        switch self {
        case .alreadyInstalled:
            return "KSCrash is already installed"
        case .pathTooLong(let path):
            return "a path KSCrash needs is too long (\(path.utf8.count) bytes): \(path)"
        case .couldNotCreatePath(let path, let code):
            return "could not create \(path): \(Self.reason(code))"
        case .couldNotInitializeStore(let code):
            return "the report store could not be set up: \(Self.reason(code))"
        case .couldNotInitializeCrashState:
            return "none of the crash monitors could be installed"
        case .couldNotRegisterPlugin(let id):
            return id.map { "the plugin monitor \"\($0)\" could not be registered" }
                ?? "a plugin monitor could not be registered"
        case .containerUnavailable(let group):
            return "the app group container is unavailable: \(group)"
        case .invalidConfiguration(let reason):
            return "the configuration cannot be installed: \(reason)"
        case .metadataStoreUnavailable(let reason):
            return "the metadata store is unavailable: \(reason)"
        case .unknown(let code):
            return "the install failed with code \(code)"
        case .failedEarlier(let failed, let call):
            return "the install had already failed and was not tried again (install call \(call)): \(failed)"
        }
    }

    public var errorDescription: String? { description }

    /// The system's words for an errno, with the number, or that there is none.
    private static func reason(_ code: Int32) -> String {
        code == 0 ? "no system error was recorded" : "\(String(cString: strerror(code))) (errno \(code))"
    }
}
