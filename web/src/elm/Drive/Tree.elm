module Drive.Tree exposing
    ( Tree, Node, Kind(..), Chunk, Unreadable, MountInfo
    , fromNodes, children, get, ancestors, files, isEmpty
    , kindToString, kindFromString
    )

{-| A drive's files and folders, as read (`DriveTree` in the Swift client).

Concurrent edits from different devices can leave a node whose parent was deleted, or folders
moved into each other: rather than hide those, they're shown at the top. Records that can't be
read are kept apart (`unreadable`): they exist, so they're never treated as deleted. Whatever is
inside one stays there, unreachable, since its name and place are unknown.

@docs Tree, Node, Kind, Chunk, Unreadable, MountInfo
@docs fromNodes, children, get, ancestors, files, isEmpty
@docs kindToString, kindFromString

-}

import Dict exposing (Dict)
import Set exposing (Set)


type alias Tree =
    { nodes : Dict String Node
    , unreadable : List Unreadable
    , children : Dict String (List String)
    }


type alias Node =
    { id : String
    , name : String
    , parent : Maybe String
    , kind : Kind
    , size : Maybe Int
    , sha256 : Maybe String
    , createdAt : Maybe String
    , modifiedAt : Maybe String
    , chunks : List Chunk
    , mount : Maybe MountInfo
    }


{-| Where a mount's contents are: another space (`MountInfo` in the Swift client). `keyring`: an
encrypted share of the drive's owner, its raw keys (only ever in an encrypted drive). `linkKey`:
an encrypted share opened from its link. `encrypted`: it was encrypted when mounted, so it can't
become plain.
-}
type alias MountInfo =
    { space : String
    , keyring : List String
    , linkKey : Maybe String
    , encrypted : Bool
    }


type Kind
    = File
    | Folder
    | Mount


{-| One chunk of a file: its blob as stored, and for an encrypted chunk its ID (base64), which
decrypts it.
-}
type alias Chunk =
    { cid : String
    , size : Int
    , id : Maybe String
    }


{-| A record that can't be read, and why, in words (`Drive.Readable.reasonText`).
-}
type alias Unreadable =
    { id : String
    , reason : String
    }


{-| The key `children` files the top level under.
-}
top : String
top =
    ""


fromNodes : List Node -> List Unreadable -> Tree
fromNodes nodeList unreadable =
    let
        nodes =
            Dict.fromList (List.map (\n -> ( n.id, n )) nodeList)

        unreadableIDs =
            Set.fromList (List.map .id unreadable)

        placeOf node =
            case node.parent of
                Nothing ->
                    Just top

                Just parent ->
                    if Set.member parent unreadableIDs then
                        -- Inside something unreadable: stays there, unreachable.
                        Nothing

                    else if Dict.member parent nodes && not (inCycle nodes node) then
                        Just parent

                    else
                        Just top

        childMap =
            List.foldl
                (\node acc ->
                    case placeOf node of
                        Just place ->
                            Dict.update place (\ids -> Just (node.id :: Maybe.withDefault [] ids)) acc

                        Nothing ->
                            acc
                )
                Dict.empty
                nodeList
    in
    { nodes = nodes
    , unreadable = unreadable
    , children = Dict.map (\_ ids -> sortIDs nodes ids) childMap
    }


{-| Whether following a node's parents ever comes back to it (folders moved into each other).
-}
inCycle : Dict String Node -> Node -> Bool
inCycle nodes node =
    let
        walk : Set String -> Maybe String -> Bool
        walk seen parent =
            case parent of
                Nothing ->
                    False

                Just id ->
                    if id == node.id || Set.member id seen then
                        True

                    else
                        case Dict.get id nodes of
                            Just p ->
                                walk (Set.insert id seen) p.parent

                            Nothing ->
                                False
    in
    walk Set.empty node.parent


{-| Folders first, then by name (case-insensitive), then by ID so the order is stable.
-}
sortIDs : Dict String Node -> List String -> List String
sortIDs nodes ids =
    ids
        |> List.filterMap (\id -> Dict.get id nodes)
        |> List.sortBy (\n -> ( kindRank n.kind, String.toLower n.name, n.id ))
        |> List.map .id


kindRank : Kind -> Int
kindRank kind =
    case kind of
        File ->
            1

        _ ->
            0


{-| A folder's contents (`Nothing`: the top level), in order.
-}
children : Maybe String -> Tree -> List Node
children parent tree =
    Dict.get (Maybe.withDefault top parent) tree.children
        |> Maybe.withDefault []
        |> List.filterMap (\id -> Dict.get id tree.nodes)


get : String -> Tree -> Maybe Node
get id tree =
    Dict.get id tree.nodes


{-| The folders a node is in, outermost first, as the tree shows it (an orphan is at the top).
-}
ancestors : String -> Tree -> List Node
ancestors id tree =
    let
        isChildOf parentID childID =
            Dict.get parentID tree.children
                |> Maybe.map (List.member childID)
                |> Maybe.withDefault False

        go childID acc limit =
            case Dict.get childID tree.nodes |> Maybe.andThen .parent of
                Just parentID ->
                    if limit > 0 && isChildOf parentID childID then
                        case Dict.get parentID tree.nodes of
                            Just parent ->
                                go parentID (parent :: acc) (limit - 1)

                            Nothing ->
                                acc

                    else
                        acc

                Nothing ->
                    acc
    in
    go id [] (Dict.size tree.nodes)


{-| Every file, at any depth.
-}
files : Tree -> List Node
files tree =
    Dict.values tree.nodes |> List.filter (\n -> n.kind == File)


isEmpty : Tree -> Bool
isEmpty tree =
    Dict.isEmpty tree.nodes && List.isEmpty tree.unreadable


kindToString : Kind -> String
kindToString kind =
    case kind of
        File ->
            "file"

        Folder ->
            "folder"

        Mount ->
            "mount"


kindFromString : String -> Maybe Kind
kindFromString text =
    case text of
        "file" ->
            Just File

        "folder" ->
            Just Folder

        "mount" ->
            Just Mount

        _ ->
            Nothing
