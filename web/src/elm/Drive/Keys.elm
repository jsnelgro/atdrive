module Drive.Keys exposing (Trust, Decision(..), check, accepting, empty)

{-| Whether this device takes a keyring wrapped for it (`KeyTrust` in the Swift client).

Anyone, the PDS included, can wrap a keyring for a device's public key, and HPKE's auth mode
says who did. A device that took any keyring would seal new records with whatever key the PDS
handed it. So it takes one only:

  - wrapped by itself (it enrolled with the recovery key);
  - for its first keyring, wrapped by the device that approved it, whose approval code the user
    compared (`approver`);
  - after that, wrapped by a device in the drive's roster. The roster is read with the keyring
    itself, which proves nothing alone, so that keyring must also hold every key this device
    accepted before: only a device given the keys can make one.

And never one that lacks a key it accepted before, whoever wrapped it: that's an old keyring
played back. The exception is a key the drive's settings, sealed with the new keyring, name as
one it had (`retiredKeys`, `formerKeys`): its keys were replaced.

Keys are compared by fingerprint; public keys as base64.

@docs Trust, Decision, check, accepting, empty

-}

import Set


{-| What this device accepted of a drive's keys.
-}
type alias Trust =
    { knownKeys : List String
    , approver : Maybe String
    , settingsGeneration : Maybe Int
    }


empty : Trust
empty =
    { knownKeys = [], approver = Nothing, settingsGeneration = Nothing }


type Decision
    = Accept
    | MissingKnownKey
    | UnknownSender


check :
    { trust : Trust
    , me : String
    , sender : String
    , keyring : List String
    , replaced : List String
    , roster : List String
    }
    -> Decision
check { trust, me, sender, keyring, replaced, roster } =
    let
        held =
            Set.fromList (keyring ++ replaced)
    in
    if not (List.all (\k -> Set.member k held) trust.knownKeys) then
        MissingKnownKey

    else if sender == me then
        Accept

    else if List.isEmpty trust.knownKeys then
        if trust.approver == Just sender then
            Accept

        else
            UnknownSender

    else if List.member sender roster then
        Accept

    else
        UnknownSender


{-| What it trusts once it's taken a keyring with these keys, under settings of `generation`.
-}
accepting : List String -> Int -> Trust -> Trust
accepting fingerprints generation trust =
    { trust
        | knownKeys = Set.toList (Set.fromList (trust.knownKeys ++ fingerprints))
        , settingsGeneration = Just (max generation (Maybe.withDefault 0 trust.settingsGeneration))
    }
