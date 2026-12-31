//
//  StitchContext.swift
//
//  Created by Alexander Cohen on 2026-12-12.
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
import KSCrashReportModel

/// The report a stitch is completing, and the sidecar it is called for.
///
/// The report can be from an earlier run, so nothing in this process's memory describes it.
public final class StitchContext {
    /// The sidecar's scope, or `.final` for the last pass, which has no sidecar.
    public let scope: SidecarScope

    /// This monitor's sidecar for the report in this scope. nil in the final pass.
    public let sidecarURL: URL?

    /// The report's id, when it has one.
    public let reportID: Report.ID?

    /// The id of the run that wrote the report, when it has one.
    public let runID: RunSummary.ID?

    private let dictionary: [String: Any]
    private var decoded: Report?

    init(report dictionary: [String: Any], scope: SidecarScope, sidecarURL: URL?) {
        self.dictionary = dictionary
        self.scope = scope
        self.sidecarURL = sidecarURL
        let section = dictionary["report"] as? [String: Any]
        self.reportID = (section?["id"] as? String).flatMap(Report.ID.init)
        self.runID = (section?["run_id"] as? String).flatMap(RunSummary.ID.init)
    }

    /// The report as stitched so far.
    ///
    /// Throws when the report does not decode as a `Report`.
    public func report() throws -> Report {
        if let decoded {
            return decoded
        }
        guard JSONSerialization.isValidJSONObject(dictionary) else {
            throw EncodingError.invalidValue(
                dictionary, .init(codingPath: [], debugDescription: "The report cannot be written as JSON"))
        }
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        let report = try JSONDecoder.forReports().decode(Report.self, from: data)
        decoded = report
        return report
    }
}

/// What a stitch throws to ask for another try.
public enum StitchError: Error, Sendable {
    /// The stitch failed in a way a later try could get past, such as a sidecar that could not
    /// be opened, or one its writer may still be part way through. The report is not completed
    /// this time, and the last of the store's `maxStitchAttempts` tries delivers it without this
    /// monitor's data. In the final pass it is the same as having nothing to add.
    case tryAgain
}
