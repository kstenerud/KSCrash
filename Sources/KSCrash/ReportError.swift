//
//  ReportError.swift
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

/// A report could not be written.
public enum ReportError: Error, Equatable {
    /// KSCrash is not installed, or is installed in a mode that captures nothing of this
    /// process.
    case notInstalled

    /// The writer's id is empty or is the id of a built-in monitor, or the error type is empty.
    case invalidArgument

    /// KSCrash refused to capture a report right now: its report pipeline was already
    /// handling as many events as it can at once.
    case refused

    /// The capture produced no report the model could read.
    case notCaptured

    /// The completed report no longer carries the id or the writer's id it was given.
    case identityChanged

    /// The completed report could not be encoded or stored, or is larger than the store reads
    /// back.
    case notStored
}
