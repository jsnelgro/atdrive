module Drive.Home exposing
    ( Home, Source, Problem(..)
    , open, source, describe, mountedSpaces
    , homeSpace
    )

{-| The signed-in account's drive, as `JoinedDrive` lays it out in the Swift client: the home
drive (the personal space `at://<did>/space/app.atdrive.drive/default`), with the spaces mounted
in it (shares yours and other people's) as folders.

A mount's nodes are `<mount>/<rkey>` (`NodeID`). A mount that can't be read is held (its folder
says why), never taken for empty. Read-only here: a plain home drive, read through the account's
own PDS; mounts through it too when they're the account's own, or with a credential when they're
someone else's (a member's, traded for a delegation token).

@docs Home, Source, Problem
@docs open, source, describe, mountedSpaces
@docs homeSpace

-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Records as Records
import Drive.Share as Share
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Json.Decode as Decode
import Service.Identity as Identity
import Service.Space as Space


type alias Home =
    { did : String
    , handle : Maybe String
    , pds : String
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
    | Encrypted
    | Broken Share.Problem


homeSpace : String -> String
homeSpace did =
    "at://" ++ did ++ "/space/app.atdrive.drive/default"


open : String -> ConcurrentTask Problem Home
open did =
    Identity.resolveDid { did = did }
        |> ConcurrentTask.mapError OwnerUnknown
        |> ConcurrentTask.andThen
            (\me ->
                Space.openOwn { space = homeSpace did }
                    |> ConcurrentTask.andThen
                        (\own ->
                            Space.readRepo { session = own.session, repo = did, kemKey = Nothing }
                                |> ConcurrentTask.map (\repo -> ( own.session, Just repo.records ))
                                |> ConcurrentTask.onError
                                    (\error ->
                                        case error of
                                            Space.NotShared ->
                                                -- No home drive yet (it's made by the first upload).
                                                ConcurrentTask.succeed ( own.session, Nothing )

                                            _ ->
                                                ConcurrentTask.fail error
                                    )
                        )
                    |> ConcurrentTask.mapError Unreadable
                    |> ConcurrentTask.andThen
                        (\( session, records ) ->
                            case records of
                                Nothing ->
                                    ConcurrentTask.succeed
                                        { did = did
                                        , handle = verifiedHandle me
                                        , pds = me.pds
                                        , declined = []
                                        , tree = Tree.fromNodes [] []
                                        , held = Dict.empty
                                        , home = { session = session, repo = did }
                                        , mounts = Dict.empty
                                        }

                                Just stored ->
                                    if isSealed stored then
                                        -- Read with the drive's keys, as a device of it: #102.
                                        ConcurrentTask.fail Encrypted

                                    else
                                        Share.readSpace { space = homeSpace did, linkKey = Nothing, mustBeEncrypted = False } stored
                                            |> ConcurrentTask.mapError Broken
                                            |> ConcurrentTask.andThen (\opened -> withMounts did me session opened.tree)
                                            |> ConcurrentTask.map (\home -> { home | declined = declinedShares stored })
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
isSealed : List Records.Stored -> Bool
isSealed records =
    records
        |> List.filter (\r -> r.collection == "app.atdrive.settings" && r.rkey == "self")
        |> List.any (\r -> Decode.decodeValue (Decode.field "sealed" Decode.value) r.value |> Result.toMaybe |> (/=) Nothing)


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
                            { space = info.space, linkKey = info.linkKey, mustBeEncrypted = info.encrypted }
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


{-| The shares this account declined (`app.atdrive.declined`, plain in a plain drive).
-}
declinedShares : List Records.Stored -> List String
declinedShares =
    List.filter (\r -> r.collection == "app.atdrive.declined")
        >> List.filterMap (.value >> Decode.decodeValue (Decode.field "space" Decode.string) >> Result.toMaybe)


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

        Encrypted ->
            { title = "Your drive is encrypted"
            , detail = "This browser isn't one of its devices, so it can't read it. Approving a browser as a device isn't available yet."
            }

        Broken error ->
            Share.describe error
