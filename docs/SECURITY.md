# Security review: Storage v2

A review of authentication, key handling, the storage format and what's kept on disk, done on
the Storage v2 branch (PR #7) after encryption became optional. It covers `Sources/ATDriveCore`
and the CLI. The Mac app's code was read but not run. Nothing here has been checked against the
live alpha PDS.

This is one reviewer reading the code that same reviewer had just reworked. It's a careful pass
with a list of what was looked at, not an independent audit: get one before trusting an
encrypted drive with anything that matters (#41).

## What's being protected, and from whom

| Who | Plain drive (the default) | Encrypted drive |
|---|---|---|
| Other atproto accounts, the public | Kept out by the space's policy (the PDS enforces it) | Same |
| Whoever runs the PDS, or breaks into it | **Can read and change everything.** That's the deal | Can't read file contents, names, folders, sizes of small parts, or history. Can't forge or alter a record without it showing. **Can** delete, withhold, or serve an older copy; sees record counts, chunk sizes, timing, which chunks are shared, and the name of a device waiting to be approved |
| Someone with a device's secrets (`session.json` and `device.json`, or their Keychain items) | Has the account's session until it's revoked | Also has that device's key, so the drive, until the device is removed |
| A removed device | n/a | Keeps what it downloaded. Once the drive is re-encrypted (`devices rm` does it), its keys open nothing on the PDS, and what it writes with them is refused. Can still delete records until it's signed out on the PDS (#14) |

A plain drive is as private as a Dropbox or Google Drive account: private to you, readable by
the operator. Everything below about keys applies only to encrypted drives.

## Findings fixed on this branch

1. **A record sealed for one drive opened in another with the same key.** Sealing's associated
   data was the collection and record key only. Harmless with one space per account; with shared
   folders as spaces, a record could be replayed across them. Sealing and key wrapping now bind
   the space's URI. (`Sealing.associatedData`, `KeyWrapping.info`)
2. **The roster could lose an approval or undo a removal** (#13): it was one list in the
   settings record, and spaces have no compare-and-swap. Each device's membership is now sealed
   in its own record, with the drive's current key, so approvals don't collide, and a removed
   device's old record can't be restored by the PDS. (`Drive.roster`)
3. **The PDS could turn encryption off.** New with optional encryption: the settings record
   says whether the drive is encrypted, and the PDS can rewrite it. A device that has held the
   keys now believes "not encrypted" only if the settings publish those keys, which only the
   drive's devices can do; otherwise it refuses to write and says why. (`Drive.open`,
   `DriveAccessError.encryptionRemoved`)
4. **Plain records on an encrypted drive.** Needed while a drive is being encrypted, but a way
   for the PDS to inject records afterwards. They're read only while the sealed settings say
   `converting`; after that they're held as unreadable, and only an explicit `atdrive encryption
   on` adopts them. (`Drive.unseal`)
5. **Replaying the `converting` settings** would reopen that window. Settings carry a
   generation, and a device refuses sealed settings older than ones it has read.
   (`DeviceTrust.settingsGeneration`)
6. **A keyring that doesn't open the drive's settings was accepted** if its sender was trusted.
   It's now refused: it isn't this drive's keyring (any more).
7. **`.atdrive/` in a synced folder was world-readable** by default (it holds the drive's
   metadata, and partial downloads). The folder is now 0700 and its files 0600. What's in
   `drive.json` is still decrypted (#15).
8. **Sync could mistake "can't read the drive any more" for "the drive is gone"** once another
   device turned encryption on. It now stops with the real reason, before the drive-identity
   check, and never deletes local files over it.
9. **A snapshot read before a change of mode or keys was patched, not re-read,** so a record
   could stay readable after the drive stopped accepting its form. The drive is listed again
   whenever how it reads records changes.
10. **HPKE used ChaCha20-Poly1305,** which WebCrypto lacks: a browser client would have had to
    ship its own cipher. Now AES-256-GCM. Not a weakness, but one less place for a web client to
    get crypto wrong.

## Open findings

Ordered by how much they matter. None is new on this branch unless it says so.

**High**

- **A removed device can still delete** (#14). Removal replaces the drive's keys and seals
  everything again with the new one (#46): afterwards the old keys open nothing the PDS serves,
  and a record sealed with one is refused (`formerKey`), so the device can't read or write the
  drive any more. But it keeps an account session, and can delete every record until the user
  signs it out on the PDS's account page; no API lets one client revoke another's OAuth session,
  so `devices rm` prints where to do it. Two narrower gaps: what it writes with the old keys
  while the re-encryption runs is read, and sealed again with the new key; and a device that was
  offline for the whole removal can't tell the new keyring from one the removed device made up
  (as before: it knows only the old keys).
- **Secrets are plain files for the Mac app, and on Linux without a keyring** (#54). An `atdrive`
  built on its own keeps them in the login Keychain on a Mac; on Linux they're in the Secret
  Service where the session bus offers one. The Mac app, its extension and the `atdrive` inside
  it share `session.json` and `device.json` (mode 600) in the App Group container, and a Linux
  server without a desktop keeps them in `$XDG_STATE_HOME/atdrive`. Anything running as the user
  can read those. (They're never in `~/.config`, which people put in version control.) Remaining
  fix, with the iOS app: the Keychain for the Mac app. On macOS an App Group isn't a Keychain
  access group, so the three need a shared `keychain-access-groups` entitlement, which takes
  provisioning profiles. A server without a desktop has no Secret Service to use.

**Medium**

- **A device that never held the keys can't tell an encrypted drive from a plain one** (#35, new).
  The PDS decides what a new device sees first: shown plain settings, it would use the drive
  unencrypted, and what it writes would be readable. Nothing the new device can read settles it,
  so the user does: the first time a device opens a plain drive, `atdrive login` and the Mac app
  ask whether that's expected, and stop before writing anything if not (`Drive.plainDriveCheck`,
  remembered per device). They also point out a plain drive that still has device records.
  Accepted as the limit of trusting a PDS with first contact: someone who says yes without
  thinking, and a device that was offline while encryption was turned off and on again, which
  can be shown the old, genuine "off" settings.
- **The OAuth scope names ATDrive's space types** (#33, since the lexicons were published:
  docs/LEXICONS.md): `app.atdrive.drive` and `app.atdrive.inbox`, not every space. Reading every
  space (`space:*?authority=*&action=read`) is asked for only with the Spaces folder on.
- **`.atdrive/drive.json` holds decrypted metadata** for an encrypted drive, including chunk
  IDs, which decrypt chunks (#15). Now owner-only, but still in backups of the folder.
- **Converting writes each file to the system's temporary folder** in the clear (#15; mode 600,
  deleted afterwards; left behind by a crash). Use a private folder beside the session.
- **Rollback** (#36). The PDS can serve an older copy of the whole drive, or of single records,
  and nothing it serves proves it's the newest (that needs a signed head every write advances,
  which spaces can't do without compare-and-swap). Partly addressed, and only on devices that
  saw the newer state: `Drive.update` refuses a drive older than the snapshot it holds
  (`DriveRolledBack`), the settings' generation is refused if older than one the device read,
  and a keyring missing a key the device accepted is refused. The whole-drive check holds only
  until the PDS writes on top of the old copy; after that a rollback looks like a compacted
  change feed.
  - **Rolling back a key rotation** (removing a device, `encryption rotate`): a device that read
    the rotated settings or took the new keyring refuses the old settings and the old keyring,
    and once the rotation is converted it refuses records sealed with the old keys. A new device
    approved by one of those gets the new keys. Two gaps:
    - A device that hasn't synced since the rotation can be shown the drive from before it, and
      would go on writing with keys the removed device has. Nothing it can read proves a
      rotation happened.
    - A new device set up with the recovery key: the PDS can serve it the old recovery record,
      which opens the old keys. So a rotation makes a new recovery key by default (the Mac app
      always does), and the old record doesn't open with it. Keeping the old key (typing it at
      `devices rm` or `encryption rotate`) leaves this open, and says so. Either way, a device
      that took the old keys shows as not approved on devices that saw the rotation
      (`atdrive devices`).
- **Two devices changing the keys at the same moment** (#37). Turning encryption on: each made
  a keyring, and the last settings write won. Removing devices: two rotations could leave a
  device refusing its keyring, until the recovery key got it out. Fixed: every change to the
  settings creates a marker record keyed by the new generation and deletes the one it read,
  in the same transaction, which makes it a compare-and-swap (`Drive.applyChangingSettings`).
  The second device's write fails whole; it reads the drive again and decides again (turning
  encryption on: it's already on; rotating: it rotates from the first one's keys). The PDS can
  still delete markers, but that only brings back the race, which it could cause anyway by
  dropping writes.

**Low**

- **Settings sealed when encryption is turned on come from the plain record**, which the PDS
  could have changed beforehand. Fixed for the retention (#38): `encryption on` and the Mac app
  show the retention they'll seal, and one under a week is replaced by the default unless the
  user typed it (`--retention-days`). The rest (the drive ID, sharing fields) isn't something
  the PDS gains by changing.
- **Times come from device clocks** (#40: TIDs), and decide which side of a race lost and what
  pruning keeps. A device with a wrong clock, or a removed one, can skew both.
- **Device names were readable** on an encrypted drive (#39). Fixed: approving a device drops
  the name from its record; the one shown is sealed in its membership. A device's name is
  readable only while it waits to be approved (the approving device shows it beside the pairing
  code, which is what's compared). Records written before keep theirs until the next change of
  keys rewrites them.
- **Pairing codes are compared by eye**, and people skip comparing. The recovery key path avoids
  it. (This said the 16-digit code was sound. It wasn't: see *Independent review* below.)
- **Turning encryption off publishes every key the drive has had.** That's the design. Once
  shared folders exist, that would expose the keyrings of encrypted shares too, so switching a
  drive's encryption either way ends its sharing first (the sharing plan, #27).
- **Key wrapping isn't post-quantum.** See *Algorithms* below: a record the PDS keeps today
  could be opened by a large quantum computer later. Not a weakness against anyone now.

**Fixed after the edge-case tests** (`CryptoEdgeCaseTests`, `EncryptionEdgeCaseTests`)

- **Keyrings wrapped with low-order X25519 points were accepted.** swift-crypto's HPKE doesn't
  refuse an all-zero Diffie-Hellman result, as RFC 9180 (7.1.4) requires. A wrap whose sender
  and ephemeral key are low-order points has secrets anyone can compute, so the PDS could make
  one for any device without a private key, and a keyring could be wrapped for such a "device"
  and read by anyone. Not reachable as far as we can tell: a device only takes a keyring from a
  sender it trusts (itself, or a device whose pairing code it compared), and a low-order key
  can't be either. Now refused at the layer underneath too, both ways (`KeyWrapping.isContributory`).

## Independent review (December 2026)

A second reviewer, working adversarially from the code rather than from the earlier reviews,
across the whole crypto surface: key generation, wrapping and replacing keys, `KeyTrust` and the
roster, chunks, nonces and associated data, sealing, every parser of untrusted input, error
paths, and downgrades and rollbacks. Still not an outside audit: only one of those can give real
assurance (#41).

**Fixed**

1. **High: a PDS could get an encrypted drive's keys during any device approval.** Both devices
   read each other's public key from the PDS, and each showed one code over both keys (pairing
   code v2). A PDS that swaps both (the approver sees `M2` for the new device, the new device
   sees `M1` for the approver) needs only `code(A, M2) == code(M1, N)`, with `M1` and `M2` its
   own choice: a collision, about 2^27 tries for 16 digits, which takes seconds. The approver
   then wraps the drive's keys for `M2`, and the new device takes a keyring from `M1`, whose
   code matches. The design note had considered a PDS swapping one key (a second preimage), not
   both. Now there are two codes, each with a side the PDS can't choose: a request code over the
   new device's key alone (shown by it while it waits, and by the approver before approving),
   and an approval code over the approver's key and the new device's, in that order (shown by
   the approver after approving, and by the new device for the keyring's sender). 20 digits
   each. (`PairingCode`; `aPDSSwappingBothKeysCantMatchTheCodes`,
   `theOldCodeFellToABirthdayAttack`, which finds such collisions at 6 digits.)
2. **High (sharing): verification codes fell to the same collision, offline.** Both sharing keys
   come from PDSes, so a PDS serving both people (or two colluding) could pick two keys whose
   16-digit codes collide, and both people would see their codes match. Verification codes are
   now 40 digits (a collision takes about 2^66 tries) and bind each account's DID to its key.
3. **Medium (sharing): a verification could be withheld.** A verified key is a sealed record in
   the home drive: the PDS can't forge one, but it can leave it out of a listing, and the person
   then looks unverified, so a key swapped for theirs was used without a warning
   (`aWithheldVerificationStillCatchesASwappedKey` failed before the fix: the share's keyring
   was wrapped for the PDS's key). Each device now keeps the verified keys it has seen
   (`DeviceIdentity.verifiedKeys`) and goes by them when a record is missing. A device that never
   saw the record can't tell.
4. **Low (hardening): space addresses took any characters.** A link's address is percent-decoded,
   so it could hold a zero byte, which ends each part of sealing's associated data and key
   wrapping's `info`. Not exploitable as far as we can tell (the PDS refuses such keys, and a space
   has its own keys), but the encoding's injectivity relied on it. `XRPCClient.spaceParts` now
   takes only the characters DIDs, NSIDs and record keys use.

**Open**

- **Medium: the "last wrapped for" key can be withheld too.** With no verification, a member's
  changed key is caught by comparing it with their member record. The PDS can withhold that
  record as well, and the new key is then taken as a first sight (trust on first use). Keeping
  the keys wrapped for on each device, as verified keys now are, would close it.
- **Low: `atdrive cat` writes each chunk before the file's SHA-256 is checked.** On an
  encrypted drive each chunk is authenticated by AES-GCM under a key derived from its sealed ID,
  but anyone who knows an ID (a member, a link holder, a removed member, a backup of
  `.atdrive/drive.json`) can make a ciphertext that decrypts under it (GCM isn't key-committing),
  and blob refs beside a sealed record aren't authenticated. So a PDS working with one of them
  can make `cat` print bytes that aren't the file's before it fails. Plain chunks in a sealed
  record (while converting) need no one's help. Downloads, sync and Finder are safe: they
  write to a partial file, or memory, and keep it only once the whole file checks. Fix: check
  each chunk's HMAC ID under the drive key when it's held, or buffer `cat`.
- **Low: sizes leak.** File sizes are visible exactly (blob sizes, 16 bytes of tag per chunk), and
  a sealed record's length gives away its name's length. Padding the sealed JSON with trailing
  spaces (valid JSON, so readers needn't change) would hide names' lengths.
- **Low: pairing codes resist a PDS only as long as the user takes to approve.** It has 10^20
  tries per code, but all the time until the approval to make them. A commit-then-reveal
  exchange (as Bluetooth's numeric comparison does) would make even a short code a single try.
- **Info: `protected` in a sharing key record is the member's PDS's word.** It decides whether
  the owner is warned that the member's drive is plain. A PDS that lies only hides a warning
  about what it can already read.

**Checked, nothing found**

- HPKE: auth mode, the ciphersuite, `info` binding the space, low-order points (#80's fix),
  every truncation and change of a wrap. Recovery and link wraps: AES-GCM with the keyring info as
  associated data, their keys from distinct HKDF labels.
- Nonces: random 96-bit per sealed value, fixed only for chunks, whose keys each encrypt one
  plaintext.
- `KeyTrust`: replayed or made-up keyrings, rosters sealed with a key the PDS chose, `replaced`
  fingerprints (the PDS can't name a key it never had), the knownKeys replacement after a
  rotation, settings generations.
- Every decrypt path and parser, fuzzed (`FuzzTests`: seeded, reproducible; 100,000 cases per
  test on two more seeds locally): no crash, nothing changed ever taken as authentic, only the errors
  each path is meant to throw. Every single-character typo of a recovery key is caught.
- Side channels: MACs are compared in constant time; every other comparison is of public data,
  or local data with no one to observe it. Errors that say why something didn't open are local:
  the PDS sees nothing different.

**Not verified here**

- The Mac app and extension weren't built or run (no macOS in this environment; CI builds them).
- Nothing ran against a real PDS.
- swift-crypto and CryptoKit are trusted, as are BoringSSL's constant-time guarantees.
- The fuzzing is random, not coverage-guided (libFuzzer would need a separate target), and no
  protocol model (Tamarin, ProVerif) checked approval, rotation and `KeyTrust`: those are where
  the bugs above were, and where an outside audit should look first.

## Algorithms

As of December 2026. Nothing here is known to be broken; the one concern is a future quantum
computer, against what the PDS stores now ("harvest now, decrypt later").

| What | Algorithm | Quantum | Notes |
|---|---|---|---|
| Sealed records, chunks, the recovery wrap, link wraps | AES-256-GCM | Fine (Grover leaves ~128 bits) | Random 96-bit nonces per record; chunks have one key each |
| Subkeys, chunk IDs, recovery key checksum, pairing codes | HKDF / HMAC / SHA-256 | Fine | |
| Recovery keys, link keys | 256 random bits | Fine | Symmetric only |
| Keyrings wrapped for devices and members | HPKE: X25519, HKDF-SHA256, AES-256-GCM | **Exposed** | Shor's algorithm recovers an X25519 private key, so a stored wrap gives up the drive's keys, and with them everything stored under those keys |
| DPoP, space request signatures, space MACs | P-256 (ECDSA, HPKE export) | Exposed, but only live | atproto's choice, not ATDrive's; authenticates requests now, protects nothing stored |

Recommendation, not done yet: move the device and member wraps to a hybrid KEM, X-Wing
(ML-KEM-768 with X25519, `draft-connolly-cfrg-xwing-kem`, also in `draft-ietf-hpke-pq`), as a new
keyring format version beside v2. It stays as strong as X25519 if ML-KEM falls. The catch is the
web client: WebCrypto has no ML-KEM yet, so a browser device would need its own implementation.
Replacing the keys after switching (#46) re-wraps and re-seals everything, so old wraps a device
still holds stop mattering; ones the PDS already copied don't.

## What was checked

- **Key derivation and use:** each use has its own HKDF label; AES-GCM nonces are random per
  record (96 bits; fine for the number of records a drive writes under one key) and fixed only
  where each key encrypts one plaintext (chunks); no key is used raw.
- **Known answers:** sealing, chunks, both keyring wraps, the pairing and verification codes, and
  the recovery key text are pinned by `CryptoVectorTests`, computed with Python's `cryptography`
  and an independent HPKE (`Tests/vectors/crypto_vectors.py`). The format change went through
  that.
- **Every way a stored record becomes a value** goes through `Drive.unseal`
  (`StoredRecords.swift`): which keys open it, and when an unsealed one is accepted.
- **Which keyrings a device takes** (`KeyTrust`), and every caller of `accept`.
- **Tampering tests** (`EncryptionTests`, `DeviceTests`, `SwitchingTests`): changed, moved,
  replayed and forged records, device records, settings and keyrings; what the PDS stores on
  each kind of drive; that nothing unreadable is ever taken for deleted.
- **Sign-in:** PKCE (S256), `state`, the issuer (`iss` is required in the redirect, and servers
  that don't promise it are refused, #34), that the token's `sub` is the account asked for,
  DPoP-bound tokens, the redirect listener on 127.0.0.1 only.
- **Files written:** permissions of the session, device identity and sync state; that keys,
  chunk IDs and recovery keys don't appear in logs or descriptions.
- **Edges** (`CryptoEdgeCaseTests`, `EncryptionEdgeCaseTests`): every truncation and extension of
  sealed values, chunks and both keyring wraps; authentic plaintext that isn't what's expected
  (a decoding error, never tampering); nonces that don't repeat, and what a repeat would leak;
  low-order points; files of 0 bytes to several 4 MiB chunks; blobs served cut short, emptied or
  swapped (no wrong byte is ever handed over); malformed sealed parts; replacing the keys cut
  off, done twice, and followed by an old copy played back.

**Replacing the keys (#46).** `devices rm` and `encryption rotate` make a keyring of one new key,
retire the old ones (sealed in the settings, so only the drive's devices can read them) and
convert the drive as `encryption on` does, history included. A device takes a keyring missing
keys it knew only if the settings that keyring opens name those keys as retired or former, so
the removed device can't use this: it never had the new key, and a device that saw the removal
knows it. When the conversion is done, the retired keys are dropped and only their IDs and
fingerprints are kept. What anyone already downloaded or decrypted stays with them, and shared
folders keep their own keys.

Not checked: the Mac app and extension at run time, anything against a real PDS, side channels,
and the PDS's own enforcement of space policies.

## Sharing (#42)

Reviewed by the same hands that wrote it, as above: not an independent audit.

| Who | Plain share | Encrypted share |
|---|---|---|
| People it isn't shared with | Kept out by the space's policy: the owner's PDS only issues credentials to members (or anyone, with the link on). The space key is 128 random bits, so a plain share's address can't be guessed | Same, and the content is sealed |
| Whoever runs the owner's PDS | Reads everything, as with a plain drive | Can't read it. Sees the member list, when members read, and the same metadata as for an encrypted drive |
| Whoever runs a member's PDS | Can read it, through the member's own credentials | Can't, unless the member's drive is plain (their sharing key is readable there): the owner is warned when adding them, and `share ls` marks them |
| Someone with the link | Reads it | Reads it: the key is in the link's `#fragment`, which never reaches a server, but anyone the link reaches has it |
| A removed member, or a link turned off | Keeps what they downloaded. A credential they already hold still reads until it expires (up to 10 minutes: the PDS doesn't revoke it), what's new included, though ATDrive itself asks for a new one before taking in anything new and stops there. After that the PDS refuses them | Same, and what's written afterwards is sealed with a new key they never get |

**What protects an encrypted share's keys**

- A share's keyring is never stored readable: the code refuses to write a mount holding one into
  a plain drive, and switching a drive's encryption moves its shares back into it rather than
  carrying a keyring across.
- Member records are wrapped with HPKE auth mode from the owner's sharing key; a member accepts
  one only if the sender is the key the owner publishes, and its sealed membership opens. The PDS
  can't make one, or bring back a removed member's.
- **The open risk: published sharing keys.** A malicious PDS could publish a key of its own for
  someone, and receive the keyring wrapped for it. Verification codes (`atdrive verify`)
  close it for people who compare codes; for everyone else, ATDrive trusts the first key it sees
  and warns when one changes (a changed key is refused unless the owner confirms). Medium.
- Commits read from someone else's space are MAC-checked with the owner's KEM key, so a host that
  isn't the owner's can't serve a commit that passes. Records themselves carry no MAC in a
  listing: the LtHash check against the commit covers them. A whole repo (`getRepo`) carries
  its commit in the archive's metadata, checked the same way, and each record's CID is computed
  from the bytes received, so the LtHash check covers the records' contents too.

**Fixed after a second review** (a separate reviewer read the branch for key leaks and data loss):

- The PDS could make an encrypted share's settings read plain, and a device would then write to it
  in the clear. A mount now remembers that its space was encrypted (and holding a keyring or link
  key means it was): plain settings there are refused as a downgrade, by owners and link holders.
- Removing a member rotated the key but dropped the link key, so link holders silently stopped
  getting new files. Rotation now keeps it, and rewraps for the link.
- After sharing, turning encryption off failed on old mount versions holding a keyring. History
  on a plain drive now keeps no keyring.
- Deleting your own shared folder left it shared, with no command that listed it. It's now
  unshared first (and stays restorable from the trash).
- Ending a shared file's sharing deleted the mount before copying the file back. Now it copies
  first.
- Adding people after `unshare` failed (the space was `personalspace`). Now it's set back.
- A mount whose own record can't be read made sync delete the share's local copies; a share never
  read showed empty in Finder. Both are held now.
- A member who verified the owner's key now refuses member records from any other key.
- A credential read whose records don't match the MAC'd commit is held, and a MAC failure looks
  the owner's KEM key up again once.

**Open findings**

- **Turning encryption off exposes history** (medium, by design of that switch): it publishes the
  drive's keys, which open its history, including mounts' old versions. Shares of your own are
  deleted when encryption is switched, so their keys there open nothing; but the link key of
  someone else's share you had opened is in that history, and their space may still be public.

- **Sign-in depends on the lexicons resolving** (low): the scope names ATDrive's space types, so
  the PDS looks up their lexicons at `_lexicon.atdrive.app` and refuses to sign in if it can't
  (docs/LEXICONS.md, *The domain*). Sessions already signed in are unaffected. A session signed
  in before the change keeps the broad scope (every space) until it signs in again.
- **A plain drive keeps link keys readable** (low, by design): opening an encrypted share's link
  into a plain drive stores the link key in the mount, where that drive's PDS can read it. The CLI
  says so.
- **A deleted share's copies are deleted on recipients' machines** (by design, as the protocol
  asks): an owner can take back what they shared, including local copies of it.
- **Nothing here has run against the live PDS,** and the Mac's sharing UI hasn't been tried on a
  real Mac.

