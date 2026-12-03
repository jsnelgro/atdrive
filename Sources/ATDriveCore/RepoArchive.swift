import Foundation

/// A whole repo in a space, as `com.atproto.space.getRepo` sends it: a STAR archive
/// (`application/vnd.dasl.star`, https://dasl.ing/star.html) whose metadata is the repo's commit
/// and whose pairs are its records, `<collection>/<rkey>` → the record's DAG-CBOR, in path order.
/// As the reference reads it (`readRepoStar` in `packages/space`), with its limits.
///
/// ```
/// [ magic | len | meta ] [ 1 | len | key | len | value ] … [ 0 ]
/// ```
///
/// Reading checks the archive's form, not that it's complete: compare `setHash` with the commit
/// (`RepoSetHash.matches`), which only the whole repo matches. The commit itself is the host's
/// word, checked by the response's MAC when read with a space credential (`XRPCClient.send`).
public struct RepoArchive: Sendable {
    public struct Record: Sendable {
        public var collection: String
        public var rkey: String
        /// Computed from the record's bytes, not taken from the host.
        public var cid: String
        public var value: JSONValue
    }

    public var commit: RepoCommit
    /// In path order.
    public var records: [Record]

    /// The records' set hash, to compare with `commit.data`.
    public var setHash: RepoSetHash {
        var hash = RepoSetHash()
        for record in records { hash.add(collection: record.collection, rkey: record.rkey, cid: record.cid) }
        return hash
    }

    public struct Malformed: Error, CustomStringConvertible {
        public var description: String
    }

    static let magic: [UInt8] = [0x2A, 0x6C, 0x01, 0x00]
    static let type = "atproto-space-repo"
    static let version = 1
    static let maxMetaLength: UInt64 = 64 * 1024
    static let maxKeyLength: UInt64 = 4 * 1024
    /// A record's largest DAG-CBOR.
    static let maxValueLength: UInt64 = 1024 * 1024

    public init(commit: RepoCommit, records: [Record]) {
        self.commit = commit
        self.records = records
    }

    /// Reads an archive.
    public init(reading data: Data) throws {
        var reader = Reader(bytes: [UInt8](data))
        guard try reader.take(Self.magic.count) == Self.magic else {
            throw Malformed(description: "not a STAR archive")
        }
        commit = try Self.commit(fromMeta: try reader.frame(max: Self.maxMetaLength))
        records = []
        var previous: [UInt8]?
        while true {
            let control = try reader.byte()
            if control == 0x00 { break }
            guard control == 0x01 else { throw Malformed(description: "an unknown control byte \(control)") }
            let key = try reader.frame(max: Self.maxKeyLength)
            let value = try reader.frame(max: Self.maxValueLength)
            if let previous, !previous.lexicographicallyPrecedes(key) {
                throw Malformed(description: "records out of order")
            }
            previous = key
            guard let path = String(bytes: key, encoding: .utf8) else {
                throw Malformed(description: "a key that isn't UTF-8")
            }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw Malformed(description: "a record path that isn't <collection>/<rkey>: \(path)")
            }
            let cbor = Data(value)
            let record: JSONValue
            do { record = try DagCBOR.decode(cbor) } catch { throw Malformed(description: "\(path): \(error)") }
            guard case .object = record else { throw Malformed(description: "\(path) isn't a record") }
            records.append(
                Record(collection: String(parts[0]), rkey: String(parts[1]), cid: CID.forRecord(cbor), value: record))
        }
        guard reader.index == reader.bytes.count else { throw Malformed(description: "bytes after the end") }
    }

    /// Only the commit, read from the metadata at the start of an archive.
    public static func commit(of data: Data) throws -> RepoCommit {
        var reader = Reader(bytes: [UInt8](data.prefix(magic.count + 10 + Int(maxMetaLength))))
        guard try reader.take(magic.count) == magic else { throw Malformed(description: "not a STAR archive") }
        return try commit(fromMeta: try reader.frame(max: maxMetaLength))
    }

    /// The commit the metadata holds. The metadata must be in canonical form, as the reference
    /// requires: it's checked by writing it again.
    private static func commit(fromMeta bytes: [UInt8]) throws -> RepoCommit {
        let meta: JSONValue
        do { meta = try DagCBOR.decode(Data(bytes)) } catch { throw Malformed(description: "its metadata: \(error)") }
        guard (try? DagCBOR.encode(meta)) == Data(bytes) else {
            throw Malformed(description: "its metadata isn't canonical DAG-CBOR")
        }
        guard meta["$type"]?.string == type else { throw Malformed(description: "it isn't a repo") }
        guard case .integer(let ver)? = meta["ver"], ver == version else {
            throw Malformed(description: "an unknown commit version")
        }
        guard let rev = meta["rev"]?.string, let repo = meta["repo"]?.string, let space = meta["space"]?.string,
            let text = meta["data"]?["$bytes"]?.string, let data = Base64.decode(text)
        else { throw Malformed(description: "its commit is incomplete") }
        return RepoCommit(rev: rev, data: data, ver: Int(ver), repo: repo, space: space)
    }

    /// The archive, as a host writes it. Records are sorted by path.
    public func written() throws -> Data {
        var meta: [String: JSONValue] = [
            "$type": .string(Self.type), "ver": .integer(Int64(commit.ver ?? Self.version)), "rev": .string(commit.rev),
            "data": .object(["$bytes": .string(Base64.encode(commit.data))]),
        ]
        meta["repo"] = commit.repo.map(JSONValue.string)
        meta["space"] = commit.space.map(JSONValue.string)
        var out = Self.magic
        Self.frame([UInt8](try DagCBOR.encode(.object(meta))), to: &out)
        let pairs = try records.map {
            (Array("\($0.collection)/\($0.rkey)".utf8), [UInt8](try DagCBOR.encode($0.value)))
        }
        for (key, value) in pairs.sorted(by: { $0.0.lexicographicallyPrecedes($1.0) }) {
            out.append(0x01)
            Self.frame(key, to: &out)
            Self.frame(value, to: &out)
        }
        out.append(0x00)
        return Data(out)
    }

    private static func frame(_ bytes: [UInt8], to out: inout [UInt8]) {
        var length = UInt64(bytes.count)
        while length >= 0x80 {
            out.append(UInt8(length & 0x7F) | 0x80)
            length >>= 7
        }
        out.append(UInt8(length))
        out += bytes
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        mutating func byte() throws -> UInt8 {
            guard index < bytes.count else { throw Malformed(description: "it ends early") }
            defer { index += 1 }
            return bytes[index]
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count <= bytes.count - index else { throw Malformed(description: "it ends early") }
            defer { index += count }
            return Array(bytes[index..<index + count])
        }

        /// A length (an unsigned varint in its shortest form, at most 9 bytes), then that many bytes.
        mutating func frame(max: UInt64) throws -> [UInt8] {
            var length: UInt64 = 0
            var done = false
            for position in 0..<9 {
                let byte = try byte()
                length |= UInt64(byte & 0x7F) << (7 * UInt64(position))
                if byte < 0x80 {
                    guard byte != 0 || position == 0 else { throw Malformed(description: "a padded length") }
                    done = true
                    break
                }
            }
            guard done else { throw Malformed(description: "a length too long") }
            guard length <= max else { throw Malformed(description: "a frame of \(length) bytes, over \(max)") }
            return try take(Int(length))
        }
    }
}
