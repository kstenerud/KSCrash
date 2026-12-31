//
//  ReportJSONCodingTests.swift
//
//  Created by Alexander Cohen on 2026-12-07.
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
import XCTest

@testable import KSCrashReportModel

final class ReportJSONCodingTests: XCTestCase {
    private struct Stamped: Codable, Equatable {
        let at: Date
    }

    func testADateIsWrittenAsSecondsSince1970() throws {
        let data = try JSONEncoder.forReports().encode(Stamped(at: Date(timeIntervalSince1970: 1.5)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["at"] as? Double, 1.5)
    }

    func testMetadataAndTheReportCodersReadTheSameDate() throws {
        let stamped = Stamped(at: Date(timeIntervalSince1970: 1_700_000_000.25))
        let data = try JSONEncoder.forReports().encode(stamped)
        XCTAssertEqual(try JSONDecoder.forReports().decode(Stamped.self, from: data), stamped)
        XCTAssertEqual(try Metadata.from(stamped).decoded(as: Stamped.self), stamped)
        XCTAssertEqual(
            try JSONDecoder.forReports().decode(Metadata.self, from: data).decoded(as: Stamped.self), stamped)
    }
}
