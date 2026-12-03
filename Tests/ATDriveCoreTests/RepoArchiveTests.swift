import Foundation
import Testing

@testable import ATDriveCore

/// DAG-CBOR and the whole-repo archive `getRepo` sends (`DagCBOR`, `RepoArchive`).
@Suite struct RepoArchiveTests {
    func bytes(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    @Test func writesTheCanonicalForm() throws {
        // Keys shorter first, then bytewise; the shortest heads.
        let value: JSONValue = .object([
            "aa": .array([.bool(true), .null, .integer(-1), .string("x")]), "b": .integer(1),
            "c": .integer(500),
        ])
        #expect(
            try DagCBOR.encode(value) == bytes("a3" + "6162" + "01" + "6163" + "1901f4" + "626161" + "84f5f6206178"))
        #expect(try DagCBOR.decode(DagCBOR.encode(value)) == value)
    }

    @Test func linksAndBytesAreTheirJSONForms() throws {
        let cid = CID.forRecord(Data([0xA0]))
        let value: JSONValue = .object([
            "ref": .object(["$link": .string(cid)]), "raw": .object(["$bytes": .string("AQID")]),
        ])
        let encoded = try DagCBOR.encode(value)
        #expect(encoded.starts(with: bytes("a2" + "63726177" + "43010203" + "63726566" + "d82a" + "5825" + "00")))
        #expect(try DagCBOR.decode(encoded) == value)
    }

    @Test func aRecordsCIDIsOfItsDAGCBOR() {
        // The empty map's, as every implementation has it.
        #expect(CID.forRecord(Data([0xA0])) == "bafyreigbtj4x7ip5legnfznufuopl4sg4knzc2cof6duas4b3q2fy6swua")
    }

    @Test func refusesWhatDAGCBORDoesnt() {
        for hex in [
            "a2616101616101",  // a key twice
            "a1016101",  // a key that isn't text
            "9f01ff",  // an indefinite length
            "c102",  // a tag other than 42
            "f7",  // undefined
            "f93c00",  // a 16-bit float
            "6261",  // ends early
            "0101",  // bytes after the value
            "62c328",  // text that isn't UTF-8
        ] {
            #expect(throws: DagCBOR.Malformed.self, "\(hex)") { try DagCBOR.decode(bytes(hex)) }
        }
    }

    func archive() -> RepoArchive {
        var hash = RepoSetHash()
        let records = [
            ("app.atdrive.node", "3aaaaaaaaaaa2", JSONValue.object(["name": .string("a"), "size": .integer(3)])),
            ("app.atdrive.settings", "self", JSONValue.object(["sealed": .object(["$bytes": .string("AAEC")])])),
        ].map { collection, rkey, value in
            let cid = CID.forRecord(try! DagCBOR.encode(value))
            hash.add(collection: collection, rkey: rkey, cid: cid)
            return RepoArchive.Record(collection: collection, rkey: rkey, cid: cid, value: value)
        }
        let commit = RepoCommit(
            rev: "3aaaaaaaaaaa9", data: hash.setHash.digest, ver: 1, repo: "did:plc:owner",
            space: "at:space/did:plc:owner/app.atdrive.drive/home")
        return RepoArchive(commit: commit, records: records)
    }

    @Test func readsWhatItWrites() throws {
        let written = try archive().written()
        #expect(written.starts(with: [0x2A, 0x6C, 0x01, 0x00]))
        #expect(written.last == 0x00)
        let read = try RepoArchive(reading: written)
        #expect(read.commit == archive().commit)
        #expect(read.records.map(\.cid) == archive().records.map(\.cid))
        #expect(read.records.map(\.value) == archive().records.map(\.value))
        #expect(read.setHash.matches(commitData: read.commit.data))
        #expect(try RepoArchive.commit(of: written) == read.commit)
    }

    @Test func refusesABrokenArchive() throws {
        let written = [UInt8](try archive().written())
        // The metadata's length is a varint of two bytes here (128 to 16383).
        #expect(written[4] >= 0x80 && written[5] < 0x80)
        let firstPair = 6 + Int(written[4] & 0x7F) + Int(written[5]) << 7
        var cases: [(String, [UInt8])] = [
            ("not STAR", [0x2A, 0x6C, 0x02, 0x00] + written[4...]),
            ("cut short", Array(written.dropLast())),
            ("trailing bytes", written + [0x00]),
            ("an unknown control byte", Array(written[..<firstPair]) + [0x02] + written[(firstPair + 1)...]),
            // The length of the first key, padded with a zero byte.
            (
                "a padded length",
                Array(written[...firstPair]) + [written[firstPair + 1] | 0x80, 0x00] + written[(firstPair + 2)...]
            ),
        ]
        // The same records in the wrong order.
        var reordered = Array(written[..<firstPair])
        var pairs: [[UInt8]] = []
        var index = firstPair
        while written[index] == 0x01 {
            let keyLength = Int(written[index + 1])
            let valueStart = index + 2 + keyLength
            let valueLength = Int(written[valueStart])
            let end = valueStart + 1 + valueLength
            pairs.append(Array(written[index..<end]))
            index = end
        }
        reordered += pairs.reversed().flatMap { $0 } + [0x00]
        cases.append(("out of order", reordered))
        for (name, data) in cases {
            #expect(throws: RepoArchive.Malformed.self, "\(name)") { try RepoArchive(reading: Data(data)) }
        }
    }

    @Test func refusesMetadataThatIsntCanonicalOrIsntARepo() throws {
        func archive(meta: [UInt8]) -> Data {
            Data([0x2A, 0x6C, 0x01, 0x00, UInt8(meta.count)] + meta + [0x00])
        }
        let commit: [String: JSONValue] = [
            "$type": .string("atproto-space-repo"), "ver": .integer(1), "rev": .string("3aaaaaaaaaaa9"),
            "repo": .string("did:plc:owner"), "space": .string("at:space/did:plc:owner/t/k"),
            "data": .object(["$bytes": .string("AAAA")]),
        ]
        let good = [UInt8](try DagCBOR.encode(.object(commit)))
        #expect(try RepoArchive(reading: archive(meta: good)).records.isEmpty)

        var other = commit
        other["$type"] = .string("atproto-space-meta")
        #expect(throws: RepoArchive.Malformed.self) {
            try RepoArchive(reading: archive(meta: [UInt8](try DagCBOR.encode(.object(other)))))
        }
        other = commit
        other["ver"] = .integer(2)
        #expect(throws: RepoArchive.Malformed.self) {
            try RepoArchive(reading: archive(meta: [UInt8](try DagCBOR.encode(.object(other)))))
        }
        // A one-byte integer written in two bytes.
        let padded = [UInt8](
            Data(good).replacing([0x63, 0x76, 0x65, 0x72, 0x01], with: [0x63, 0x76, 0x65, 0x72, 0x18, 0x01]))
        #expect(padded != good)
        #expect(throws: RepoArchive.Malformed.self) { try RepoArchive(reading: archive(meta: padded)) }
    }
}
