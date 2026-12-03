import Crypto
import Foundation

/// DAG-CBOR (DRISL), atproto's binary encoding of records, as far as reading a whole repo needs
/// (`RepoArchive`): records come as DAG-CBOR there, where every listing has them as JSON.
///
/// Values are in their JSON form both ways, as `listRecords` gives them, so a record reads the
/// same however it was fetched: a CID link (tag 42) is `{"$link": "<cid>"}` and a byte string
/// `{"$bytes": "<base64>"}`. Encoding writes the canonical form: the shortest heads, map keys
/// shorter first then bytewise, floats as 64 bits. Decoding takes only what DAG-CBOR allows
/// (definite lengths, text keys, no tag but 42, no simple value but false, true and null).
public enum DagCBOR {
    public struct Malformed: Error, CustomStringConvertible {
        public var description: String
    }

    // MARK: Encoding

    public static func encode(_ value: JSONValue) throws -> Data {
        var out: [UInt8] = []
        try write(value, to: &out, depth: 0)
        return Data(out)
    }

    private static let maxDepth = 64

    private static func write(_ value: JSONValue, to out: inout [UInt8], depth: Int) throws {
        guard depth < maxDepth else { throw Malformed(description: "nested too deeply") }
        switch value {
        case .null: out.append(0xF6)
        case .bool(let bool): out.append(bool ? 0xF5 : 0xF4)
        case .integer(let int):
            if int >= 0 { head(0, UInt64(int), to: &out) } else { head(1, UInt64(-(int + 1)), to: &out) }
        case .number(let double):
            guard double.isFinite else { throw Malformed(description: "a number that isn't finite") }
            out.append(0xFB)
            withUnsafeBytes(of: double.bitPattern.bigEndian) { out += $0 }
        case .string(let string):
            head(3, UInt64(string.utf8.count), to: &out)
            out += string.utf8
        case .array(let array):
            head(4, UInt64(array.count), to: &out)
            for element in array { try write(element, to: &out, depth: depth + 1) }
        case .object(let object):
            // One that isn't a CID or base64 is written as the map it is, so it reads back the same.
            if object.count == 1, let link = object["$link"]?.string, let cid = CID.bytes(link) {
                out += [0xD8, 0x2A]
                head(2, UInt64(cid.count + 1), to: &out)
                out.append(0x00)
                out += cid
            } else if object.count == 1, let bytes = object["$bytes"]?.string.flatMap(Base64.decode) {
                head(2, UInt64(bytes.count), to: &out)
                out += bytes
            } else {
                head(5, UInt64(object.count), to: &out)
                let keys = object.keys.map { Array($0.utf8) }.sorted {
                    $0.count != $1.count ? $0.count < $1.count : $0.lexicographicallyPrecedes($1)
                }
                for key in keys {
                    head(3, UInt64(key.count), to: &out)
                    out += key
                    try write(object[String(decoding: key, as: UTF8.self)]!, to: &out, depth: depth + 1)
                }
            }
        }
    }

    private static func head(_ major: UInt8, _ argument: UInt64, to out: inout [UInt8]) {
        let type = major << 5
        switch argument {
        case ..<24: out.append(type | UInt8(argument))
        case ..<0x100: out += [type | 24, UInt8(argument)]
        case ..<0x10000:
            out.append(type | 25)
            withUnsafeBytes(of: UInt16(argument).bigEndian) { out += $0 }
        case ..<0x1_0000_0000:
            out.append(type | 26)
            withUnsafeBytes(of: UInt32(argument).bigEndian) { out += $0 }
        default:
            out.append(type | 27)
            withUnsafeBytes(of: argument.bigEndian) { out += $0 }
        }
    }

    // MARK: Decoding

    /// One value, which must take up all of `data`.
    public static func decode(_ data: Data) throws -> JSONValue {
        try data.withUnsafeBytes { buffer in
            var reader = Reader(bytes: buffer.bindMemory(to: UInt8.self))
            let value = try reader.value(depth: 0)
            guard reader.index == reader.bytes.count else { throw Malformed(description: "bytes after the value") }
            return value
        }
    }

    private struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        mutating func byte() throws -> UInt8 {
            guard index < bytes.count else { throw Malformed(description: "it ends early") }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func take(_ count: UInt64) throws -> UnsafeBufferPointer<UInt8> {
            guard count <= UInt64(bytes.count - index) else { throw Malformed(description: "it ends early") }
            defer { index += Int(count) }
            return UnsafeBufferPointer(rebasing: bytes[index..<index + Int(count)])
        }

        mutating func argument(_ info: UInt8) throws -> UInt64 {
            switch info {
            case ..<24: return UInt64(info)
            case 24: return UInt64(try byte())
            case 25, 26, 27:
                var value: UInt64 = 0
                for _ in 0..<(1 << (info - 24)) { value = value << 8 | UInt64(try byte()) }
                return value
            default: throw Malformed(description: "an indefinite length or reserved head")
            }
        }

        mutating func value(depth: Int) throws -> JSONValue {
            guard depth < DagCBOR.maxDepth else { throw Malformed(description: "nested too deeply") }
            let initial = try byte()
            let major = initial >> 5
            let info = initial & 0x1F
            if major == 7 {
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                case 27:
                    let bits = try argument(27)
                    let double = Double(bitPattern: bits)
                    guard double.isFinite else { throw Malformed(description: "a number that isn't finite") }
                    return .number(double)
                default: throw Malformed(description: "a simple value or float DAG-CBOR doesn't allow")
                }
            }
            let argument = try argument(info)
            switch major {
            case 0:
                guard argument <= UInt64(Int64.max) else { throw Malformed(description: "an integer out of range") }
                return .integer(Int64(argument))
            case 1:
                guard argument <= UInt64(Int64.max) else { throw Malformed(description: "an integer out of range") }
                return .integer(-1 - Int64(argument))
            case 2:
                return .object(["$bytes": .string(Base64.encode(Data(try take(argument))))])
            case 3:
                return .string(try text(argument))
            case 4:
                guard argument <= UInt64(bytes.count - index) else { throw Malformed(description: "it ends early") }
                var array: [JSONValue] = []
                array.reserveCapacity(Int(argument))
                for _ in 0..<argument { array.append(try value(depth: depth + 1)) }
                return .array(array)
            case 5:
                guard argument <= UInt64(bytes.count - index) else { throw Malformed(description: "it ends early") }
                var object: [String: JSONValue] = [:]
                for _ in 0..<argument {
                    let keyHead = try byte()
                    guard keyHead >> 5 == 3 else { throw Malformed(description: "a map key that isn't text") }
                    let key = try text(try self.argument(keyHead & 0x1F))
                    guard object.updateValue(try value(depth: depth + 1), forKey: key) == nil else {
                        throw Malformed(description: "a map key twice")
                    }
                }
                return .object(object)
            case 6:
                guard argument == 42 else { throw Malformed(description: "a tag other than 42") }
                let contentHead = try byte()
                guard contentHead >> 5 == 2 else { throw Malformed(description: "a CID that isn't bytes") }
                let cid = try take(try self.argument(contentHead & 0x1F))
                guard cid.count > 1, cid[0] == 0x00 else { throw Malformed(description: "a malformed CID") }
                return .object(["$link": .string("b" + Base32.encode(cid.dropFirst()))])
            default:
                throw Malformed(description: "an unknown major type")
            }
        }

        mutating func text(_ count: UInt64) throws -> String {
            let raw = try take(count)
            guard let string = String(bytes: raw, encoding: .utf8) else {
                throw Malformed(description: "text that isn't UTF-8")
            }
            return string
        }
    }
}

extension CID {
    /// CIDv1, `dag-cbor` codec, sha2-256 multihash, base32: a record's CID, from its DAG-CBOR.
    public static func forRecord(_ cbor: Data) -> String {
        // version 1, codec dag-cbor (0x71), multihash sha2-256 (0x12) of length 32 (0x20)
        var bytes: [UInt8] = [0x01, 0x71, 0x12, 0x20]
        bytes.append(contentsOf: SHA256.hash(data: cbor))
        return "b" + Base32.encode(bytes)
    }

    /// A CID's binary form, from its base32 string (`b…`); `nil` for another form.
    static func bytes(_ cid: String) -> [UInt8]? {
        guard cid.hasPrefix("b"), let bytes = Base32.decode(String(cid.dropFirst())), bytes.count > 2 else {
            return nil
        }
        return bytes
    }
}
