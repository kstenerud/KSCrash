//
//  ReportCapture.swift
//
//  Created by Alexander Cohen on 2026-11-30.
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

import KSCrashRecording

/// What KSCrash captures to build a report before its writer completes it.
public enum ReportCapture: Sendable, Equatable {
    /// A snapshot of this process: its state and the system's, as KSCrash records them for any
    /// report, with the app's report callbacks run. For a report about this process now.
    ///
    /// `omitting` names the parts the writer has no use for. They are never captured, so the
    /// report the writer receives does not hold them.
    case snapshot(omitting: ReportOmissions = [])

    /// Nothing beyond the report's own identity. For a report about something else, such as
    /// another process or an earlier run, whose writer supplies everything it describes.
    case identity
}
