module Drive.Share exposing
    ( Share, Owner, Problem(..), Opened
    , open, readSpace, withSettings, describe
    )

{-| Opening a link to a share, as `JoinedDrive.open` does in the Swift client: who owns it, its
name and mode, and everything in it, read with the link's key if it's encrypted. Signed out: a
public link (`publicRead`) needs no account.

@docs Share, Owner, Problem, Opened
@docs open, readSpace, withSettings, describe

-}

import ConcurrentTask exposing (ConcurrentTask)
import Drive.Readable as Readable exposing (Keys, Reason)
import Drive.Records as Records exposing (Stored)
import Drive.Tree as Tree exposing (Tree)
import Json.Decode as Decode
import Lexicon.Link
import Link exposing (Link)
import Service.Crypto as Crypto
import Service.Identity as Identity
import Service.Space as Space


{-| An opened share.
-}
type alias Share =
    { link : Link
    , owner : Owner
    , session : String
    , encrypted : Bool
    , name : String
    , isFile : Bool
    , tree : Tree
    }


type alias Owner =
    { did : String
    , handle : Maybe String
    }


type Problem
    = NotADrive
    | OwnerUnknown Identity.Error
    | NoKemKey
    | SpaceProblem Space.Error
    | NoSettings
    | LinkKeyMissing
    | Downgraded
    | WrongLinkKey
    | KeysInvalid
    | SettingsUnreadable Reason


{-| Opens a link. `delegated`: signed in, so the share is read as its members read it (a
credential traded for a delegation token from your PDS); signed out, only a public share opens.
-}
open : Bool -> Link -> ConcurrentTask Problem Share
open delegated link =
    if not (Link.isDrive link) then
        ConcurrentTask.fail NotADrive

    else
        Identity.resolveDid { did = link.space.authority }
            |> ConcurrentTask.mapError OwnerUnknown
            |> ConcurrentTask.andThen
                (\owner ->
                    case owner.kemKey of
                        Nothing ->
                            ConcurrentTask.fail NoKemKey

                        Just kemKey ->
                            Space.connect { space = Link.spaceUri link.space, pds = owner.pds, delegated = Just delegated }
                                |> ConcurrentTask.andThen
                                    (\connected ->
                                        Space.readRepo { session = connected.session, repo = owner.did, kemKey = Just kemKey }
                                            |> ConcurrentTask.map (\repo -> ( connected.session, repo.records ))
                                    )
                                |> ConcurrentTask.mapError SpaceProblem
                                |> ConcurrentTask.andThen
                                    (\( session, records ) ->
                                        readSpace
                                            { space = Link.spaceUri link.space
                                            , keyring = []
                                            , linkKey = link.key
                                            , mustBeEncrypted = link.key /= Nothing
                                            }
                                            records
                                            |> ConcurrentTask.map
                                                (\opened ->
                                                    { link = link
                                                    , owner =
                                                        { did = owner.did
                                                        , handle =
                                                            if owner.handleVerified then
                                                                owner.handle

                                                            else
                                                                Nothing
                                                        }
                                                    , session = session
                                                    , encrypted = opened.keys.encrypted
                                                    , name = opened.name
                                                    , isFile = opened.isFile
                                                    , tree = opened.tree
                                                    }
                                                )
                                    )
                )


{-| A space's drive, read.
-}
type alias Opened =
    { keys : Keys
    , name : String
    , isFile : Bool
    , tree : Tree
    }


{-| Reads a space's records as a drive: the settings say its mode (sealed: encrypted), a link
key or a keyring (raw keys, a mount's in an encrypted drive) opens an encrypted one, and the
nodes are read as the settings say. `mustBeEncrypted`: it
was encrypted when its link was made or it was mounted, so plain settings are the PDS's doing
(`SharingError.downgraded`).
-}
readSpace : { space : String, keyring : List String, linkKey : Maybe String, mustBeEncrypted : Bool } -> List Stored -> ConcurrentTask Problem Opened
readSpace { space, keyring, linkKey, mustBeEncrypted } records =
    case Records.find "app.atdrive.settings" Records.settingsKey records of
        Nothing ->
            -- No settings: not a drive this can read (the PDS answers the same for a space that
            -- isn't shared with you).
            ConcurrentTask.fail NoSettings

        Just settingsRecord ->
            let
                sealed =
                    Decode.decodeValue (Decode.field "sealed" Decode.value) settingsRecord.value
                        |> Result.toMaybe
                        |> (/=) Nothing
            in
            if sealed && not (List.isEmpty keyring) then
                Crypto.importKeys { keys = keyring }
                    |> ConcurrentTask.mapError (\_ -> KeysInvalid)
                    |> ConcurrentTask.andThen (\imported -> withSettings (encryptedWith imported) space settingsRecord records)

            else if sealed then
                withLinkKey space linkKey settingsRecord records

            else if mustBeEncrypted then
                ConcurrentTask.fail Downgraded

            else
                withSettings Readable.plainDrive space settingsRecord records


withLinkKey : String -> Maybe String -> Stored -> List Stored -> ConcurrentTask Problem Opened
withLinkKey space linkKey settingsRecord records =
    case linkKey of
        Nothing ->
            ConcurrentTask.fail LinkKeyMissing

        Just key ->
            case Records.find "app.atdrive.link" "self" records |> Maybe.map (.value >> Decode.decodeValue Lexicon.Link.linkDecoder) of
                Just (Ok linkRecord) ->
                    Crypto.openLinkKeyring { space = space, linkKey = key, wrapped = linkRecord.keyring }
                        |> ConcurrentTask.mapError (\_ -> WrongLinkKey)
                        |> ConcurrentTask.andThen (\keyring -> withSettings (encryptedWith keyring) space settingsRecord records)

                _ ->
                    -- The link was turned off (its record deleted), or never was on.
                    ConcurrentTask.fail WrongLinkKey


encryptedWith : Crypto.KeyringInfo -> Keys
encryptedWith keyring =
    { encrypted = True
    , keyring = Just { handle = keyring.keyring, ids = List.map .id keyring.keys }
    , retired = Nothing
    , former = []
    , converting = False
    , rotating = False
    }


{-| Reads the settings with the keys so far, completes the keys from them (retired and former
keys, whether the share is being converted), then reads the nodes.
-}
withSettings : Keys -> String -> Stored -> List Stored -> ConcurrentTask Problem Opened
withSettings initial space settingsRecord records =
    Records.readSettings initial space settingsRecord
        |> ConcurrentTask.andThen
            (\result ->
                case result of
                    Err reason ->
                        ConcurrentTask.fail (SettingsUnreadable reason)

                    Ok settings ->
                        retiredKeys (Maybe.withDefault [] settings.retiredKeys)
                            |> ConcurrentTask.andThen
                                (\retired ->
                                    let
                                        keys =
                                            { initial
                                                | retired = retired
                                                , former = List.map .id (Maybe.withDefault [] settings.formerKeys)
                                                , converting = settings.converting == Just True
                                                , rotating = settings.rotating == Just True
                                            }
                                    in
                                    Records.readNodes keys space records
                                        |> ConcurrentTask.map
                                            (\( nodes, unreadable ) ->
                                                { keys = keys
                                                , name = Maybe.withDefault "Shared with me" settings.name
                                                , isFile = settings.file == Just True
                                                , tree = Tree.fromNodes nodes unreadable
                                                }
                                            )
                                )
            )


retiredKeys : List String -> ConcurrentTask Problem (Maybe Readable.Keyring)
retiredKeys keys =
    if List.isEmpty keys then
        ConcurrentTask.succeed Nothing

    else
        Crypto.importKeys { keys = keys }
            |> ConcurrentTask.map (\k -> Just { handle = k.keyring, ids = List.map .id k.keys })
            -- Keys that don't import can't open anything: the records they sealed show as
            -- unreadable, which is what they are.
            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)


{-| A problem in words: a title, and what it means.
-}
describe : Problem -> { title : String, detail : String }
describe problem =
    case problem of
        NotADrive ->
            { title = "This isn't an ATDrive share"
            , detail = "The link is to another app's data, which this page doesn't show."
            }

        OwnerUnknown Identity.NotFound ->
            { title = "Its owner's account wasn't found"
            , detail = "The account that shared this may have been deleted."
            }

        OwnerUnknown (Identity.Invalid { message }) ->
            { title = "Its owner's account can't be read", detail = message }

        OwnerUnknown (Identity.Network { message }) ->
            { title = "Couldn't reach the directory of accounts", detail = message }

        NoKemKey ->
            { title = "Its owner's server can't share this"
            , detail = "The owner's account publishes no key to verify what its server sends (#atproto_kem). Its server may not support spaces yet."
            }

        SpaceProblem error ->
            spaceProblem error

        NoSettings ->
            spaceProblem Space.NotShared

        LinkKeyMissing ->
            { title = "This link is missing its key"
            , detail = "The share is encrypted, and its link ends with a key after #. Ask for the whole link."
            }

        Downgraded ->
            { title = "This share isn't what its link says"
            , detail = "The link is for an encrypted share, but the share is no longer encrypted. Its owner may have turned encryption off, or its server may be tampering with it, so it isn't shown."
            }

        WrongLinkKey ->
            { title = "This link no longer opens the share"
            , detail = "Its owner may have turned the link off, or the key in the link is wrong."
            }

        KeysInvalid ->
            { title = "The keys kept for this share don't open it"
            , detail = "Your drive keeps this share's keys, and they aren't keys."
            }

        SettingsUnreadable reason ->
            { title = "This share can't be read"
            , detail = "Its settings can't be read: " ++ Readable.reasonText reason ++ "."
            }


spaceProblem : Space.Error -> { title : String, detail : String }
spaceProblem error =
    case error of
        Space.NotShared ->
            { title = "Not shared, or no longer there"
            , detail = "Its owner may have turned the link off or stopped sharing it. Its server doesn't say which."
            }

        Space.Deleted ->
            { title = "Deleted", detail = "Its owner deleted this share." }

        Space.Suspended _ ->
            { title = "Not available for now"
            , detail = "Its owner's account is suspended or deactivated. It may come back."
            }

        Space.AppNotAllowed ->
            { title = "Only other apps may read this"
            , detail = "Its owner allows only other apps to read it."
            }

        Space.Unverified { message } ->
            { title = "Its server sent something that doesn't check out"
            , detail = "What it sent couldn't be verified as its owner's, so it isn't shown (" ++ message ++ ")."
            }

        Space.Network { message } ->
            { title = "Couldn't reach its owner's server", detail = message }

        Space.Failed { message } ->
            { title = "Its owner's server refused", detail = message }
