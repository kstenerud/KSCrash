//
//  StackFrame.swift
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

/// A single frame in a stack trace.
public struct StackFrame: Codable, Sendable, Equatable {
    /// Instruction pointer address. Optional so a frame that lacks one (e.g. a degenerate or
    /// older profile frame) does not fail decoding of the entire report.
    public var instructionAddr: UInt64?

    /// "exact" and "normalized" are ready for lookup. Subtract one byte from a nonzero
    /// "return" for lookup only. Leave absent and unknown kinds unchanged.
    public var instructionAddrKind: String?

    /// Base address of the containing binary image.
    public var objectAddr: UInt64?

    /// Name of the containing binary image.
    public var objectName: String?

    /// UUID of the containing binary image.
    public var objectUUID: String?

    /// Address of the symbol.
    public var symbolAddr: UInt64?

    /// Name of the symbol (function/method name).
    public var symbolName: String?

    public init(
        instructionAddr: UInt64? = nil,
        instructionAddrKind: String? = nil,
        objectAddr: UInt64? = nil,
        objectName: String? = nil,
        objectUUID: String? = nil,
        symbolAddr: UInt64? = nil,
        symbolName: String? = nil
    ) {
        self.instructionAddr = instructionAddr
        self.instructionAddrKind = instructionAddrKind
        self.objectAddr = objectAddr
        self.objectName = objectName
        self.objectUUID = objectUUID
        self.symbolAddr = symbolAddr
        self.symbolName = symbolName
    }

    enum CodingKeys: String, CodingKey {
        case instructionAddr = "instruction_addr"
        case instructionAddrKind = "instruction_addr_kind"
        case objectAddr = "object_addr"
        case objectName = "object_name"
        case objectUUID = "object_uuid"
        case symbolAddr = "symbol_addr"
        case symbolName = "symbol_name"
    }
}
