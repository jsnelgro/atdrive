module Drive.Device exposing
    ( Lock(..), Refusal(..), Locked
    , unlock, request, confirm, recover, retiredFingerprints
    )

{-| This browser as a device of an encrypted drive (`Drive.open` and the device half of
`DriveKeys` in the Swift client): unlocking the drive with the keyring wrapped for it, asking to
be approved, taking a keyring once the user has compared the approval code, and enrolling with
the recovery key.

Whether to take a keyring is `Drive.Keys`; the keys themselves stay in the crypto service.

@docs Lock, Refusal, Locked
@docs unlock, request, confirm, recover, retiredFingerprints

-}

import Codec
import ConcurrentTask exposing (ConcurrentTask)
import Drive.Keys as Keys
import Drive.Readable exposing (Keys)
import Drive.Records as Records exposing (Stored)
import Json.Decode as Decode
import Lexicon.Device
import Service.Crypto as Crypto
import Service.Device as Device


{-| Why the drive is locked on this browser.

  - `NotADevice`: it hasn't asked to be approved (or its request was removed).
  - `Waiting`: it asked; one of the drive's devices can approve it after comparing `code`.
  - `Arrived`: a device of the drive approved it. Before this browser takes the keys, the user
    compares `code` with the one the approving device shows.
  - `Refused`: a keyring is there, but not one to take.

-}
type Lock
    = NotADevice
    | Waiting { code : String }
    | Arrived { sender : String, senderName : String, code : String }
    | Refused Refusal


type Refusal
    = UntrustedSender (Maybe String)
    | MissingKnownKeys
    | RolledBack


{-| A locked drive: why, what this browser is called as a device, whether the drive has a
recovery key to unlock it with, and what went wrong with the last thing the user tried.
-}
type alias Locked =
    { lock : Lock
    , device : String
    , recovery : Bool
    , problem : Maybe String
    }


type alias DeviceRecord =
    { rkey : String
    , record : Lexicon.Device.Device
    }


collection : String
collection =
    "app.atdrive.device"


recoveryRkey : String
recoveryRkey =
    "recovery"


devices : List Stored -> List DeviceRecord
devices =
    List.filter (\r -> r.collection == collection && r.rkey /= recoveryRkey)
        >> List.filterMap
            (\r ->
                Decode.decodeValue Lexicon.Device.deviceDecoder r.value
                    |> Result.toMaybe
                    |> Maybe.map (DeviceRecord r.rkey)
            )


{-| The keyring wrapped with the recovery key, if the drive has one.
-}
recoveryKeyring : List Stored -> Maybe String
recoveryKeyring =
    Records.find collection recoveryRkey
        >> Maybe.andThen (.value >> Decode.decodeValue Lexicon.Device.deviceDecoder >> Result.toMaybe)
        >> Maybe.andThen .recoveryKeyring
        >> Maybe.map .sealed


{-| Bytes compared as their base64, which may or may not be padded.
-}
same : String -> String -> Bool
same a b =
    String.replace "=" "" a == String.replace "=" "" b


{-| How a keyring the crypto service holds reads an encrypted drive, before its settings.
-}
keysWith : Crypto.KeyringInfo -> Keys
keysWith keyring =
    { encrypted = True
    , keyring = Just { handle = keyring.keyring, ids = List.map .id keyring.keys }
    , retired = Nothing
    , former = []
    , converting = False
    , rotating = False
    }


{-| Unlocks the drive at `space` with the keyring wrapped for this browser, if it trusts it: the
keys to read it with, before its settings complete them (`Drive.Share.withSettings`). Remembers
the keys it took (`Device.saveTrust`).
-}
unlock : { did : String, space : String } -> Stored -> List Stored -> ConcurrentTask Locked Keys
unlock { did, space } settingsRecord records =
    Device.identity { did = did }
        |> ConcurrentTask.andThen
            (\me ->
                let
                    locked lock =
                        { lock = lock, device = me.name, recovery = recoveryKeyring records /= Nothing, problem = Nothing }

                    all =
                        devices records

                    mine =
                        all
                            |> List.filter (\d -> d.rkey == me.id && Maybe.map (same me.publicKey) d.record.publicKey == Just True)
                            |> List.head
                in
                case Maybe.map (.record >> .keyring) mine of
                    Nothing ->
                        ConcurrentTask.fail (locked NotADevice)

                    Just Nothing ->
                        Device.codes { space = space, device = me.publicKey, approver = Nothing }
                            |> ConcurrentTask.andThen (\codes -> ConcurrentTask.fail (locked (Waiting { code = codes.request })))

                    Just (Just wrapped) ->
                        Crypto.unwrapKeyring { did = did, space = space, wrapped = wrapped }
                            |> ConcurrentTask.mapError (\_ -> locked (Refused (UntrustedSender Nothing)))
                            |> ConcurrentTask.andThen
                                (\keyring ->
                                    let
                                        refuse lock =
                                            Crypto.forget { keyring = keyring.keyring }
                                                |> ConcurrentTask.andThen (\_ -> ConcurrentTask.fail (locked lock))
                                    in
                                    Records.readSettings (keysWith keyring) space settingsRecord
                                        |> ConcurrentTask.andThen
                                            (\settings ->
                                                case settings of
                                                    Err _ ->
                                                        -- A keyring that doesn't open the settings isn't this drive's (any more).
                                                        refuse (Refused (UntrustedSender Nothing))

                                                    Ok opened ->
                                                        ConcurrentTask.map3
                                                            (\replaced roster trust ->
                                                                { replaced = replaced, roster = roster, trust = trust }
                                                            )
                                                            (pastKeys opened)
                                                            (rosterOf space keyring all)
                                                            (Device.trust { did = did, space = space } |> ConcurrentTask.map (Maybe.withDefault Keys.empty))
                                                            |> ConcurrentTask.andThen
                                                                (\{ replaced, roster, trust } ->
                                                                    let
                                                                        fingerprints =
                                                                            List.map .fingerprint keyring.keys

                                                                        generation =
                                                                            Maybe.withDefault 0 opened.generation

                                                                        sender =
                                                                            List.filter (\entry -> same entry.publicKey wrapped.sender) roster |> List.head
                                                                    in
                                                                    case
                                                                        Keys.check
                                                                            { trust = trust
                                                                            , me = String.replace "=" "" me.publicKey
                                                                            , sender = String.replace "=" "" wrapped.sender
                                                                            , keyring = fingerprints
                                                                            , replaced = replaced
                                                                            , roster = List.map (.publicKey >> String.replace "=" "") roster
                                                                            }
                                                                    of
                                                                        Keys.Accept ->
                                                                            if generation < Maybe.withDefault 0 trust.settingsGeneration then
                                                                                refuse (Refused RolledBack)

                                                                            else
                                                                                Device.saveTrust { did = did, space = space, trust = Keys.accepting fingerprints generation trust }
                                                                                    |> ConcurrentTask.map (\_ -> keysWith keyring)

                                                                        Keys.MissingKnownKey ->
                                                                            refuse (Refused MissingKnownKeys)

                                                                        Keys.UnknownSender ->
                                                                            case ( List.isEmpty trust.knownKeys && trust.approver == Nothing, sender ) of
                                                                                ( True, Just entry ) ->
                                                                                    -- Approved while it waited: the user compares the code first.
                                                                                    Device.codes { space = space, device = me.publicKey, approver = Just wrapped.sender }
                                                                                        |> ConcurrentTask.andThen
                                                                                            (\codes ->
                                                                                                refuse
                                                                                                    (Arrived
                                                                                                        { sender = wrapped.sender
                                                                                                        , senderName = entry.name
                                                                                                        , code = Maybe.withDefault "" codes.approval
                                                                                                        }
                                                                                                    )
                                                                                            )

                                                                                _ ->
                                                                                    refuse (Refused (UntrustedSender (Maybe.map .name sender)))
                                                                )
                                            )
                                )
            )


{-| The fingerprints of the keys the drive's settings say it had: retired and former keys.
-}
pastKeys : Records.Settings -> ConcurrentTask x (List String)
pastKeys settings =
    let
        former =
            List.map .fingerprint (Maybe.withDefault [] settings.formerKeys)
    in
    case Maybe.withDefault [] settings.retiredKeys of
        [] ->
            ConcurrentTask.succeed former

        retired ->
            Crypto.importKeys { keys = retired }
                |> ConcurrentTask.andThen
                    (\imported ->
                        Crypto.forget { keyring = imported.keyring }
                            |> ConcurrentTask.map (\_ -> List.map .fingerprint imported.keys ++ former)
                    )
                |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed former)


type alias Member =
    { id : String, name : String, publicKey : String }


{-| The devices approved to hold the keys, as the keyring proves them (`Drive.roster`): those
whose record's `member` opens with its current key, for that record, and names that record and
its public key.
-}
rosterOf : String -> Crypto.KeyringInfo -> List DeviceRecord -> ConcurrentTask x (List Member)
rosterOf space keyring all =
    let
        current =
            List.reverse keyring.keys |> List.head |> Maybe.map .id
    in
    all
        |> List.filterMap
            (\d ->
                case ( d.record.member, d.record.publicKey ) of
                    ( Just sealed, Just publicKey ) ->
                        if Just sealed.keyID == current then
                            Just
                                (Crypto.unseal { keyring = keyring.keyring, sealed = sealed, space = space, collection = collection, rkey = d.rkey }
                                    |> ConcurrentTask.map
                                        (\{ value } ->
                                            case Decode.decodeValue memberDecoder value of
                                                Ok member ->
                                                    if member.id == d.rkey && same member.publicKey publicKey then
                                                        Just member

                                                    else
                                                        Nothing

                                                Err _ ->
                                                    Nothing
                                        )
                                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
                                )

                        else
                            Nothing

                    _ ->
                        Nothing
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map (List.filterMap identity)


memberDecoder : Decode.Decoder Member
memberDecoder =
    Decode.map3 Member
        (Decode.field "id" Decode.string)
        (Decode.field "name" Decode.string)
        (Decode.field "publicKey" Codec.bytesDecoder)



-- WHAT THE USER DOES


{-| Asks to be approved: this browser's record, without a keyring.
-}
request : { did : String, space : String } -> ConcurrentTask String ()
request args =
    Device.request args |> ConcurrentTask.mapError deviceError


{-| The user compared the approval code: the device that sent the keyring is the one this
browser trusts for its first.
-}
confirm : { did : String, space : String, sender : String } -> ConcurrentTask x ()
confirm { did, space, sender } =
    Device.saveTrust { did = did, space = space, trust = { knownKeys = [], approver = Just sender, settingsGeneration = Nothing } }


{-| Enrolls this browser with the recovery key: opens the keyring in the drive's recovery
record, and writes this browser's record with it.
-}
recover : { did : String, space : String, recoveryKey : String } -> Stored -> List Stored -> ConcurrentTask String ()
recover { did, space, recoveryKey } settingsRecord records =
    case recoveryKeyring records of
        Nothing ->
            ConcurrentTask.fail "Your drive has no recovery key."

        Just wrapped ->
            Crypto.openRecovery { space = space, recoveryKey = recoveryKey, wrapped = wrapped }
                |> ConcurrentTask.mapError
                    (\error ->
                        case error of
                            Crypto.NotARecoveryKey ->
                                "That isn't a recovery key: it's 56 letters and digits, in groups of 4."

                            Crypto.Typo ->
                                "That recovery key has a typo."

                            Crypto.NotThisDrive ->
                                "That's not your drive's recovery key."
                    )
                |> ConcurrentTask.andThen
                    (\keyring ->
                        Records.readSettings (keysWith keyring) space settingsRecord
                            |> ConcurrentTask.andThen
                                (\settings ->
                                    case settings of
                                        Err _ ->
                                            Crypto.forget { keyring = keyring.keyring }
                                                |> ConcurrentTask.andThen (\_ -> ConcurrentTask.fail "Your drive's recovery record doesn't open its settings: it may be damaged.")

                                        Ok _ ->
                                            Device.enroll { did = did, space = space, keyring = keyring.keyring }
                                                |> ConcurrentTask.mapError deviceError
                                                |> ConcurrentTask.andThen (\_ -> Crypto.forget { keyring = keyring.keyring })
                                )
                    )


deviceError : Device.Error -> String
deviceError error =
    case error of
        Device.NotAllowed _ ->
            "This browser was signed in before it could add itself to your drive. Sign out, then sign in again."

        Device.Failed { message } ->
            "Your server refused: " ++ message


{-| The fingerprints of the retired keys a plain drive's settings publish.
-}
retiredFingerprints : Keys -> ConcurrentTask x (List String)
retiredFingerprints keys =
    case keys.retired of
        Nothing ->
            ConcurrentTask.succeed []

        Just retired ->
            Crypto.fingerprints { keyring = retired.handle }
