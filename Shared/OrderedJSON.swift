import Foundation

/// JSON that comes back out the way it went in.
///
/// `JSONSerialization` forgets the order of an object's keys and how its numbers
/// and strings were written. That is fine for a wire format and not for editing
/// somebody's hand-kept settings file, where adding one hook would shuffle
/// everything else. This keeps key order, and keeps numbers and strings as the
/// exact text they were.
///
/// It does not keep whitespace: a changed file is re-indented with the indent it
/// already used.
enum OrderedJSON: Equatable {
    struct Member: Equatable {
        /// Source text, quotes included — see `string`.
        let rawKey: String
        var value: OrderedJSON
        var key: String { OrderedJSON.decode(rawKey) ?? rawKey }
    }

    case object([Member])
    case array([OrderedJSON])
    /// Source text, quotes included, so an escape is never rewritten.
    case string(raw: String)
    /// A number, `true`, `false` or `null`, as written.
    case literal(String)

    struct ParseError: Error, Equatable {
        let message: String
    }

    // MARK: Building and reading

    static func text(_ value: String) -> OrderedJSON { .string(raw: encode(value)) }

    static func member(_ key: String, _ value: OrderedJSON) -> Member {
        Member(rawKey: encode(key), value: value)
    }

    var textValue: String? {
        guard case .string(let raw) = self else { return nil }
        return Self.decode(raw)
    }

    var members: [Member]? {
        guard case .object(let members) = self else { return nil }
        return members
    }

    var elements: [OrderedJSON]? {
        guard case .array(let elements) = self else { return nil }
        return elements
    }

    /// Reads, replaces or (with `nil`) removes a key. A new key goes last.
    ///
    /// The **last** of a duplicated key, because that is the one JSON parsers
    /// use and therefore the one the tool is acting on.
    subscript(key: String) -> OrderedJSON? {
        get { members?.last { $0.key == key }?.value }
        set {
            guard case .object(var members) = self else { return }
            let index = members.lastIndex { $0.key == key }
            switch (index, newValue) {
            case (let index?, let value?): members[index].value = value
            case (let index?, nil): members.remove(at: index)
            case (nil, let value?): members.append(Self.member(key, value))
            case (nil, nil): break
            }
            self = .object(members)
        }
    }

    private static func encode(_ value: String) -> String {
        // Encoding a String cannot fail; the fallback satisfies the signature.
        guard let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ raw: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) as? String
    }

    // MARK: Writing

    func serialized(indent: String) -> String {
        var output = ""
        write(to: &output, indent: indent, depth: 0)
        return output
    }

    private func write(to output: inout String, indent: String, depth: Int) {
        func newline(_ depth: Int) { output += "\n" + String(repeating: indent, count: depth) }
        switch self {
        case .string(let raw), .literal(let raw):
            output += raw
        case .array(let elements):
            guard !elements.isEmpty else { output += "[]"; return }
            output += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { output += "," }
                newline(depth + 1)
                element.write(to: &output, indent: indent, depth: depth + 1)
            }
            newline(depth)
            output += "]"
        case .object(let members):
            guard !members.isEmpty else { output += "{}"; return }
            output += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { output += "," }
                newline(depth + 1)
                output += member.rawKey + ": "
                member.value.write(to: &output, indent: indent, depth: depth + 1)
            }
            newline(depth)
            output += "}"
        }
    }

    /// The indent of the first indented line; two spaces if there is none.
    static func indent(of text: String) -> String {
        for line in text.split(separator: "\n") {
            let leading = line.prefix { $0 == " " || $0 == "\t" }
            if !leading.isEmpty, leading.count < line.count { return String(leading) }
        }
        return "  "
    }

    // MARK: Parsing

    /// Strict JSON. Comments and trailing commas are refused rather than
    /// tolerated, because they could not be written back.
    static func parse(_ text: String) throws -> OrderedJSON {
        var parser = Parser(bytes: Array(text.utf8))
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else { throw parser.error("unexpected text after the end") }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        func error(_ what: String) -> ParseError {
            let line = bytes.prefix(index).filter { $0 == UInt8(ascii: "\n") }.count + 1
            return ParseError(message: "not valid JSON: \(what) on line \(line)")
        }

        mutating func skipWhitespace() {
            while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                index += 1
            }
        }

        /// Consumes `byte` if it is next.
        mutating func take(_ byte: UInt8) -> Bool {
            skipWhitespace()
            guard current == byte else { return false }
            index += 1
            return true
        }

        mutating func parseValue(depth: Int) throws -> OrderedJSON {
            guard depth < 200 else { throw error("nesting too deep") }
            skipWhitespace()
            switch current {
            case UInt8(ascii: "{"):
                index += 1
                var members: [Member] = []
                if take(UInt8(ascii: "}")) { return .object(members) }
                repeat {
                    skipWhitespace()
                    let key = try parseString()
                    guard take(UInt8(ascii: ":")) else { throw error("expected ':'") }
                    members.append(Member(rawKey: key, value: try parseValue(depth: depth + 1)))
                } while take(UInt8(ascii: ","))
                guard take(UInt8(ascii: "}")) else { throw error("expected ',' or '}'") }
                return .object(members)
            case UInt8(ascii: "["):
                index += 1
                var elements: [OrderedJSON] = []
                if take(UInt8(ascii: "]")) { return .array(elements) }
                repeat {
                    elements.append(try parseValue(depth: depth + 1))
                } while take(UInt8(ascii: ","))
                guard take(UInt8(ascii: "]")) else { throw error("expected ',' or ']'") }
                return .array(elements)
            case UInt8(ascii: "\""):
                return .string(raw: try parseString())
            default:
                return .literal(try parseScalar { fragment in
                    !(fragment is String)
                })
            }
        }

        mutating func parseString() throws -> String {
            guard current == UInt8(ascii: "\"") else { throw error("expected a string") }
            let start = index
            index += 1
            while let byte = current, byte != UInt8(ascii: "\"") {
                index += byte == UInt8(ascii: "\\") ? 2 : 1
            }
            guard index < bytes.count else { throw error("unterminated string") }
            index += 1
            return try validated(start) { $0 is String }
        }

        mutating func parseScalar(_ accept: (Any) -> Bool) throws -> String {
            let start = index
            let delimiters = Set(",]}:\"{[ \t\r\n".utf8)
            while let byte = current, !delimiters.contains(byte) { index += 1 }
            guard index > start else { throw error("expected a value") }
            return try validated(start, accept)
        }

        /// Foundation is the judge of whether one token is well formed, so the
        /// grammar of numbers and escapes is not written out a second time here.
        func validated(_ start: Int, _ accept: (Any) -> Bool) throws -> String {
            let token = Data(bytes[start..<index])
            guard let value = try? JSONSerialization.jsonObject(with: token, options: .fragmentsAllowed),
                  accept(value)
            else { throw error("unexpected text") }
            return String(decoding: token, as: UTF8.self)
        }
    }
}
