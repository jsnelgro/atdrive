module Drive.Upload exposing
    ( Chosen, Target, Plan, Parent(..), PlannedFolder, PlannedFile, Change, Record, Problem(..)
    , grantsUpload, target, plan, known
    , folderChange, fileChange, continuationParts, storedSize, transactions
    , prepare, makeFolders, storeFile, problemText
    )

{-| Adding files to the drive from the browser (#106), as `Drive.upload` and `createFolder` do in
the Swift client: new files and folders only. Nothing already in the drive is changed or
deleted from here, and the session's scope allows nothing else (`oauthMetadata.ts`,
`writeScope`).

Where they go (`target`): a folder of the account's own (the home drive, or one of its own shares
mounted in it), as read here, with its keys. Someone else's shares are read-only, as in the Swift
client; the Spaces folder is read-only everywhere.

What's written (`plan`): the folders chosen, made anew, or put in a folder of the same name that's
there already; the files, each named as chosen unless its folder has that name, when it's
`name (2).ext` (two items may share a name, but it's confusing, and nothing here replaces
anything). Clutter that file browsers and editors leave around (`IgnoreSettings.defaultPatterns`)
isn't taken from a folder.

How (`storeFile`): the upload service stores the contents (cut, hashed, encrypted on an encrypted
drive, uploaded unless the drive has them), then the node and its first version are written in
one transaction, sealed on an encrypted drive, as docs/FORMAT.md says. A chunk list too long for
one record goes in `chunks` records, written first. A chunk taken as already there that the
PDS has since dropped (another device pruned the last record that had it) is uploaded, and the
write tried, once more.

@docs Chosen, Target, Plan, Parent, PlannedFolder, PlannedFile, Change, Record, Problem
@docs grantsUpload, target, plan, known
@docs folderChange, fileChange, continuationParts, storedSize, transactions
@docs prepare, makeFolders, storeFile, problemText

-}

import Codec exposing (Blob)
import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Home as Home exposing (Home)
import Drive.Readable exposing (Keys)
import Drive.Records as Records
import Drive.Spaces as Spaces
import Drive.Tree as Tree exposing (Kind(..))
import Json.Decode as Decode
import Json.Encode as Encode
import Service.Crypto as Crypto
import Service.Space as Space
import Service.Upload as Upload
import Set exposing (Set)
import Time
import Timestamp



-- THE SCOPE


{-| Whether a session's scope lets it upload: create `node`, `version` and `chunks` records in
the account's own drive spaces, and upload blobs of the type chunks are. Read from what the PDS
granted, which may name the account for `self` and put the parts in another order than asked.
-}
grantsUpload : String -> Bool
grantsUpload scope =
    let
        words =
            String.words scope

        params word =
            case String.split "?" word of
                [ _, query ] ->
                    String.split "&" query

                _ ->
                    []

        space word =
            (String.startsWith "space:app.atdrive.drive?" word || String.startsWith "space:*?" word)
                && List.member "action=create" (params word)
                && List.all
                    (\collection ->
                        List.member ("collection=" ++ collection) (params word) || List.member "collection=*" (params word)
                    )
                    [ "app.atdrive.node", "app.atdrive.version", "app.atdrive.chunks" ]

        blob word =
            List.member word [ "blob:application/octet-stream", "blob:application/*", "blob:*/*" ]
                || (String.startsWith "blob?" word && List.any (\p -> List.member p [ "accept=application/octet-stream", "accept=application/*", "accept=*/*" ]) (params word))
    in
    List.any space words && List.any blob words



-- WHERE


{-| Files the person chose (held by the upload service): their ID there, where they are in what
was chosen (`Photos/beach.jpg` for a file in a folder; its name, otherwise), size, and modification
time (ms since the epoch).
-}
type alias Chosen =
    { id : String
    , path : String
    , size : Int
    , modified : Int
    }


{-| Where an upload goes: the folder, by its ID in the joined tree (`Nothing`: the top of the
drive); the space it's in and the repo written there (the account's own); its record key in that
space (`Nothing`: the space's top); the mount it's in, if it isn't the home drive; and the space's
keys, which say how it's written.
-}
type alias Target =
    { folder : Maybe String
    , space : String
    , repo : String
    , parent : Maybe String
    , mount : Maybe String
    , keys : Keys
    }


{-| Where files dropped on a folder of the drive go, or why they can't.
-}
target : Home -> Maybe String -> Result String Target
target home folder =
    let
        inSpace space parent mount =
            if Home.ownerOf space /= home.did then
                Err "This folder is shared with you: only its owner can add to it."

            else
                case Dict.get space home.writable of
                    Nothing ->
                        Err "This folder can't be read yet, so nothing can be added to it."

                    Just writable ->
                        if writable.isFile then
                            Err "This is a shared file, not a folder."

                        else if writable.keys.converting || writable.keys.rotating then
                            Err "Its encryption is being changed on another device. Try again once that's done."

                        else if writable.keys.encrypted && writable.keys.keyring == Nothing then
                            Err "This browser doesn't have its keys."

                        else
                            Ok { folder = folder, space = space, repo = home.did, parent = parent, mount = mount, keys = writable.keys }
    in
    case folder of
        Nothing ->
            inSpace home.home.space Nothing Nothing

        Just id ->
            if Spaces.contains id then
                Err "The Spaces folder is read-only."

            else
                case ( Tree.get id home.tree, Dict.get id home.held ) of
                    ( _, Just why ) ->
                        Err why

                    ( Nothing, _ ) ->
                        Err "That folder isn't there any more."

                    ( Just node, Nothing ) ->
                        case ( node.kind, String.split "/" id ) of
                            ( File, _ ) ->
                                Err "That's a file, not a folder."

                            ( Mount, [ mount ] ) ->
                                case Dict.get mount home.mounts of
                                    Just source ->
                                        inSpace source.space Nothing (Just mount)

                                    Nothing ->
                                        Err "This folder can't be read yet, so nothing can be added to it."

                            ( Mount, _ ) ->
                                -- A mount inside a mount stays closed (`Drive.Home.inMount`).
                                Err "This folder isn't opened here."

                            ( Folder, [ rkey ] ) ->
                                inSpace home.home.space (Just rkey) Nothing

                            ( Folder, mount :: rest ) ->
                                case Dict.get mount home.mounts of
                                    Just source ->
                                        inSpace source.space (Just (String.join "/" rest)) (Just mount)

                                    Nothing ->
                                        Err "This folder can't be read yet, so nothing can be added to it."

                            ( Folder, [] ) ->
                                Err "That folder isn't there any more."



-- WHAT


{-| Where a new item goes: a folder that's there (its ID in the joined tree; `Nothing`, the top
of the drive), or one this upload makes (its path in what was chosen).
-}
type Parent
    = Existing (Maybe String)
    | Planned String


type alias PlannedFolder =
    { path : String
    , name : String
    , parent : Parent
    }


type alias PlannedFile =
    { chosen : Chosen
    , name : String
    , parent : Parent
    }


{-| What an upload writes: folders first (parents before what's in them), then files; and what
it leaves out, with why.
-}
type alias Plan =
    { folders : List PlannedFolder
    , files : List PlannedFile
    , refused : List ( Chosen, String )
    , skipped : List Chosen
    }


type alias Planning =
    { folders : List PlannedFolder
    , files : List PlannedFile
    , refused : List ( Chosen, String )
    , skipped : List Chosen
    , dirs : Dict String Parent
    , taken : Dict String (Set String)
    }


{-| Plans an upload of `chosen` into `target`'s folder of `tree` (the joined tree).
-}
plan : Tree.Tree -> Target -> List Chosen -> Plan
plan tree into chosen =
    let
        start =
            { folders = [], files = [], refused = [], skipped = [], dirs = Dict.empty, taken = Dict.empty }

        done =
            List.foldl (planOne tree (Existing into.folder)) start chosen
    in
    { folders = List.reverse done.folders
    , files = List.reverse done.files
    , refused = List.reverse done.refused
    , skipped = List.reverse done.skipped
    }


planOne : Tree.Tree -> Parent -> Chosen -> Planning -> Planning
planOne tree root chosen planning =
    let
        segments =
            String.split "/" chosen.path |> List.filter (not << String.isEmpty)

        dirs =
            List.take (List.length segments - 1) segments

        name =
            List.drop (List.length segments - 1) segments |> List.head |> Maybe.withDefault ""
    in
    if not (List.all Records.validName segments) || List.isEmpty segments then
        { planning | refused = ( chosen, "Its name can't be used in a folder." ) :: planning.refused }

    else if not (List.isEmpty dirs) && isClutter name then
        { planning | skipped = chosen :: planning.skipped }

    else
        let
            ( parent, withDirs ) =
                List.foldl (planDir tree) ( root, ( planning, "" ) ) dirs
                    |> (\( p, ( pl, _ ) ) -> ( p, pl ))

            ( unique, withName ) =
                claim tree parent name withDirs
        in
        { withName | files = { chosen = chosen, name = unique, parent = parent } :: withName.files }


{-| The folder a path's next segment names, inside `parent`: one this upload makes already, one
that's there, or a new one.
-}
planDir : Tree.Tree -> String -> ( Parent, ( Planning, String ) ) -> ( Parent, ( Planning, String ) )
planDir tree segment ( parent, ( planning, soFar ) ) =
    let
        path =
            if soFar == "" then
                segment

            else
                soFar ++ "/" ++ segment
    in
    case Dict.get path planning.dirs of
        Just known_ ->
            ( known_, ( planning, path ) )

        Nothing ->
            let
                existing =
                    case parent of
                        Existing folder ->
                            Tree.children folder tree
                                |> List.filter (\n -> n.kind == Folder && n.name == segment)
                                |> List.head

                        Planned _ ->
                            Nothing
            in
            case existing of
                Just node ->
                    ( Existing (Just node.id), ( { planning | dirs = Dict.insert path (Existing (Just node.id)) planning.dirs }, path ) )

                Nothing ->
                    let
                        ( unique, claimed ) =
                            claim tree parent segment planning
                    in
                    ( Planned path
                    , ( { claimed
                            | dirs = Dict.insert path (Planned path) claimed.dirs
                            , folders = { path = path, name = unique, parent = parent } :: claimed.folders
                        }
                      , path
                      )
                    )


{-| A name in `parent` nothing there has (`name (2).ext`, … if it's taken), and that it's taken now.
-}
claim : Tree.Tree -> Parent -> String -> Planning -> ( String, Planning )
claim tree parent name planning =
    let
        key =
            parentKey parent

        taken =
            case Dict.get key planning.taken of
                Just names ->
                    names

                Nothing ->
                    case parent of
                        Existing folder ->
                            Tree.children folder tree |> List.map .name |> Set.fromList

                        Planned _ ->
                            Set.empty

        unique =
            freeName taken name
    in
    ( unique, { planning | taken = Dict.insert key (Set.insert unique taken) planning.taken } )


parentKey : Parent -> String
parentKey parent =
    case parent of
        Existing Nothing ->
            "/"

        Existing (Just id) ->
            "/" ++ id

        Planned path ->
            "+" ++ path


{-| `name`, or if that's taken, `stem (2).ext`, `stem (3).ext`, … (the extension is what follows
the last dot, unless the name starts with it).
-}
freeName : Set String -> String -> String
freeName taken name =
    if not (Set.member name taken) then
        name

    else
        let
            ( stem, ext ) =
                case String.indexes "." name |> List.reverse |> List.head of
                    Just i ->
                        if i > 0 then
                            ( String.left i name, String.dropLeft i name )

                        else
                            ( name, "" )

                    Nothing ->
                        ( name, "" )

            candidate n =
                stem ++ " (" ++ String.fromInt n ++ ")" ++ ext

            go n =
                if Set.member (candidate n) taken then
                    go (n + 1)

                else
                    candidate n
        in
        go 2


{-| What file browsers and editors leave around (`IgnoreSettings.defaultPatterns` in the Swift
client): `.DS_Store`, `Thumbs.db`, Vim's swap files, Emacs' autosave and lock files,
LibreOffice's and Microsoft Office's lock files.
-}
isClutter : String -> Bool
isClutter name =
    let
        vimSwap =
            String.startsWith "." name
                && (case String.right 4 name |> String.toList of
                        [ '.', 's', 'w', c ] ->
                            Char.isLower c && String.length name > 4

                        _ ->
                            False
                   )
    in
    name
        == ".DS_Store"
        || name
        == "Thumbs.db"
        || vimSwap
        || (String.startsWith "#" name && String.endsWith "#" name && String.length name > 1)
        || String.startsWith ".#" name
        || String.startsWith ".~lock." name
        || String.startsWith "~$" name


{-| The CIDs of every chunk a space's records refer to (current files, history, and records this
browser can't read): the PDS keeps each while a record does, so an upload needn't send it again
(`DriveSnapshot.chunkCIDs`). Their blob refs are readable whether a record is sealed or not.
-}
known : List Records.Stored -> List String
known records =
    records
        |> List.concatMap
            (\r ->
                Decode.decodeValue (Decode.field "chunks" (Decode.list Codec.blobDecoder)) r.value
                    |> Result.map (List.map .cid)
                    |> Result.withDefault []
            )
        |> Set.fromList
        |> Set.toList



-- RECORDS


{-| A record to write, before it's stored plain or sealed: where it goes, its fields (all but the
chunks' blob refs), and the blob refs, which stay readable either way.
-}
type alias Record =
    { collection : String
    , rkey : String
    , fields : List ( String, Encode.Value )
    , chunks : Maybe (List Blob)
    }


{-| A change to one node as it's written (`Drive.NodeChange`): the node, its version, and the
`chunks` records its chunk list continues in, if it's too long for one record.
-}
type alias Change =
    { node : Record
    , version : Record
    , continuations : List Record
    }


type alias Stamp =
    { id : String
    , versionID : String
    , now : String
    , device : String
    }


{-| A new folder: its node and its `created` version.
-}
folderChange : Stamp -> { name : String, parent : Maybe String } -> Change
folderChange stamp { name, parent } =
    let
        state =
            [ ( "name", Encode.string name ) ]
                ++ optional "parent" Encode.string parent
                ++ [ ( "kind", Encode.string "folder" ), ( "createdAt", Encode.string stamp.now ) ]
    in
    { node = { collection = nodeCollection, rkey = stamp.id, fields = state ++ [ ( "version", Encode.string stamp.versionID ) ], chunks = Nothing }
    , version = { collection = versionCollection, rkey = stamp.versionID, fields = versionHead stamp ++ state, chunks = Nothing }
    , continuations = []
    }


{-| A new file, its contents stored (`Upload.Stored`; `chunkKey`: the key that named encrypted
chunks): its node and `created` version, which holds the chunk list, in `chunks` records of its
own if the list is longer than `limit` bytes as stored (`Drive.change`).
-}
fileChange :
    Stamp
    -> Int
    -> { name : String, parent : Maybe String, modified : Maybe String, contents : Upload.Stored, chunkKey : Maybe String }
    -> Change
fileChange stamp limit file =
    let
        chunks =
            file.contents.chunks

        blobs =
            List.map (\c -> { cid = c.cid, mimeType = c.mimeType, size = c.size }) chunks

        -- Every chunk encrypted, or none: a list is stored whole.
        ids part =
            if not (List.isEmpty part) && List.all (\c -> c.id /= Nothing) part then
                [ ( "chunkIDs", Encode.list Encode.string (List.filterMap .id part) ) ]
                    ++ optional "chunkKey" Encode.string file.chunkKey

            else
                []

        parts =
            continuationParts limit chunks

        state =
            [ ( "name", Encode.string file.name ) ]
                ++ optional "parent" Encode.string file.parent
                ++ [ ( "kind", Encode.string "file" )
                   , ( "size", Encode.int file.contents.size )
                   , ( "sha256", Encode.string file.contents.sha256 )
                   , ( "createdAt", Encode.string stamp.now )
                   ]
                ++ optional "modifiedAt" Encode.string file.modified

        held =
            if List.isEmpty parts then
                ids chunks

            else
                [ ( "continuations", Encode.int (List.length parts) ) ]

        listed =
            if List.isEmpty parts then
                Just blobs

            else
                Nothing
    in
    { node =
        { collection = nodeCollection
        , rkey = stamp.id
        , fields = state ++ held ++ [ ( "version", Encode.string stamp.versionID ), ( "contentsFrom", Encode.string stamp.versionID ) ]
        , chunks = listed
        }
    , version = { collection = versionCollection, rkey = stamp.versionID, fields = versionHead stamp ++ state ++ held, chunks = listed }
    , continuations =
        List.indexedMap
            (\i part ->
                { collection = chunksCollection
                , rkey = stamp.versionID ++ "-" ++ String.fromInt (i + 1)
                , fields = ids part
                , chunks = Just (List.map (\c -> { cid = c.cid, mimeType = c.mimeType, size = c.size }) part)
                }
            )
            parts
    }


versionHead : Stamp -> List ( String, Encode.Value )
versionHead stamp =
    [ ( "node", Encode.string stamp.id ), ( "change", Encode.string "created" ), ( "device", Encode.string stamp.device ) ]


optional : String -> (a -> Encode.Value) -> Maybe a -> List ( String, Encode.Value )
optional key encode =
    Maybe.map (\v -> [ ( key, encode v ) ]) >> Maybe.withDefault []


nodeCollection : String
nodeCollection =
    "app.atdrive.node"


versionCollection : String
versionCollection =
    "app.atdrive.version"


chunksCollection : String
chunksCollection =
    "app.atdrive.chunks"


{-| A chunk list cut into parts for `chunks` records of at most `limit` bytes each (as
`storedSize` counts), in order; none if the whole list fits in one record
(`Drive.continuationParts`).
-}
continuationParts : Int -> List Upload.StoredChunk -> List (List Upload.StoredChunk)
continuationParts limit chunks =
    if List.sum (List.map storedSize chunks) <= limit then
        []

    else
        let
            step chunk ( parts, part, size ) =
                let
                    added =
                        storedSize chunk
                in
                if not (List.isEmpty part) && size + added > limit then
                    ( List.reverse part :: parts, [ chunk ], added )

                else
                    ( parts, chunk :: part, size + added )

            ( done, last, _ ) =
                List.foldl step ( [], [], 0 ) chunks
        in
        List.reverse
            (if List.isEmpty last then
                done

             else
                List.reverse last :: done
            )


{-| About how many bytes a chunk adds to a stored record: its blob ref and, if it's encrypted,
its ID in the sealed part (`Drive.storedSize`).
-}
storedSize : Upload.StoredChunk -> Int
storedSize chunk =
    60
        + String.length chunk.cid
        + String.length chunk.mimeType
        + String.length (String.fromInt chunk.size)
        + (if chunk.id == Nothing then
            0

           else
            62
          )


{-| The most bytes of chunk list one record holds (`TransferOptions.chunkListLimit`).
-}
chunkListLimit : Int
chunkListLimit =
    400000


{-| The most bytes of records one transaction carries (`TransferOptions.transactionLimit`), and
the most writes (`XRPCClient.maxWrites`).
-}
transactionLimit : Int
transactionLimit =
    900000


maxWrites : Int
maxWrites =
    200



-- STORING RECORDS


{-| Records as they're stored in a space with these keys: plain, or sealed with the keyring's
newest key (`StoredRecords.store`).
-}
storedAs : Target -> List Record -> ConcurrentTask Problem (List Space.Write)
storedAs into records =
    let
        create record value =
            { action = Space.Create, collection = record.collection, rkey = record.rkey, value = Just value }

        blobs record =
            optional "chunks" (Encode.list Codec.encodeBlob) record.chunks
    in
    case ( into.keys.encrypted, into.keys.keyring ) of
        ( False, _ ) ->
            records
                |> List.map (\r -> create r (Encode.object (( "$type", Encode.string r.collection ) :: r.fields ++ blobs r)))
                |> ConcurrentTask.succeed

        ( True, Just keyring ) ->
            case List.reverse keyring.ids |> List.head of
                Just newest ->
                    Crypto.sealMany
                        { space = into.space
                        , records =
                            List.map
                                (\r -> { keyring = keyring.handle, keyID = newest, collection = r.collection, rkey = r.rkey, value = Encode.object r.fields })
                                records
                        }
                        |> ConcurrentTask.mapError (\_ -> Locked)
                        |> ConcurrentTask.map
                            (\{ sealed } ->
                                List.map2
                                    (\r s ->
                                        create r
                                            (Encode.object
                                                (( "$type", Encode.string r.collection )
                                                    :: blobs r
                                                    ++ [ ( "sealed", Encode.object [ ( "keyID", Encode.string s.keyID ), ( "sealed", Codec.encodeBytes s.sealed ) ] ) ]
                                                )
                                            )
                                    )
                                    records
                                    sealed
                            )

                Nothing ->
                    ConcurrentTask.fail Locked

        ( True, Nothing ) ->
            ConcurrentTask.fail Locked


{-| Writes split into transactions that fit (`Drive.transactions`), in order. A write too big on
its own is a transaction of its own.
-}
transactions : List Space.Write -> List (List Space.Write)
transactions writes =
    let
        step write ( done, current, size ) =
            let
                added =
                    writeSize write
            in
            if not (List.isEmpty current) && (List.length current == maxWrites || size + added > transactionLimit) then
                ( List.reverse current :: done, [ write ], added )

            else
                ( done, write :: current, size + added )

        ( all, last, _ ) =
            List.foldl step ( [], [], 0 ) writes
    in
    List.reverse
        (if List.isEmpty last then
            all

         else
            List.reverse last :: all
        )


{-| About how many bytes a write takes in an `applyWrites` request.
-}
writeSize : Space.Write -> Int
writeSize write =
    150
        + String.length write.collection
        + String.length write.rkey
        + (write.value |> Maybe.map (Encode.encode 0 >> utf8Length) |> Maybe.withDefault 0)


utf8Length : String -> Int
utf8Length =
    String.foldl
        (\c n ->
            let
                code =
                    Char.toCode c
            in
            n
                + (if code < 0x80 then
                    1

                   else if code < 0x0800 then
                    2

                   else if code < 0x00010000 then
                    3

                   else
                    4
                  )
        )
        0


{-| Writes changes: as many to a transaction as fit, each node with its version. A change whose
chunk list is in `chunks` records writes them first (until its version exists nothing names
them, so an interrupted upload leaves the drive as it was).
-}
commit : Target -> String -> Maybe String -> List Change -> ConcurrentTask Problem ()
commit into upload file changes =
    let
        together =
            List.concatMap (\c -> [ c.node, c.version ]) changes

        continued =
            List.concatMap .continuations changes
    in
    ConcurrentTask.map2 Tuple.pair (storedAs into continued) (storedAs into together)
        |> ConcurrentTask.andThen
            (\( first, then_ ) ->
                sequence
                    (List.map (apply into upload file False) (transactions first)
                        ++ List.map (apply into upload file True) (pairs then_)
                    )
            )


{-| Node and version writes in transactions that keep each pair together.
-}
pairs : List Space.Write -> List (List Space.Write)
pairs writes =
    let
        grouped =
            groupsOfTwo writes

        step pair ( done, current, size ) =
            let
                added =
                    List.sum (List.map writeSize pair)
            in
            if not (List.isEmpty current) && (List.length current + 2 > maxWrites || size + added > transactionLimit) then
                ( current :: done, pair, added )

            else
                ( done, current ++ pair, size + added )

        ( all, last, _ ) =
            List.foldl step ( [], [], 0 ) grouped
    in
    List.reverse
        (if List.isEmpty last then
            all

         else
            last :: all
        )


groupsOfTwo : List a -> List (List a)
groupsOfTwo list =
    case list of
        a :: b :: rest ->
            [ a, b ] :: groupsOfTwo rest

        [] ->
            []

        rest ->
            [ rest ]


apply : Target -> String -> Maybe String -> Bool -> List Space.Write -> ConcurrentTask Problem ()
apply into upload file final writes =
    let
        -- Check after sealing records, and again after each continuation. Only the
        -- transaction with the node and version makes the file visible.
        beforeWrite =
            case file of
                Just id ->
                    Upload.beforeWrite { upload = upload, file = id, final = final } |> ConcurrentTask.mapError NotStored

                Nothing ->
                    ConcurrentTask.succeed ()
    in
    beforeWrite
        |> ConcurrentTask.andThen
            (\_ ->
                Space.applyWrites { upload = upload, space = into.space, writes = writes }
                    |> ConcurrentTask.mapError Refused
                    |> ConcurrentTask.map (\_ -> ())
            )


sequence : List (ConcurrentTask x ()) -> ConcurrentTask x ()
sequence =
    List.foldl (\task acc -> acc |> ConcurrentTask.andThen (\_ -> task)) (ConcurrentTask.succeed ())



-- DOING IT


{-| Why an upload (or part of it) didn't happen.
-}
type Problem
    = NotStored Upload.Error
    | Refused Space.Error
    | Locked
    | KeyMissing


{-| Gets the upload service ready to store files in `target`'s space: the chunks its records
already refer to (as kept here), and, on an encrypted drive, the key that names and encrypts
chunks (the keyring's first, which also seeds where files are cut: `ChunkScheme` in the Swift
client). Returns the service's handle.
-}
prepare : Target -> List Records.Stored -> ConcurrentTask Problem String
prepare into records =
    let
        encryption =
            if into.keys.encrypted then
                into.keys.keyring
                    |> Maybe.andThen (\keyring -> List.head keyring.ids |> Maybe.map (\first -> { keyring = keyring.handle, keyID = first }))
                    |> Maybe.map (Just >> Ok)
                    |> Maybe.withDefault (Err Locked)

            else
                Ok Nothing
    in
    case encryption of
        Err problem ->
            ConcurrentTask.fail problem

        Ok how ->
            Upload.prepare { known = known records, encryption = how }
                |> ConcurrentTask.mapError
                    (\error ->
                        case error of
                            Upload.UnknownKey ->
                                KeyMissing

                            Upload.StaleLogin ->
                                NotStored Upload.Cancelled
                    )
                |> ConcurrentTask.map .upload


{-| Makes the planned folders (parents first, as `plan` lists them), in as few transactions as
fit. Returns each one's record key in the space, by its path.
-}
makeFolders : Target -> String -> List PlannedFolder -> ConcurrentTask Problem (Dict String String)
makeFolders into upload folders =
    if List.isEmpty folders then
        ConcurrentTask.succeed Dict.empty

    else
        Upload.stamp { count = 2 * List.length folders }
            |> ConcurrentTask.andThen
                (\stamp ->
                    let
                        ids =
                            List.indexedMap Tuple.pair stamp.tids |> Dict.fromList

                        tidAt i =
                            Dict.get i ids |> Maybe.withDefault ""

                        keys =
                            List.indexedMap (\i f -> ( f.path, tidAt (2 * i) )) folders |> Dict.fromList

                        changes =
                            List.indexedMap
                                (\i f ->
                                    folderChange
                                        { id = tidAt (2 * i), versionID = tidAt (2 * i + 1), now = stamp.now, device = stamp.device }
                                        { name = f.name, parent = parentIn into keys f.parent }
                                )
                                folders
                    in
                    commit into upload Nothing changes |> ConcurrentTask.map (\_ -> keys)
                )


{-| A parent's record key in the target's space (`Nothing`: the space's top).
-}
parentIn : Target -> Dict String String -> Parent -> Maybe String
parentIn into made parent =
    case parent of
        Planned path ->
            Dict.get path made

        Existing Nothing ->
            Nothing

        Existing (Just id) ->
            case into.mount of
                Just mount ->
                    if id == mount then
                        Nothing

                    else
                        Just (String.dropLeft (String.length mount + 1) id)

                Nothing ->
                    Just id


{-| Stores a file and writes its node: see the module's comment. `made`: the folders this upload
made, by path. Returns the file's record key.
-}
storeFile : Target -> String -> Dict String String -> PlannedFile -> ConcurrentTask Problem String
storeFile into upload made file =
    let
        attempt forget =
            Upload.store { upload = upload, file = file.chosen.id, forget = forget }
                |> ConcurrentTask.mapError (\e -> ( NotStored e, [] ))
                |> ConcurrentTask.andThen
                    (\contents ->
                        Upload.stamp { count = 2 }
                            |> ConcurrentTask.andThen
                                (\stamp ->
                                    case stamp.tids of
                                        [ id, versionID ] ->
                                            let
                                                change =
                                                    fileChange { id = id, versionID = versionID, now = stamp.now, device = stamp.device }
                                                        chunkListLimit
                                                        { name = file.name
                                                        , parent = parentIn into made file.parent
                                                        , modified =
                                                            if file.chosen.modified > 0 then
                                                                Just (Timestamp.toIso (Time.millisToPosix file.chosen.modified))

                                                            else
                                                                Nothing
                                                        , contents = contents
                                                        , chunkKey = into.keys.keyring |> Maybe.andThen (.ids >> List.head) |> Maybe.andThen (onlyIf into.keys.encrypted)
                                                        }
                                            in
                                            commit into upload (Just file.chosen.id) [ change ]
                                                |> ConcurrentTask.map (\_ -> id)
                                                |> ConcurrentTask.mapError (\problem -> ( problem, contents.reused ))

                                        _ ->
                                            ConcurrentTask.fail ( NotStored (Upload.Failed { message = "no record keys" }), [] )
                                )
                    )
    in
    attemptOnce attempt


onlyIf : Bool -> a -> Maybe a
onlyIf condition value =
    if condition then
        Just value

    else
        Nothing


{-| The first try, and once more if the PDS no longer had a chunk taken as known.
-}
attemptOnce : (Maybe (List String) -> ConcurrentTask ( Problem, List String ) String) -> ConcurrentTask Problem String
attemptOnce attempt =
    attempt Nothing
        |> ConcurrentTask.onError
            (\( problem, reused ) ->
                if isMissingBlob problem && not (List.isEmpty reused) then
                    attempt (Just reused) |> ConcurrentTask.mapError Tuple.first

                else
                    ConcurrentTask.fail problem
            )


{-| A record referred to a blob the PDS doesn't have (`Drive.isMissingBlob`).
-}
isMissingBlob : Problem -> Bool
isMissingBlob problem =
    case problem of
        Refused (Space.Failed { error, message }) ->
            error == Just "BlobNotFound" || String.contains "could not find blob" (String.toLower message)

        _ ->
            False


{-| A problem in words, for the list of uploads.
-}
problemText : Problem -> String
problemText problem =
    case problem of
        NotStored Upload.Gone ->
            "It can't be read any more: it was changed or deleted after it was chosen."

        NotStored Upload.Cancelled ->
            "Cancelled."

        NotStored (Upload.Network _) ->
            "Couldn't reach your server. Check the connection and try again."

        NotStored (Upload.Refused { error, message }) ->
            refusal error message

        NotStored (Upload.Failed { message }) ->
            message

        Refused (Space.Network _) ->
            "Couldn't reach your server. Check the connection and try again."

        Refused (Space.Failed { error, message }) ->
            refusal error message

        Refused Space.NotShared ->
            "Your drive wasn't found on your server."

        Refused Space.Deleted ->
            "This folder's space was deleted."

        Refused (Space.Suspended _) ->
            "Your account is suspended or deactivated."

        Refused Space.AppNotAllowed ->
            "This space doesn't allow ATDrive to write to it."

        Refused (Space.Unverified { message }) ->
            message

        Locked ->
            "This browser doesn't have the keys to write to it."

        KeyMissing ->
            "This browser no longer holds the drive's keys. Reload the page and try again."


refusal : Maybe String -> String -> String
refusal error message =
    case error of
        Just "RateLimitExceeded" ->
            "Your server's limit on uploads was reached. Try again later."

        Just "PayloadTooLarge" ->
            "Your server refused a part of it as too large."

        Just "ScopeMissingError" ->
            "This browser wasn't allowed to upload when you signed in. Sign in again to upload."

        Just "InsufficientScope" ->
            "This browser wasn't allowed to upload when you signed in. Sign in again to upload."

        _ ->
            "Your server refused: " ++ message
