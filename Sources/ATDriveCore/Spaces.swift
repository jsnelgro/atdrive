import Foundation

/// Typed wrappers for the parts of atproto spaces (`com.atproto.space.*`) ATDrive uses.
/// The spaces API changed weekly in the alpha (it's in public beta since Dec 2026); keep every
/// call to it in this file.
extension XRPCClient {
    /// A space's address as ATDrive writes it: `at://<authority-did>/space/<space-type>/<space-key>`,
    /// the spaces alpha's first form. It's in what ATDrive stores (mounts, invites, links, this
    /// device's trust, sync state) and in what it seals: an encrypted record's associated data and
    /// a wrapped keyring's info hold it (docs/FORMAT.md). So it stays ATDrive's form, and the
    /// calls in this file send the PDS's (`wire`) and read spaces back as this (`local`).
    public static func spaceURI(authority: String, type: String, key: String) -> String {
        "at://\(authority)/space/\(type)/\(key)"
    }

    /// A space's address as the PDS takes and gives it, since Nov 2026:
    /// `at:space/<authority-did>/<space-type>/<space-key>`. Space parameters have to be in this
    /// form (`Invalid space-ref` otherwise).
    public static func wireSpaceURI(authority: String, type: String, key: String) -> String {
        "\(wirePrefix)\(authority)/\(type)/\(key)"
    }

    static let wirePrefix = "at:space/"

    /// The parts of a space's address, in either form (`spaceURI`, `wireSpaceURI`); `nil` if it
    /// isn't one.
    public static func spaceParts(_ uri: String) -> (authority: String, type: String, key: String)? {
        let parts: [Substring]
        if uri.hasPrefix(wirePrefix) {
            parts = uri.dropFirst(wirePrefix.count).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
        } else if uri.hasPrefix("at://") {
            let all = uri.dropFirst(5).split(separator: "/", omittingEmptySubsequences: false)
            guard all.count == 4, all[1] == "space" else { return nil }
            parts = [all[0], all[2], all[3]]
        } else {
            return nil
        }
        guard parts[0].hasPrefix("did:"), !parts[1].isEmpty, !parts[2].isEmpty,
            parts[0].utf8.allSatisfy({ isAddressByte($0) || $0 == UInt8(ascii: "%") }),
            parts[1].utf8.allSatisfy(isAddressByte), parts[2].utf8.allSatisfy(isAddressByte)
        else { return nil }
        return (String(parts[0]), String(parts[1]), String(parts[2]))
    }

    /// What a DID, an NSID and a record key are made of (`A-Z a-z 0-9 . - _ : ~`; a DID can
    /// also have `%`). Nothing else is taken in a space's address: in particular no zero byte,
    /// which ends each part of sealing's associated data and key wrapping's `info`, and nothing
    /// a link could smuggle in percent-encoded.
    private static func isAddressByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"),
            UInt8(ascii: ":"), UInt8(ascii: "~"):
            true
        default: false
        }
    }

    /// A space's address in the PDS's form, for a parameter. Anything that isn't one is sent
    /// as it is (for the PDS to refuse).
    public static func wire(_ space: String) -> String {
        guard let parts = spaceParts(space) else { return space }
        return wireSpaceURI(authority: parts.authority, type: parts.type, key: parts.key)
    }

    /// A space's address in ATDrive's form (`spaceURI`), from either form: what the PDS gives
    /// back, or a link or setting written in its form.
    public static func local(_ space: String) -> String {
        guard let parts = spaceParts(space) else { return space }
        return spaceURI(authority: parts.authority, type: parts.type, key: parts.key)
    }

    /// Creates a space only the authenticated account can read or write.
    @discardableResult
    public func createPersonalSpace(type: String, key: String) async throws -> String {
        try await createSpace(type: type, key: key, policy: .personal)
    }

    /// Creates a space with the authenticated account as its authority. Fails with
    /// `SpaceAlreadyExists` if it exists. Returns its URI.
    @discardableResult
    public func createSpace(type: String, key: String, policy: SpacePolicy) async throws -> String {
        struct Input: Encodable {
            var spaceType: String
            var skey: String
            var policy: SpacePolicy
        }
        struct Output: Decodable { var space: String }
        let created = try await procedure(
            "com.atproto.space.createSpace", Input(spaceType: type, skey: key, policy: policy), as: Output.self)
        return Self.local(created.space)
    }

    /// A space's policy. Only its authority can read it.
    public func getSpacePolicy(_ space: String) async throws -> SpacePolicy {
        struct Output: Decodable { var policy: SpacePolicy }
        return try await query("com.atproto.space.getSpace", ["space": Self.wire(space)], as: Output.self).policy
    }

    /// Replaces a space's policy. Changing its type (say from `memberspace` to `personalspace`)
    /// drops the old policy's state, such as the member list.
    public func updateSpace(_ space: String, policy: SpacePolicy) async throws {
        struct Input: Encodable {
            var space: String
            var policy: SpacePolicy
        }
        let _: Empty = try await procedure(
            "com.atproto.space.updateSpace", Input(space: Self.wire(space), policy: policy))
    }

    /// Deletes a space: its authority's records in it, and everything the PDS keeps about it.
    /// Readers are told it's gone (`SpaceDeleted`). Already deleted is fine.
    public func deleteSpace(_ space: String) async throws {
        struct Input: Encodable { var space: String }
        do {
            let _: Empty = try await procedure("com.atproto.space.deleteSpace", Input(space: Self.wire(space)))
        } catch let error as XRPCError where error.error == "SpaceNotFound" {}
    }

    /// The spaces the account is the authority of, or has a repo in: their URIs, of `type` if given.
    public func listSpaces(type: String? = nil, authority: String? = nil) async throws -> [String] {
        try await listSpaceViews(type: type, authority: authority).map(\.space)
    }

    /// The spaces the account is the authority of, or has a repo in, with its repo's revision in
    /// each. A space shared with the account that it never wrote to isn't among them.
    public func listSpaceViews(type: String? = nil, authority: String? = nil) async throws -> [SpaceView] {
        struct Output: Decodable {
            var spaces: [SpaceView]
            var cursor: String?
        }
        var spaces: [SpaceView] = []
        var cursor: String?
        repeat {
            let page = try await query(
                "com.atproto.space.listSpaces",
                ["spaceType": type, "spaceDid": authority, "cursor": cursor, "limit": "100"], as: Output.self)
            spaces += page.spaces.map { SpaceView(space: Self.local($0.space), repoRev: $0.repoRev) }
            cursor = page.spaces.isEmpty ? nil : page.cursor
        } while cursor != nil
        return spaces
    }

    /// Every repo written to a space, with its revision: asked of the space's host, with a
    /// credential (even by its authority: the host takes no session). Writers taken out of the
    /// space are left out.
    public func listWriters(space: String) async throws -> [SpaceWriter] {
        try await writerChanges(space: space, since: nil).writers
    }

    /// How a space's writer set changed after the space revision `since` (`nil`: all of it):
    /// each repo written or taken out since, as it is now, and the revision to ask from next
    /// time. The host keeps one entry per repo, under the space revision of its last change, so
    /// asking from the last one returns nothing when nothing changed. Asked of the space's host
    /// with a credential, like `listWriters`.
    public func writerChanges(space: String, since: String?) async throws -> WriterChanges {
        let method = "com.atproto.space.listWriters"
        var changes = WriterChanges(since: since)
        var cursor = since
        while true {
            let output = try await queryJSON(method, ["space": Self.wire(space), "cursor": cursor, "limit": "1000"])
            guard let items = output["repos"]?.array else { throw Self.malformed(method) }
            for item in items {
                guard let did = item["repo"]?.string, let spaceRev = item["spaceRev"]?.string else {
                    throw Self.malformed(method)
                }
                // Oldest first: a later entry for the same repo replaces an earlier one.
                if let rev = item["repoRev"]?.string {
                    changes.changed[did] = rev
                } else {
                    changes.changed[did] = .some(nil)  // `repoRemoved`
                }
                changes.spaceRev = max(changes.spaceRev ?? spaceRev, spaceRev)
            }
            // A full page may not be the last.
            guard items.count == 1000, let next = output["cursor"]?.string, next != cursor else { break }
            cursor = next
        }
        return changes
    }

    /// A space type's title from its declaration (`"AtmoBoards Forum"`), resolved by the PDS
    /// (`com.atproto.lexicon.resolveLexicon`); `nil` if it doesn't resolve, isn't a space type, or
    /// has no title.
    public func spaceTypeTitle(_ type: String) async throws -> String? {
        let output: JSONValue
        do {
            output = try await queryJSON("com.atproto.lexicon.resolveLexicon", ["nsid": type])
        } catch let error as XRPCError where error.error == "LexiconNotFound" {
            return nil
        }
        guard let main = output["schema"]?["defs"]?["main"], main["type"]?.string == "space" else { return nil }
        return main["title"]?.string
    }

    // MARK: Members (`com.atproto.memberspace.*`)

    /// Adds members to a `memberspace` space, or changes their access.
    public func putMembers(_ space: String, _ members: [SpaceMember]) async throws {
        struct Input: Encodable {
            var space: String
            var members: [SpaceMember]
        }
        for start in stride(from: 0, to: members.count, by: 100) {
            let batch = Array(members[start..<min(start + 100, members.count)])
            let _: Empty = try await procedure(
                "com.atproto.memberspace.putMembers", Input(space: Self.wire(space), members: batch))
        }
    }

    /// Removes members (by DID) from a `memberspace` space.
    public func removeMembers(_ space: String, dids: [String]) async throws {
        struct Input: Encodable {
            var space: String
            var dids: [String]
        }
        for start in stride(from: 0, to: dids.count, by: 100) {
            let batch = Array(dids[start..<min(start + 100, dids.count)])
            let _: Empty = try await procedure(
                "com.atproto.memberspace.removeMembers", Input(space: Self.wire(space), dids: batch))
        }
    }

    /// A `memberspace` space's members. Only its authority can list them.
    public func listMembers(_ space: String) async throws -> [SpaceMember] {
        struct Output: Decodable {
            var members: [SpaceMember]
            var cursor: String?
        }
        var members: [SpaceMember] = []
        var cursor: String?
        repeat {
            let page = try await query(
                "com.atproto.memberspace.listMembers", ["space": Self.wire(space), "cursor": cursor, "limit": "1000"],
                as: Output.self)
            members += page.members
            cursor = page.members.isEmpty ? nil : page.cursor
        } while cursor != nil
        return members
    }

    // MARK: Reading other accounts' spaces

    /// A delegation token for `space`, from the signed-in account's own PDS: it says this app
    /// acts for the account, and is traded for a credential at the space's host
    /// (`authorizeSpaceSync`). Single use, and good for a minute.
    public func getDelegationToken(space: String) async throws -> String {
        struct Output: Decodable { var token: String }
        return try await query("com.atproto.space.getDelegationToken", ["space": Self.wire(space)], as: Output.self)
            .token
    }

    /// Trades a delegation token (none for a public space) for a credential to read `space`,
    /// bound to `credentialKey` (a P-256 `did:key`). Called on the space's host, unauthenticated.
    public func authorizeSpaceSync(space: String, credentialKey: String, delegationToken: String?) async throws
        -> String
    {
        struct Input: Encodable {
            var space: String
            var credentialKey: String
            var delegationToken: String?
        }
        struct Output: Decodable { var credential: String }
        let input = Input(space: Self.wire(space), credentialKey: credentialKey, delegationToken: delegationToken)
        let data = try await send(
            "com.atproto.space.authorizeSpaceSync", body: (try Self.encoder.encode(input), "application/json"),
            auth: .none)
        do {
            return try JSONDecoder().decode(Output.self, from: data).credential
        } catch {
            throw Self.malformed("com.atproto.space.authorizeSpaceSync")
        }
    }

    // MARK: The account's public repo

    /// A record in an account's public repo (`com.atproto.repo.getRecord`), unauthenticated; `nil`
    /// if there's none.
    public func getPublicRecord(repo: String, collection: String, rkey: String) async throws -> JSONValue? {
        do {
            let data = try await send(
                "com.atproto.repo.getRecord", params: ["repo": repo, "collection": collection, "rkey": rkey],
                auth: .none)
            return try JSONValue(parsing: data)["value"].unlessNull
        } catch let error as XRPCError where error.error == "RecordNotFound" {
            return nil
        }
    }

    /// Creates or replaces a record in the signed-in account's public repo.
    public func putPublicRecord(repo: String, collection: String, rkey: String, record: JSONValue) async throws {
        struct Input: Encodable {
            var repo: String
            var collection: String
            var rkey: String
            var validate = false
            var record: JSONValue
        }
        let _: PutRecordOutput = try await procedure(
            "com.atproto.repo.putRecord", Input(repo: repo, collection: collection, rkey: rkey, record: record))
    }

    /// Deletes a record from the signed-in account's public repo; already gone is fine.
    public func deletePublicRecord(repo: String, collection: String, rkey: String) async throws {
        struct Input: Encodable {
            var repo: String
            var collection: String
            var rkey: String
        }
        let _: Empty = try await procedure(
            "com.atproto.repo.deleteRecord", Input(repo: repo, collection: collection, rkey: rkey))
    }

    public struct SpaceRecordPage<Value: Decodable & Sendable>: Sendable {
        public struct Record: Sendable {
            /// Given when listing every collection.
            public var collection: String?
            public var rkey: String
            public var cid: String
            /// `nil` if the record didn't match `Value` (e.g. written by a newer version).
            public var value: Value?
        }
        public var records: [Record]
        public var cursor: String?
    }

    /// One page of a collection's records, or of every collection's when `collection` is `nil`.
    public func listSpaceRecords<Value: Decodable & Sendable>(
        space: String, repo: String, collection: String?, cursor: String? = nil, limit: Int = 1000,
        as _: Value.Type = Value.self
    ) async throws -> SpaceRecordPage<Value> {
        let output = try await query(
            "com.atproto.space.listRecords",
            [
                "space": Self.wire(space), "repo": repo, "collection": collection, "cursor": cursor,
                "limit": String(limit),
            ], as: ListRecordsOutput<Value>.self)
        return SpaceRecordPage(
            records: output.records.map {
                .init(collection: $0.collection, rkey: $0.rkey, cid: $0.cid, value: $0.value?.value)
            },
            cursor: output.cursor)
    }

    /// One page of records as stored, of any shape: a collection's, or every collection's when
    /// `collection` is `nil`. `excludeValues`: their keys and CIDs only, every `value` `nil`.
    public func listRawSpaceRecords(
        space: String, repo: String, collection: String?, cursor: String? = nil, limit: Int = 1000,
        excludeValues: Bool = false
    ) async throws -> SpaceRecordPage<JSONValue> {
        let method = "com.atproto.space.listRecords"
        let output = try await queryJSON(
            method,
            [
                "space": Self.wire(space), "repo": repo, "collection": collection, "cursor": cursor,
                "limit": String(limit), "excludeValues": excludeValues ? "true" : nil,
            ])
        guard let items = output["records"]?.array else { throw Self.malformed(method) }
        return SpaceRecordPage(
            records: try items.map { item in
                guard let rkey = item["rkey"]?.string, let cid = item["cid"]?.string else {
                    throw Self.malformed(method)
                }
                return .init(
                    collection: item["collection"]?.string, rkey: rkey, cid: cid,
                    value: excludeValues ? nil : item["value"].unlessNull)
            },
            cursor: output["cursor"]?.string)
    }

    /// The keys of every record in a collection, all pages, without their values.
    public func listSpaceRecordKeys(space: String, repo: String, collection: String) async throws -> [String] {
        var rkeys: [String] = []
        var cursor: String?
        repeat {
            let page = try await listRawSpaceRecords(
                space: space, repo: repo, collection: collection, cursor: cursor, excludeValues: true)
            rkeys += page.records.map(\.rkey)
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return rkeys
    }

    /// Creates or replaces a record. Returns its new CID.
    @discardableResult
    public func putSpaceRecord(
        space: String, repo: String, collection: String, rkey: String,
        record: some Encodable & Sendable
    ) async throws -> String {
        try await procedure(
            "com.atproto.space.putRecord",
            PutRecordInput(space: Self.wire(space), repo: repo, collection: collection, rkey: rkey, record: record),
            as: PutRecordOutput.self
        ).cid
    }

    /// Creates a record that must not exist yet: fails with `RecordAlreadyExists` if it does, so
    /// of several devices creating the same record, exactly one succeeds. Returns its CID.
    @discardableResult
    public func createSpaceRecord(
        space: String, repo: String, collection: String, rkey: String,
        record: some Encodable & Sendable
    ) async throws -> String {
        try await procedure(
            "com.atproto.space.createRecord",
            PutRecordInput(space: Self.wire(space), repo: repo, collection: collection, rkey: rkey, record: record),
            as: PutRecordOutput.self
        ).cid
    }

    /// The most writes `applySpaceWrites` takes at once.
    public static let maxWrites = 200

    /// Applies up to `maxWrites` writes as one transaction: all of them, or (if it throws) none.
    /// A create fails with `RecordAlreadyExists` if its record exists; an update or delete fails
    /// with `RecordNotFound` if its record doesn't. Returns each write's new CID (`nil` for a
    /// delete).
    @discardableResult
    public func applySpaceWrites(space: String, repo: String, writes: [SpaceWrite]) async throws -> [String?] {
        struct Input: Encodable {
            var space: String
            var repo: String
            var validate = false
            var writes: [SpaceWrite]
        }
        struct Output: Decodable {
            struct Result: Decodable { var cid: String? }
            var results: [Result]?
        }
        guard !writes.isEmpty else { return [] }
        let method = "com.atproto.space.applyWrites"
        let output = try await procedure(
            method, Input(space: Self.wire(space), repo: repo, writes: writes), as: Output.self)
        guard let results = output.results, results.count == writes.count else { throw Self.malformed(method) }
        return try zip(writes, results).map { write, result in
            if case .delete = write { return nil }
            guard let cid = result.cid else { throw Self.malformed(method) }
            return cid
        }
    }

    /// Deletes records, in one transaction per `maxWrites`.
    public func deleteSpaceRecords(space: String, repo: String, collection: String, rkeys: [String])
        async throws
    {
        for start in stride(from: 0, to: rkeys.count, by: Self.maxWrites) {
            let batch = rkeys[start..<min(start + Self.maxWrites, rkeys.count)]
            try await applySpaceWrites(
                space: space, repo: repo, writes: batch.map { .delete(collection: collection, rkey: $0) })
        }
    }

    /// Deletes every record of the account's in a space, at once.
    public func clearSpaceRecords(space: String, repo: String) async throws {
        struct Input: Encodable {
            var space: String
            var repo: String
        }
        let _: Empty = try await procedure("com.atproto.space.clearRecords", Input(space: Self.wire(space), repo: repo))
    }

    /// Fetches a blob referenced by a record in the space.
    public func getSpaceBlob(space: String, repo: String, cid: String) async throws -> Data {
        try await queryBytes("com.atproto.space.getBlob", ["space": Self.wire(space), "repo": repo, "cid": cid])
    }

    /// The repo's current revision in the space, or `nil` if it holds no repo there yet.
    public func latestSpaceRevision(space: String, repo: String) async throws -> String? {
        try await latestSpaceCommit(space: space, repo: repo)?.rev
    }

    /// The repo's current commit in the space, or `nil` if it holds no repo there (never written
    /// to, or the space is gone).
    public func latestSpaceCommit(space: String, repo: String) async throws -> RepoCommit? {
        struct Output: Decodable { var commit: RepoCommit }
        do {
            return try await query(
                "com.atproto.space.getLatestCommit", ["space": Self.wire(space), "repo": repo], as: Output.self
            ).commit
        } catch let error as XRPCError where error.error == "RepoNotFound" || error.error == "SpaceNotFound" {
            return nil
        }
    }

    /// The whole repo at its current commit, in one request (a STAR archive, `RepoArchive`): the
    /// records and the commit they're at, together, so there's nothing to catch up on. Each
    /// record's CID is computed from its bytes; compare `setHash` with the commit. With a space
    /// credential the commit comes with its MAC (`SpaceCredentials.committing`). A repo never
    /// written to is `RepoNotFound`.
    public func getSpaceRepo(space: String, repo: String) async throws -> RepoArchive {
        let method = "com.atproto.space.getRepo"
        let data = try await queryBytes(method, ["space": Self.wire(space), "repo": repo])
        let archive: RepoArchive
        do { archive = try RepoArchive(reading: data) } catch {
            throw ATDriveError.unexpectedResponse("\(method): \(error)")
        }
        guard archive.commit.repo == repo, archive.commit.space.map({ Self.local($0) == Self.local(space) }) ?? false
        else { throw ATDriveError.unexpectedResponse("\(method): the commit of another repo") }
        return archive
    }

    /// Whether `getSpaceRepo` failed in a way that listing the repo instead may not: the host
    /// doesn't have the method, or sent something unreadable.
    public static func cantGetRepo(_ error: Error) -> Bool {
        if let error = error as? XRPCError {
            return error.status == 501 || error.status == 404 || error.error == "MethodNotImplemented"
        }
        if case .unexpectedResponse? = error as? ATDriveError { return true }
        return false
    }

    /// One page of the repo's change feed: the writes after `since` (or after `cursor`, which
    /// takes precedence), in every collection, in order. A page holds up to `limit` ops (the
    /// server allows 1000). Every page carries the repo's current commit; a full page has a
    /// cursor, so the last one may be empty. A repo never written to is `RepoNotFound`. The server
    /// may compact the feed, so it isn't history: `prev` shows gaps.
    public func listRepoOps(
        space: String, repo: String, since: String?, cursor: String? = nil, limit: Int = 1000
    ) async throws -> RepoOpsPage {
        let method = "com.atproto.space.listRepoOps"
        let output = try await queryJSON(
            method, ["space": Self.wire(space), "repo": repo, "since": since, "cursor": cursor, "limit": String(limit)])
        guard let items = output["ops"]?.array else { throw Self.malformed(method) }
        let ops = try items.map { item in
            guard let rev = item["rev"]?.string, let collection = item["collection"]?.string,
                let rkey = item["rkey"]?.string
            else { throw Self.malformed(method) }
            return RepoOp(
                rev: rev, collection: collection, rkey: rkey, cid: item["cid"]?.string, prev: item["prev"]?.string,
                value: item["value"].unlessNull)
        }
        var commit: RepoCommit?
        if let value = output["commit"].unlessNull {
            do { commit = try value.decode(as: RepoCommit.self) } catch { throw Self.malformed(method) }
        }
        return RepoOpsPage(ops: ops, commit: commit, cursor: output["cursor"]?.string)
    }

    /// A query's JSON output as a `JSONValue`, for outputs holding records of any shape.
    private func queryJSON(_ method: String, _ params: [String: String?]) async throws -> JSONValue {
        let data = try await queryBytes(method, params)
        guard let output = try? JSONValue(parsing: data), case .object = output else { throw Self.malformed(method) }
        return output
    }

    static func malformed(_ method: String) -> ATDriveError {
        .unexpectedResponse("\(method): the output isn't what its lexicon says")
    }

    /// Uploads bytes to the account's PDS. They stay private until a space record references
    /// them, and are garbage-collected if nothing ever does.
    public func uploadBlob(_ data: Data, mimeType: String) async throws -> BlobRef {
        struct Output: Decodable { var blob: BlobRef }
        return try await procedure(
            "com.atproto.repo.uploadBlob", bytes: data, contentType: mimeType, as: Output.self
        ).blob
    }
}

private struct ListRecordsOutput<Value: Decodable>: Decodable {
    struct Item: Decodable {
        var collection: String?
        var rkey: String
        var cid: String
        var value: Lenient<Value>?
    }
    var records: [Item]
    var cursor: String?
}

private struct PutRecordOutput: Decodable { var cid: String }

private struct PutRecordInput<Record: Encodable>: Encodable {
    var space: String
    var repo: String
    var collection: String
    var rkey: String
    var validate = false
    var record: Record
}

/// One write in an `applyWrites` transaction.
public enum SpaceWrite: Sendable, Equatable, Encodable {
    /// Fails if the record exists.
    case create(collection: String, rkey: String, value: JSONValue)
    /// Fails if the record doesn't exist.
    case update(collection: String, rkey: String, value: JSONValue)
    /// Fails if the record doesn't exist.
    case delete(collection: String, rkey: String)

    public var collection: String {
        switch self {
        case .create(let collection, _, _), .update(let collection, _, _), .delete(let collection, _): collection
        }
    }

    public var rkey: String {
        switch self {
        case .create(_, let rkey, _), .update(_, let rkey, _), .delete(_, let rkey): rkey
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type = "$type"
        case collection, rkey, value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(collection, forKey: .collection)
        try container.encode(rkey, forKey: .rkey)
        switch self {
        case .create(_, _, let value):
            try container.encode("com.atproto.space.applyWrites#create", forKey: .type)
            try container.encode(value, forKey: .value)
        case .update(_, _, let value):
            try container.encode("com.atproto.space.applyWrites#update", forKey: .type)
            try container.encode(value, forKey: .value)
        case .delete:
            try container.encode("com.atproto.space.applyWrites#delete", forKey: .type)
        }
    }
}

/// One write in a repo's change feed (`listRepoOps`), in any collection.
public struct RepoOp: Sendable, Equatable {
    /// The commit it was part of. Ops with the same rev were written together, in order.
    public var rev: String
    public var collection: String
    public var rkey: String
    /// The record's CID after this op; `nil` for a delete.
    public var cid: String?
    /// The record's CID before this op; `nil` for a create.
    public var prev: String?
    /// The record's value, only while this op's version is still the current one: an op a
    /// later one replaced comes without it.
    public var value: JSONValue?

    public init(
        rev: String, collection: String, rkey: String, cid: String?, prev: String?, value: JSONValue? = nil
    ) {
        self.rev = rev
        self.collection = collection
        self.rkey = rkey
        self.cid = cid
        self.prev = prev
        self.value = value
    }
}

/// A repo's commit in a space. There's no Merkle tree: `data` is a SHA-256 of an LtHash over
/// every record (`collection/rkey/cid`), so a client holding the same records can check it.
/// `ver`, `repo` and `space` say which repo it's of: a reader checks them against its MAC.
public struct RepoCommit: Sendable, Equatable, Codable {
    public var rev: String
    /// 32 bytes. JSON carries it as `{"$bytes": "<base64>"}`.
    public var data: Data
    public var ver: Int?
    public var repo: String?
    public var space: String?

    public init(rev: String, data: Data, ver: Int? = nil, repo: String? = nil, space: String? = nil) {
        self.rev = rev
        self.data = data
        self.ver = ver
        self.repo = repo
        self.space = space
    }

    private enum CodingKeys: String, CodingKey { case rev, data, ver, repo, space }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rev = try container.decode(String.self, forKey: .rev)
        data = try container.decode(Bytes.self, forKey: .data).data
        ver = try container.decodeIfPresent(Int.self, forKey: .ver)
        repo = try container.decodeIfPresent(String.self, forKey: .repo)
        space = try container.decodeIfPresent(String.self, forKey: .space)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rev, forKey: .rev)
        try container.encode(Bytes(data), forKey: .data)
        try container.encodeIfPresent(ver, forKey: .ver)
        try container.encodeIfPresent(repo, forKey: .repo)
        try container.encodeIfPresent(space, forKey: .space)
    }
}

public struct RepoOpsPage: Sendable {
    public var ops: [RepoOp]
    /// On the last page (the head of the feed), unless the repo doesn't exist.
    public var commit: RepoCommit?
    /// Absent on the last page.
    public var cursor: String?
}

/// Decodes to `nil` instead of failing, so one odd record can't break a whole listing.
struct Lenient<Value: Decodable>: Decodable {
    var value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// How a space's authority decides who may read it (`com.atproto.*space.policy`).
public enum SpacePolicy: Sendable, Equatable, Codable {
    /// Only its authority.
    case personal
    /// Members, and with `publicRead` anyone. Writes are tracked (listed by `listWriters`, so
    /// readers find them) for members with write access, and with `publicWrite` for anyone but
    /// members whose write access is off.
    case members(publicRead: Bool, publicWrite: Bool = false)
    /// Any other policy, as given.
    case other(type: String)

    private enum CodingKeys: String, CodingKey {
        case type = "$type"
        case publicRead, publicWrite
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case Lexicon.personalSpacePolicy: self = .personal
        case Lexicon.memberSpacePolicy:
            self = .members(
                publicRead: try container.decodeIfPresent(Bool.self, forKey: .publicRead) ?? false,
                publicWrite: try container.decodeIfPresent(Bool.self, forKey: .publicWrite) ?? false)
        case let type: self = .other(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .personal: try container.encode(Lexicon.personalSpacePolicy, forKey: .type)
        case .members(let publicRead, let publicWrite):
            try container.encode(Lexicon.memberSpacePolicy, forKey: .type)
            try container.encode(publicRead, forKey: .publicRead)
            try container.encode(publicWrite, forKey: .publicWrite)
        case .other(let type): try container.encode(type, forKey: .type)
        }
    }
}

/// A space the account is in (`listSpaces`).
public struct SpaceView: Sendable, Equatable, Decodable {
    public var space: String
    /// The account's repo's revision in the space; `nil` if it has none (it never wrote there).
    public var repoRev: String?

    public init(space: String, repoRev: String? = nil) {
        self.space = space
        self.repoRev = repoRev
    }
}

/// A repo written to a space, and its revision (`listWriters`).
public struct SpaceWriter: Sendable, Equatable {
    public var did: String
    public var rev: String
}

/// How a space's writer set changed after a space revision (`writerChanges`).
public struct WriterChanges: Sendable, Equatable {
    /// The repos written or taken out since: their revision now, `nil` for one taken out.
    public var changed: [String: String?] = [:]
    /// Where to ask from next time: the last change's space revision, or the one asked from if
    /// nothing changed.
    public var spaceRev: String?

    init(since: String?) { spaceRev = since }

    /// The repos written since, with their revisions (taken-out ones left out), by DID.
    public var writers: [SpaceWriter] {
        changed.compactMap { did, rev in rev.map { SpaceWriter(did: did, rev: $0) } }.sorted { $0.did < $1.did }
    }

    /// The repos taken out of the writer set since.
    public var removed: Set<String> { Set(changed.filter { $0.value == nil }.keys) }
}

/// An entry in a `memberspace` space's member list.
public struct SpaceMember: Sendable, Equatable, Codable {
    public var did: String
    public var read: Bool
    public var write: Bool

    public init(did: String, read: Bool = true, write: Bool = false) {
        self.did = did
        self.read = read
        self.write = write
    }
}
