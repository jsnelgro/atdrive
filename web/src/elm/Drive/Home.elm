module Drive.Home exposing
    ( Home, Source, Writable, Problem(..), Action(..)
    , build, act, source, describe, mountedSpaces
    , homeSpace, ownerOf
    )

{-| The signed-in account's drive, as `JoinedDrive` lays it out in the Swift client: the home
drive (the personal space `at://<did>/space/app.atdrive.drive/default`), with the spaces mounted
in it (shares yours and other people's) as folders.

A mount's nodes are `<mount>/<rkey>` (`NodeID`). A mount that can't be read is held (its folder
says why), never taken for empty. The home drive is read through the account's own PDS, and if
it's encrypted, with the keys wrapped for this browser as one of its devices (`Drive.Device`);
mounts through it too when they're the account's own, or with a credential when they're someone
else's (a member's, traded for a delegation token). The account's own spaces keep what writing to
them needs (`writable`, for `Drive.Upload`); someone else's are read-only.

It's built from what's kept here (`Drive.Sync`), so it opens offline: syncing is the worker's.

@docs Home, Source, Writable, Problem, Action
@docs build, act, source, describe, mountedSpaces
@docs homeSpace, ownerOf

-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Device as Device
import Drive.Keys as Keys
import Drive.Readable exposing (Keys)
import Drive.Records as Records
import Drive.Share as Share
import Drive.Spaces as Spaces
import Drive.Sync exposing (Kept)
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
    , spaceFiles : Dict String Spaces.File
    , partial : Dict String String
    , writable : Dict String Writable
    }


{-| A space of the account's own, as read: what writing to it needs (its keys, and so its mode),
and whether it's a shared file rather than a folder (`settings.file`). By space address: the home
drive, and the account's own shares mounted in it. Someone else's shares are read-only here, as in
the Swift client.
-}
type alias Writable =
    { keys : Keys
    , isFile : Bool
    }


{-| Where a node's chunks are read from: the space, and the repo in it. (The session to read
it with is the worker's: `Drive.Sync.target`.)
-}
type alias Source =
    { space : String
    , repo : String
    }


type Problem
    = OwnerUnknown Identity.Error
    | Unreadable String
    | Locked Device.Locked
    | Broken Share.Problem


homeSpace : String -> String
homeSpace did =
    "at://" ++ did ++ "/space/app.atdrive.drive/default"


{-| The space a mount (or any space address) belongs to: its authority.
-}
ownerOf : String -> String
ownerOf spaceUri =
    String.dropLeft 5 spaceUri |> String.split "/" |> List.head |> Maybe.withDefault ""


{-| What the drive is built from: who you are (what's known of it), each space as kept here
(by address), and the spaces that are held (and why). No home space kept: the drive is empty
(it's made by the first upload). `spaces`: the Spaces folder, while it's on and has been read.
-}
type alias Parts =
    { did : String
    , me : Maybe Identity.ResolveDidResult
    , kept : Dict String Kept
    , held : Dict String String
    , spaces : Maybe Spaces.Snapshot
    }


{-| Builds the drive from what's kept: the home drive's records read (plain, or with this
browser's keys as a device), and every mount's, joined in. Nothing here goes over the network.
-}
build : Parts -> ConcurrentTask Problem Home
build parts =
    let
        space =
            homeSpace parts.did

        homeSource =
            { space = space, repo = parts.did }

        empty =
            { did = parts.did
            , handle = Maybe.andThen verifiedHandle parts.me
            , pds = Maybe.map .pds parts.me |> Maybe.withDefault ""
            , encrypted = False
            , declined = []
            , tree = Tree.fromNodes [] []
            , held = Dict.empty
            , home = homeSource
            , mounts = Dict.empty
            , spaceFiles = Dict.empty
            , partial = Dict.empty
            , writable = Dict.empty
            }
    in
    (case
        Dict.get space parts.kept
            |> Maybe.andThen
                (\k ->
                    if List.isEmpty k.records then
                        Nothing

                    else
                        Just k
                )
     of
        Nothing ->
            ConcurrentTask.succeed empty

        Just kept ->
            readDrive parts.did kept.records
                |> ConcurrentTask.andThen
                    (\opened ->
                        ConcurrentTask.map2
                            (\declined mounts ->
                                { empty
                                    | declined = declined
                                    , encrypted = opened.keys.encrypted
                                    , tree = Tree.fromNodes (Dict.values opened.tree.nodes ++ mounts.nodes) opened.tree.unreadable
                                    , held = mounts.held
                                    , mounts = mounts.sources
                                    , writable = Dict.insert space { keys = opened.keys, isFile = False } mounts.writable
                                }
                            )
                            (declinedShares opened.keys space kept.records)
                            (withMounts parts opened.tree)
                    )
    )
        |> ConcurrentTask.map (withSpaces parts)


{-| The Spaces folder, at the top of the drive: named `Spaces`, or numbered if a folder of yours
has that name.
-}
withSpaces : Parts -> Home -> Home
withSpaces parts home =
    case parts.spaces of
        Just snapshot ->
            let
                taken =
                    Tree.children Nothing home.tree |> List.map .name

                name =
                    List.range 2 (List.length taken + 2)
                        |> List.map (\n -> "Spaces (" ++ String.fromInt n ++ ")")
                        |> (::) "Spaces"
                        |> List.filter (\n -> not (List.member n taken))
                        |> List.head
                        |> Maybe.withDefault "Spaces"

                folder =
                    Spaces.view { did = parts.did, name = name } snapshot
            in
            { home
                | tree = Tree.fromNodes (Dict.values home.tree.nodes ++ folder.nodes) home.tree.unreadable
                , held = Dict.union folder.held home.held
                , spaceFiles = folder.files
                , partial = folder.partial
            }

        Nothing ->
            home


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


{-| Does it, with the home drive's records as kept. `Nothing` if it worked; otherwise why not.
The drive is built again after (from its records synced again, which hold what changed).
-}
act : String -> List Records.Stored -> Action -> ConcurrentTask x (Maybe String)
act did stored action =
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
                    case Records.find "app.atdrive.settings" Records.settingsKey stored of
                        Just settingsRecord ->
                            Device.recover { did = did, space = space, recoveryKey = key } settingsRecord stored

                        Nothing ->
                            ConcurrentTask.fail "Your drive has no settings."
    in
    doing
        |> ConcurrentTask.map (\_ -> Nothing)
        |> ConcurrentTask.onError (Just >> ConcurrentTask.succeed)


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
    , space : String
    , result : Result String Share.Opened
    }


{-| Reads every mount in the home tree from what's kept of its space, and joins what they hold
into it. A mount whose space is held, or not kept yet, is held too.
-}
withMounts : Parts -> Tree -> ConcurrentTask x { nodes : List Node, held : Dict String String, sources : Dict String Source, writable : Dict String Writable }
withMounts parts home =
    Dict.values home.nodes
        |> List.filter (\n -> n.kind == Mount)
        |> List.map
            (\node ->
                case node.mount of
                    Just info ->
                        readMount parts info
                            |> ConcurrentTask.map (\r -> { id = node.id, space = info.space, result = r })

                    Nothing ->
                        ConcurrentTask.succeed { id = node.id, space = "", result = Err "It doesn't say what it mounts." }
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map
            (\mounted ->
                { nodes =
                    List.concatMap
                        (\m ->
                            case m.result of
                                Ok opened ->
                                    List.map (inMount m.id) (Dict.values opened.tree.nodes)

                                Err _ ->
                                    []
                        )
                        mounted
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
                , sources =
                    mounted
                        |> List.map (\m -> ( m.id, { space = m.space, repo = ownerOf m.space } ))
                        |> Dict.fromList
                , writable =
                    mounted
                        |> List.filterMap
                            (\m ->
                                case m.result of
                                    Ok opened ->
                                        if ownerOf m.space == parts.did then
                                            Just ( m.space, { keys = opened.keys, isFile = opened.isFile } )

                                        else
                                            Nothing

                                    Err _ ->
                                        Nothing
                            )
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


{-| A mounted space, read from what's kept of it. Never fails: why it can't be read is the
mount's problem, shown on its folder.
-}
readMount : Parts -> Tree.MountInfo -> ConcurrentTask x (Result String Share.Opened)
readMount parts info =
    case ( Dict.get info.space parts.held, Dict.get info.space parts.kept ) of
        ( Just why, _ ) ->
            ConcurrentTask.succeed (Err why)

        ( Nothing, Just kept ) ->
            Share.readSpace
                { space = info.space, keyring = info.keyring, linkKey = info.linkKey, mustBeEncrypted = info.encrypted }
                kept.records
                |> ConcurrentTask.map Ok
                |> ConcurrentTask.onError (\problem -> ConcurrentTask.succeed (Err (Share.describe problem).detail))

        ( Nothing, Nothing ) ->
            ConcurrentTask.succeed (Err "Not synced yet: it shows once this browser has reached its server.")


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

        Unreadable why ->
            { title = "Your drive can't be read", detail = why }

        Locked _ ->
            { title = "Your drive is encrypted"
            , detail = "This browser isn't one of its devices yet."
            }

        Broken error ->
            Share.describe error
