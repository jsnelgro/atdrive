module Drive.Home exposing
    ( Home, Source, Problem(..), Action(..)
    , open, act, source, describe, mountedSpaces
    , homeSpace
    )

{-| The signed-in account's drive, as `JoinedDrive` lays it out in the Swift client: the home
drive (the personal space `at://<did>/space/app.atdrive.drive/default`), with the spaces mounted
in it (shares yours and other people's) as folders.

A mount's nodes are `<mount>/<rkey>` (`NodeID`). A mount that can't be read is held (its folder
says why), never taken for empty. Read-only here: the home drive is read through the account's
own PDS, and if it's encrypted, with the keys wrapped for this browser as one of its devices
(`Drive.Device`); mounts through it too when they're the account's own, or with a credential
when they're someone else's (a member's, traded for a delegation token).

@docs Home, Source, Problem, Action
@docs open, act, source, describe, mountedSpaces
@docs homeSpace

-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Device as Device
import Drive.Keys as Keys
import Drive.Readable exposing (Keys)
import Drive.Records as Records
import Drive.Share as Share
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Json.Decode as Decode
import Service.Device
import Service.Identity as Identity
import Service.Space as Space


type alias Home =
    { did : String
    , handle : Maybe String
    , pds : String
    , encrypted : Bool
    , declined : List String
    , tree : Tree
    , held : Dict String String
    , home : Source
    , mounts : Dict String Source
    }


{-| Where a node's chunks are read from: a session, and the repo.
-}
type alias Source =
    { session : String
    , repo : String
    }


type Problem
    = OwnerUnknown Identity.Error
    | Unreadable Space.Error
    | Locked Device.Locked
    | Broken Share.Problem


homeSpace : String -> String
homeSpace did =
    "at://" ++ did ++ "/space/app.atdrive.drive/default"


{-| The account's own repo in its home drive, through its PDS; `Nothing` if it has none yet
(it's made by the first upload).
-}
readHome : String -> ConcurrentTask Space.Error ( String, Maybe (List Records.Stored) )
readHome did =
    Space.openOwn { space = homeSpace did }
        |> ConcurrentTask.andThen
            (\own ->
                Space.readRepo { session = own.session, repo = did, kemKey = Nothing }
                    |> ConcurrentTask.map (\repo -> ( own.session, Just repo.records ))
                    |> ConcurrentTask.onError
                        (\error ->
                            case error of
                                Space.NotShared ->
                                    ConcurrentTask.succeed ( own.session, Nothing )

                                _ ->
                                    ConcurrentTask.fail error
                        )
            )


open : String -> ConcurrentTask Problem Home
open did =
    Identity.resolveDid { did = did }
        |> ConcurrentTask.mapError OwnerUnknown
        |> ConcurrentTask.andThen
            (\me ->
                readHome did
                    |> ConcurrentTask.mapError Unreadable
                    |> ConcurrentTask.andThen
                        (\( session, records ) ->
                            case records of
                                Nothing ->
                                    ConcurrentTask.succeed
                                        { did = did
                                        , handle = verifiedHandle me
                                        , pds = me.pds
                                        , encrypted = False
                                        , declined = []
                                        , tree = Tree.fromNodes [] []
                                        , held = Dict.empty
                                        , home = { session = session, repo = did }
                                        , mounts = Dict.empty
                                        }

                                Just stored ->
                                    readDrive did stored
                                        |> ConcurrentTask.andThen
                                            (\opened ->
                                                ConcurrentTask.map2
                                                    (\declined home -> { home | declined = declined, encrypted = opened.keys.encrypted })
                                                    (declinedShares opened.keys (homeSpace did) stored)
                                                    (withMounts did me session opened.tree)
                                            )
                        )
            )


{-| The home drive's records, read: plain, or with the keys this browser holds as a device.
-}
readDrive : String -> List Records.Stored -> ConcurrentTask Problem Share.Opened
readDrive did stored =
    let
        space =
            homeSpace did
    in
    case Records.find "app.atdrive.settings" Records.settingsKey stored of
        Nothing ->
            ConcurrentTask.fail (Broken Share.NoSettings)

        Just settingsRecord ->
            if isSealed settingsRecord then
                Device.unlock { did = did, space = space } settingsRecord stored
                    |> ConcurrentTask.mapError Locked
                    |> ConcurrentTask.andThen (\keys -> Share.withSettings keys space settingsRecord stored |> ConcurrentTask.mapError Broken)

            else
                Share.readSpace { space = space, keyring = [], linkKey = Nothing, mustBeEncrypted = False } stored
                    |> ConcurrentTask.mapError Broken
                    |> ConcurrentTask.andThen (\opened -> stillPlain did opened.keys |> ConcurrentTask.map (\_ -> opened))


{-| A drive this browser held the keys of, now plain: believed only if its settings publish
those keys (`retiredKeys`), which its devices do when they turn encryption off, and its server,
which never had them, can't. Then what this browser trusted there is forgotten.
-}
stillPlain : String -> Keys -> ConcurrentTask Problem ()
stillPlain did keys =
    let
        space =
            homeSpace did
    in
    Service.Device.trust { did = did, space = space }
        |> ConcurrentTask.andThen
            (\trust ->
                case trust of
                    Just { knownKeys } ->
                        if List.isEmpty knownKeys then
                            ConcurrentTask.succeed ()

                        else
                            Device.retiredFingerprints keys
                                |> ConcurrentTask.andThen
                                    (\published ->
                                        if List.all (\k -> List.member k published) knownKeys then
                                            Service.Device.saveTrust { did = did, space = space, trust = Keys.empty }

                                        else
                                            ConcurrentTask.fail (Broken Share.Downgraded)
                                    )

                    Nothing ->
                        ConcurrentTask.succeed ()
            )


{-| What the user does about a locked drive.
-}
type Action
    = RequestApproval
    | ConfirmApproval String
    | UseRecoveryKey String


{-| Does it, then opens the drive again. If it failed, the drive is still locked, and the lock
says why (`problem`).
-}
act : String -> Action -> ConcurrentTask Problem Home
act did action =
    let
        space =
            homeSpace did

        doing =
            case action of
                RequestApproval ->
                    Device.request { did = did, space = space }

                ConfirmApproval sender ->
                    Device.confirm { did = did, space = space, sender = sender }

                UseRecoveryKey key ->
                    readHome did
                        |> ConcurrentTask.mapError (\_ -> "Couldn't read your drive.")
                        |> ConcurrentTask.andThen
                            (\( _, records ) ->
                                case records of
                                    Just stored ->
                                        case Records.find "app.atdrive.settings" Records.settingsKey stored of
                                            Just settingsRecord ->
                                                Device.recover { did = did, space = space, recoveryKey = key } settingsRecord stored

                                            Nothing ->
                                                ConcurrentTask.fail "Your drive has no settings."

                                    Nothing ->
                                        ConcurrentTask.fail "You have no drive yet."
                            )
    in
    doing
        |> ConcurrentTask.map (\_ -> Nothing)
        |> ConcurrentTask.onError (Just >> ConcurrentTask.succeed)
        |> ConcurrentTask.andThen
            (\failed ->
                open did
                    |> ConcurrentTask.mapError
                        (\problem ->
                            case problem of
                                Locked locked ->
                                    Locked { locked | problem = failed }

                                _ ->
                                    problem
                        )
            )


verifiedHandle : Identity.ResolveDidResult -> Maybe String
verifiedHandle identity =
    if identity.handleVerified then
        identity.handle

    else
        Nothing


{-| Whether the drive's settings are sealed: an encrypted drive.
-}
isSealed : Records.Stored -> Bool
isSealed settingsRecord =
    Decode.decodeValue (Decode.field "sealed" Decode.value) settingsRecord.value |> Result.toMaybe |> (/=) Nothing


type alias Mounted =
    { id : String
    , result : Result String ( Source, List Node )
    }


{-| Opens every mount in the home tree, at once, and joins what they hold into it.
-}
withMounts : String -> Identity.ResolveDidResult -> String -> Tree -> ConcurrentTask Problem Home
withMounts did me session home =
    let
        mountNodes =
            Dict.values home.nodes |> List.filter (\n -> n.kind == Mount)
    in
    mountNodes
        |> List.map
            (\node ->
                case node.mount of
                    Just info ->
                        openMount did info
                            |> ConcurrentTask.map (\r -> { id = node.id, result = r })

                    Nothing ->
                        ConcurrentTask.succeed { id = node.id, result = Err "it doesn't say what it mounts" }
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map
            (\mounted ->
                let
                    joined =
                        List.concatMap
                            (\m ->
                                case m.result of
                                    Ok ( _, nodes ) ->
                                        List.map (inMount m.id) nodes

                                    Err _ ->
                                        []
                            )
                            mounted
                in
                { did = did
                , handle = verifiedHandle me
                , pds = me.pds
                , encrypted = False
                , declined = []
                , tree = Tree.fromNodes (Dict.values home.nodes ++ joined) home.unreadable
                , held =
                    mounted
                        |> List.filterMap
                            (\m ->
                                case m.result of
                                    Err why ->
                                        Just ( m.id, why )

                                    Ok _ ->
                                        Nothing
                            )
                        |> Dict.fromList
                , home = { session = session, repo = did }
                , mounts =
                    mounted
                        |> List.filterMap (\m -> Result.toMaybe m.result |> Maybe.map (\( src, _ ) -> ( m.id, src )))
                        |> Dict.fromList
                }
            )


{-| A mounted space's node, under the mount: `<mount>/<rkey>`, its top level in the mount's
folder. A mount inside a mount stays closed: it shows, but isn't opened here.
-}
inMount : String -> Node -> Node
inMount mount node =
    { node
        | id = mount ++ "/" ++ node.id
        , parent = Just (Maybe.map (\p -> mount ++ "/" ++ p) node.parent |> Maybe.withDefault mount)
        , mount = Nothing
    }


{-| A mounted space, read: yours through your PDS, someone else's with a member's credential.
Never fails: why it can't be read is the mount's problem, shown on its folder.
-}
openMount : String -> Tree.MountInfo -> ConcurrentTask x (Result String ( Source, List Node ))
openMount did info =
    let
        owner =
            String.dropLeft 5 info.space |> String.split "/" |> List.head |> Maybe.withDefault ""

        read session kemKey =
            Space.readRepo { session = session, repo = owner, kemKey = kemKey }
                |> ConcurrentTask.mapError Share.SpaceProblem
                |> ConcurrentTask.andThen
                    (\repo ->
                        Share.readSpace
                            { space = info.space, keyring = info.keyring, linkKey = info.linkKey, mustBeEncrypted = info.encrypted }
                            repo.records
                    )
                |> ConcurrentTask.map (\opened -> ( { session = session, repo = owner }, Dict.values opened.tree.nodes ))

        reading =
            if owner == did then
                Space.openOwn { space = info.space }
                    |> ConcurrentTask.mapError Share.SpaceProblem
                    |> ConcurrentTask.andThen (\own -> read own.session Nothing)

            else
                Identity.resolveDid { did = owner }
                    |> ConcurrentTask.mapError Share.OwnerUnknown
                    |> ConcurrentTask.andThen
                        (\them ->
                            case them.kemKey of
                                Nothing ->
                                    ConcurrentTask.fail Share.NoKemKey

                                Just kemKey ->
                                    Space.connect { space = info.space, pds = them.pds, delegated = Just True }
                                        |> ConcurrentTask.mapError Share.SpaceProblem
                                        |> ConcurrentTask.andThen (\connected -> read connected.session (Just kemKey))
                        )
    in
    reading
        |> ConcurrentTask.map Ok
        |> ConcurrentTask.onError (\problem -> ConcurrentTask.succeed (Err (Share.describe problem).detail))


{-| The shares this account declined (`app.atdrive.declined`, sealed in an encrypted drive).
-}
declinedShares : Keys -> String -> List Records.Stored -> ConcurrentTask x (List String)
declinedShares keys space =
    List.filter (\r -> r.collection == "app.atdrive.declined")
        >> List.map (Records.readValue keys space (Decode.field "space" Decode.string))
        >> ConcurrentTask.batch
        >> ConcurrentTask.map (List.filterMap Result.toMaybe)


{-| The spaces mounted anywhere in the drive.
-}
mountedSpaces : Home -> List String
mountedSpaces home =
    Dict.values home.tree.nodes |> List.filterMap (.mount >> Maybe.map .space)


{-| Where a node of the home tree is read from.
-}
source : Home -> String -> Source
source home id =
    case String.split "/" id of
        mount :: _ :: _ ->
            Dict.get mount home.mounts |> Maybe.withDefault home.home

        _ ->
            home.home


describe : Problem -> { title : String, detail : String }
describe problem =
    case problem of
        OwnerUnknown error ->
            Share.describe (Share.OwnerUnknown error)

        Unreadable error ->
            Share.describe (Share.SpaceProblem error)

        Locked _ ->
            { title = "Your drive is encrypted"
            , detail = "This browser isn't one of its devices yet."
            }

        Broken error ->
            Share.describe error
