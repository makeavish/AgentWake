import Foundation

/// A JSON document that can be edited and written back without disturbing what
/// it does not touch: object keys keep their order and numbers keep their exact
/// text. Used for config files that belong to the user.
public indirect enum OrderedJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    /// The number exactly as written in the source.
    case number(String)
    case string(String)
    case array([OrderedJSON])
    case object([Member])

    public struct Member: Equatable, Sendable {
        public var key: String
        public var value: OrderedJSON

        public init(_ key: String, _ value: OrderedJSON) {
            self.key = key
            self.value = value
        }
    }

    public enum ParseError: Error, Equatable {
        case invalid(offset: Int)
    }

    // MARK: - Reading

    public subscript(key: String) -> OrderedJSON? {
        get {
            guard case .object(let members) = self else {
                return nil
            }
            return members.first { $0.key == key }?.value
        }
        set {
            guard case .object(var members) = self else {
                return
            }
            if let index = members.firstIndex(where: { $0.key == key }) {
                if let newValue {
                    members[index].value = newValue
                } else {
                    members.remove(at: index)
                }
            } else if let newValue {
                members.append(Member(key, newValue))
            }
            self = .object(members)
        }
    }

    public var members: [Member]? {
        if case .object(let members) = self {
            return members
        }
        return nil
    }

    public var elements: [OrderedJSON]? {
        if case .array(let elements) = self {
            return elements
        }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self {
            return value
        }
        return nil
    }

    // MARK: - Parsing

    public static func parse(_ data: Data) throws -> OrderedJSON {
        var parser = Parser(bytes: Array(data))
        parser.skipByteOrderMark()
        parser.skipWhitespace()
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        guard parser.isAtEnd else {
            throw ParseError.invalid(offset: parser.position)
        }
        return value
    }

    // MARK: - Writing

    /// Two-space indented JSON, the layout `JSON.stringify(value, null, 2)` produces.
    public func serialized(trailingNewline: Bool = true) -> Data {
        var output = ""
        write(into: &output, indent: 0)
        if trailingNewline {
            output.append("\n")
        }
        return Data(output.utf8)
    }

    private func write(into output: inout String, indent: Int) {
        switch self {
        case .null:
            output.append("null")
        case .bool(let value):
            output.append(value ? "true" : "false")
        case .number(let text):
            output.append(text)
        case .string(let value):
            Self.writeString(value, into: &output)
        case .array(let elements):
            guard !elements.isEmpty else {
                output.append("[]")
                return
            }
            output.append("[\n")
            for (index, element) in elements.enumerated() {
                output.append(String(repeating: "  ", count: indent + 1))
                element.write(into: &output, indent: indent + 1)
                output.append(index == elements.count - 1 ? "\n" : ",\n")
            }
            output.append(String(repeating: "  ", count: indent))
            output.append("]")
        case .object(let members):
            guard !members.isEmpty else {
                output.append("{}")
                return
            }
            output.append("{\n")
            for (index, member) in members.enumerated() {
                output.append(String(repeating: "  ", count: indent + 1))
                Self.writeString(member.key, into: &output)
                output.append(": ")
                member.value.write(into: &output, indent: indent + 1)
                output.append(index == members.count - 1 ? "\n" : ",\n")
            }
            output.append(String(repeating: "  ", count: indent))
            output.append("}")
        }
    }

    private static func writeString(_ value: String, into output: inout String) {
        output.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                output.append("\\\"")
            case "\\":
                output.append("\\\\")
            case "\n":
                output.append("\\n")
            case "\r":
                output.append("\\r")
            case "\t":
                output.append("\\t")
            case "\u{08}":
                output.append("\\b")
            case "\u{0C}":
                output.append("\\f")
            default:
                if scalar.value < 0x20 {
                    output.append(String(format: "\\u%04x", scalar.value))
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output.append("\"")
    }

    private struct Parser {
        let bytes: [UInt8]
        var position = 0

        var isAtEnd: Bool {
            position >= bytes.count
        }

        mutating func skipByteOrderMark() {
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                position = 3
            }
        }

        mutating func skipWhitespace() {
            while position < bytes.count {
                switch bytes[position] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    position += 1
                default:
                    return
                }
            }
        }

        mutating func parseValue(depth: Int) throws -> OrderedJSON {
            guard depth < 512, position < bytes.count else {
                throw ParseError.invalid(offset: position)
            }

            switch bytes[position] {
            case UInt8(ascii: "{"):
                return try parseObject(depth: depth)
            case UInt8(ascii: "["):
                return try parseArray(depth: depth)
            case UInt8(ascii: "\""):
                return .string(try parseString())
            case UInt8(ascii: "t"):
                try expect("true")
                return .bool(true)
            case UInt8(ascii: "f"):
                try expect("false")
                return .bool(false)
            case UInt8(ascii: "n"):
                try expect("null")
                return .null
            default:
                return .number(try parseNumber())
            }
        }

        private mutating func expect(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard position + expected.count <= bytes.count,
                  Array(bytes[position..<position + expected.count]) == expected else {
                throw ParseError.invalid(offset: position)
            }
            position += expected.count
        }

        private mutating func parseObject(depth: Int) throws -> OrderedJSON {
            position += 1
            var members: [Member] = []
            skipWhitespace()
            if position < bytes.count, bytes[position] == UInt8(ascii: "}") {
                position += 1
                return .object(members)
            }

            while true {
                skipWhitespace()
                guard position < bytes.count, bytes[position] == UInt8(ascii: "\"") else {
                    throw ParseError.invalid(offset: position)
                }
                let key = try parseString()
                skipWhitespace()
                guard position < bytes.count, bytes[position] == UInt8(ascii: ":") else {
                    throw ParseError.invalid(offset: position)
                }
                position += 1
                skipWhitespace()
                let value = try parseValue(depth: depth + 1)
                members.append(Member(key, value))
                skipWhitespace()
                guard position < bytes.count else {
                    throw ParseError.invalid(offset: position)
                }
                if bytes[position] == UInt8(ascii: ",") {
                    position += 1
                    continue
                }
                if bytes[position] == UInt8(ascii: "}") {
                    position += 1
                    return .object(members)
                }
                throw ParseError.invalid(offset: position)
            }
        }

        private mutating func parseArray(depth: Int) throws -> OrderedJSON {
            position += 1
            var elements: [OrderedJSON] = []
            skipWhitespace()
            if position < bytes.count, bytes[position] == UInt8(ascii: "]") {
                position += 1
                return .array(elements)
            }

            while true {
                skipWhitespace()
                elements.append(try parseValue(depth: depth + 1))
                skipWhitespace()
                guard position < bytes.count else {
                    throw ParseError.invalid(offset: position)
                }
                if bytes[position] == UInt8(ascii: ",") {
                    position += 1
                    continue
                }
                if bytes[position] == UInt8(ascii: "]") {
                    position += 1
                    return .array(elements)
                }
                throw ParseError.invalid(offset: position)
            }
        }

        private mutating func parseNumber() throws -> String {
            let start = position
            while position < bytes.count {
                switch bytes[position] {
                case UInt8(ascii: "0")...UInt8(ascii: "9"),
                     UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "."),
                     UInt8(ascii: "e"), UInt8(ascii: "E"):
                    position += 1
                default:
                    let text = String(decoding: bytes[start..<position], as: UTF8.self)
                    return try validatedNumber(text, at: start)
                }
            }
            return try validatedNumber(String(decoding: bytes[start..<position], as: UTF8.self), at: start)
        }

        private func validatedNumber(_ text: String, at offset: Int) throws -> String {
            guard !text.isEmpty,
                  text.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else {
                throw ParseError.invalid(offset: offset)
            }
            return text
        }

        private mutating func parseString() throws -> String {
            position += 1
            var scalars = String.UnicodeScalarView()
            var raw: [UInt8] = []

            func flush(_ raw: inout [UInt8], into scalars: inout String.UnicodeScalarView) throws {
                guard !raw.isEmpty else {
                    return
                }
                guard let chunk = String(bytes: raw, encoding: .utf8) else {
                    throw ParseError.invalid(offset: position)
                }
                scalars.append(contentsOf: chunk.unicodeScalars)
                raw.removeAll(keepingCapacity: true)
            }

            while position < bytes.count {
                let byte = bytes[position]
                if byte == UInt8(ascii: "\"") {
                    try flush(&raw, into: &scalars)
                    position += 1
                    return String(scalars)
                }
                if byte < 0x20 {
                    throw ParseError.invalid(offset: position)
                }
                if byte != UInt8(ascii: "\\") {
                    raw.append(byte)
                    position += 1
                    continue
                }

                try flush(&raw, into: &scalars)
                position += 1
                guard position < bytes.count else {
                    throw ParseError.invalid(offset: position)
                }
                let escape = bytes[position]
                position += 1
                switch escape {
                case UInt8(ascii: "\""):
                    scalars.append("\"")
                case UInt8(ascii: "\\"):
                    scalars.append("\\")
                case UInt8(ascii: "/"):
                    scalars.append("/")
                case UInt8(ascii: "b"):
                    scalars.append("\u{08}")
                case UInt8(ascii: "f"):
                    scalars.append("\u{0C}")
                case UInt8(ascii: "n"):
                    scalars.append("\n")
                case UInt8(ascii: "r"):
                    scalars.append("\r")
                case UInt8(ascii: "t"):
                    scalars.append("\t")
                case UInt8(ascii: "u"):
                    var unit = try parseHexUnit()
                    if (0xD800...0xDBFF).contains(unit) {
                        guard position + 1 < bytes.count,
                              bytes[position] == UInt8(ascii: "\\"),
                              bytes[position + 1] == UInt8(ascii: "u") else {
                            throw ParseError.invalid(offset: position)
                        }
                        position += 2
                        let low = try parseHexUnit()
                        guard (0xDC00...0xDFFF).contains(low) else {
                            throw ParseError.invalid(offset: position)
                        }
                        unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                    }
                    guard let scalar = Unicode.Scalar(unit) else {
                        throw ParseError.invalid(offset: position)
                    }
                    scalars.append(scalar)
                default:
                    throw ParseError.invalid(offset: position)
                }
            }
            throw ParseError.invalid(offset: position)
        }

        private mutating func parseHexUnit() throws -> UInt32 {
            guard position + 4 <= bytes.count,
                  let unit = UInt32(String(decoding: bytes[position..<position + 4], as: UTF8.self), radix: 16) else {
                throw ParseError.invalid(offset: position)
            }
            position += 4
            return unit
        }
    }
}
