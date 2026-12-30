module UploadTest exposing (suite)

import Codec
import Dict
import Drive.Readable as Readable
import Drive.Tree as Tree exposing (Kind(..))
import Drive.Upload as Upload exposing (Parent(..))
import Drive.UploadQueue as Queue
import Expect
import Json.Decode as Decode
import Json.Encode as Encode
import Lexicon.Node
import Lexicon.Version
import Service.Space as Space
import Test exposing (Test, describe, test)


node : String -> String -> Maybe String -> Kind -> Tree.Node
node id name parent kind =
    { id = id
    , name = name
    , parent = parent
    , kind = kind
    , size = Nothing
    , sha256 = Nothing
    , createdAt = Nothing
    , modifiedAt = Nothing
    , chunks = []
    , mount = Nothing
    }


{-| A drive with a file and a folder at the top, a share mounted there, and a file in the folder.
-}
tree : Tree.Tree
tree =
    Tree.fromNodes
        [ node "1" "a.txt" Nothing File
        , node "2" "Photos" Nothing Folder
        , node "3" "Shared" Nothing Mount
        , node "4" "beach.jpg" (Just "2") File
        ]
        []


top : Upload.Target
top =
    { folder = Nothing
    , space = "at://did:plc:me/space/app.atdrive.drive/default"
    , repo = "did:plc:me"
    , parent = Nothing
    , mount = Nothing
    , keys = Readable.plainDrive
    }


chosen : String -> Upload.Chosen
chosen path =
    { id = path, path = path, size = 10, modified = 0 }


stamp : { id : String, versionID : String, now : String, device : String }
stamp =
    { id = "3node", versionID = "3vers", now = "2026-12-16T04:00:00.000Z", device = "Chrome on a Mac" }


chunk : String -> Maybe String -> { cid : String, size : Int, mimeType : String, id : Maybe String }
chunk cid id =
    { cid = cid, size = 1000, mimeType = "application/octet-stream", id = id }


contents : List { cid : String, size : Int, mimeType : String, id : Maybe String } -> { chunks : List { cid : String, size : Int, mimeType : String, id : Maybe String }, size : Int, sha256 : String, reused : List String, uploaded : List String }
contents chunks =
    { chunks = chunks, size = 1000 * List.length chunks, sha256 = "abc", reused = [], uploaded = [] }


{-| A record as stored plain: its fields, and its blob refs beside them.
-}
plain : Upload.Record -> Decode.Value
plain record =
    Encode.object
        (( "$type", Encode.string record.collection )
            :: record.fields
            ++ (record.chunks |> Maybe.map (\c -> [ ( "chunks", Encode.list Codec.encodeBlob c ) ]) |> Maybe.withDefault [])
        )
        |> Encode.encode 0
        |> Decode.decodeString Decode.value
        |> Result.withDefault Encode.null


file : Upload.Change
file =
    Upload.fileChange stamp
        400000
        { name = "notes.txt", parent = Just "2", modified = Just "2026-12-01T00:00:00.000Z", contents = contents [ chunk "c1" Nothing, chunk "c2" Nothing ], chunkKey = Nothing }


suite : Test
suite =
    describe "Upload"
        [ describe "batch lifetime"
            (let
                batch =
                    Queue.start top (List.map (\id -> { chosen = chosen id, name = id, parent = Existing Nothing }) [ "a", "b" ])

                waiting =
                    Dict.singleton 1 batch
             in
             [ test "cancel before preparation returns, then release the late handle" <|
                \_ ->
                    let
                        ( none, effects ) =
                            waiting |> Queue.cancel "a" |> Tuple.first |> Queue.cancel "b"
                    in
                    Expect.equal ( Dict.empty, [], ( Dict.empty, [ "late" ] ) ) ( none, effects, Queue.ready 1 "late" Dict.empty none )
             , test "a running file owns the handle until completion, even when the remaining queue is cancelled" <|
                \_ ->
                    case Queue.ready 1 "active" Dict.empty waiting |> Tuple.first |> Queue.take 1 of
                        Nothing ->
                            Expect.fail "no running file"

                        Just job ->
                            let
                                ( active, effects ) =
                                    Queue.cancel "b" job.remaining
                            in
                            Expect.equal ( [], Nothing, Just ( Dict.empty, [ "active" ] ) ) ( effects, Queue.take 1 active, Queue.complete 1 "a" active )
             , test "a preparing batch cannot start or complete a file" <|
                \_ ->
                    Expect.equal ( Nothing, Nothing ) ( Queue.take 2 waiting, Queue.complete 1 "a" waiting )
             , test "late, duplicate and wrong-file completions cannot free a slot or retire the handle" <|
                \_ ->
                    case Queue.ready 1 "owner" Dict.empty waiting |> Tuple.first |> Queue.take 1 of
                        Nothing ->
                            Expect.fail "no running file"

                        Just first ->
                            case Queue.complete 1 "a" first.remaining |> Maybe.andThen (Tuple.first >> Queue.take 1) of
                                Nothing ->
                                    Expect.fail "no second file"

                                Just second ->
                                    Expect.equal ( Nothing, Nothing, Just ( Dict.empty, [ "owner" ] ) )
                                        ( Queue.complete 1 "b" first.remaining
                                        , Queue.complete 1 "a" second.remaining
                                        , Queue.complete 1 "b" second.remaining
                                        )
             , test "a prepared queue can retire without a completion" <|
                \_ ->
                    Queue.ready 1 "handle" Dict.empty waiting
                        |> Tuple.first
                        |> Queue.cancel "a"
                        |> Tuple.first
                        |> Queue.cancel "b"
                        |> Expect.equal ( Dict.empty, [ "handle" ] )
             ]
            )
        , describe "the scope"
            [ test "allows uploading as asked for" <|
                \_ ->
                    Upload.grantsUpload "atproto space:app.atdrive.drive?authority=*&action=read space:app.atdrive.drive?collection=app.atdrive.device&action=create&action=update space:app.atdrive.drive?collection=app.atdrive.chunks&collection=app.atdrive.node&collection=app.atdrive.version&action=create blob:application/octet-stream"
                        |> Expect.equal True
            , test "allows it as the PDS grants it: the account for self, in another order" <|
                \_ ->
                    Upload.grantsUpload "atproto blob:application/octet-stream space:app.atdrive.drive?authority=did:plc:me&collection=app.atdrive.version&collection=app.atdrive.node&collection=app.atdrive.chunks&action=create"
                        |> Expect.equal True
            , test "doesn't from a session from before (the device record only)" <|
                \_ ->
                    Upload.grantsUpload "atproto space:app.atdrive.drive?authority=*&action=read space:app.atdrive.inbox?action=read space:app.atdrive.drive?collection=app.atdrive.device&action=create&action=update"
                        |> Expect.equal False
            , test "doesn't without blobs" <|
                \_ ->
                    Upload.grantsUpload "atproto space:app.atdrive.drive?collection=app.atdrive.chunks&collection=app.atdrive.node&collection=app.atdrive.version&action=create"
                        |> Expect.equal False
            ]
        , describe "planning"
            [ test "names a file as chosen, or numbered if its folder has the name" <|
                \_ ->
                    Upload.plan tree top [ chosen "a.txt", chosen "b.txt", chosen "b.txt" ]
                        |> .files
                        |> List.map (\f -> ( f.name, f.parent ))
                        |> Expect.equal [ ( "a (2).txt", Existing Nothing ), ( "b.txt", Existing Nothing ), ( "b (2).txt", Existing Nothing ) ]
            , test "puts a folder's files in the folder of that name that's there, and makes the rest" <|
                \_ ->
                    let
                        planned =
                            Upload.plan tree top [ chosen "Photos/beach.jpg", chosen "New/sub/y.txt", chosen "New/z.txt" ]
                    in
                    Expect.all
                        [ \p -> p.folders |> Expect.equal [ { path = "New", name = "New", parent = Existing Nothing }, { path = "New/sub", name = "sub", parent = Planned "New" } ]
                        , \p ->
                            p.files
                                |> List.map (\f -> ( f.name, f.parent ))
                                |> Expect.equal [ ( "beach (2).jpg", Existing (Just "2") ), ( "y.txt", Planned "New/sub" ), ( "z.txt", Planned "New" ) ]
                        ]
                        planned
            , test "doesn't take a share for a folder: a new one gets a number" <|
                \_ ->
                    Upload.plan tree top [ chosen "Shared/x" ]
                        |> .folders
                        |> Expect.equal [ { path = "Shared", name = "Shared (2)", parent = Existing Nothing } ]
            , test "leaves out clutter in a folder, and refuses a name a folder can't hold" <|
                \_ ->
                    Upload.plan tree top [ chosen "New/.DS_Store", chosen "New/.notes.txt.swp", chosen "New/~$report.docx", chosen "New/../x", chosen ".DS_Store" ]
                        |> (\p -> ( List.map (.chosen >> .path) p.files, List.map .path p.skipped, List.map (Tuple.first >> .path) p.refused ))
                        |> Expect.equal ( [ ".DS_Store" ], [ "New/.DS_Store", "New/.notes.txt.swp", "New/~$report.docx" ], [ "New/../x" ] )
            , test "numbers a name that starts with a dot as a whole" <|
                \_ ->
                    Upload.plan (Tree.fromNodes [ node "1" ".bashrc" Nothing File ] []) top [ chosen ".bashrc" ]
                        |> .files
                        |> List.map .name
                        |> Expect.equal [ ".bashrc (2)" ]
            ]
        , describe "records"
            [ test "a file's node names its version, which holds its chunks" <|
                \_ ->
                    Decode.decodeValue Lexicon.Node.nodeDecoder (plain file.node)
                        |> Result.map (\n -> ( ( n.name, n.parent, n.kind ), ( n.size, n.version, n.contentsFrom ), ( Maybe.map (List.map .cid) n.chunks, n.chunkIDs, n.modifiedAt ) ))
                        |> Expect.equal
                            (Ok
                                ( ( Just "notes.txt", Just "2", Just "file" )
                                , ( Just 2000, Just "3vers", Just "3vers" )
                                , ( Just [ "c1", "c2" ], Nothing, Just "2026-12-01T00:00:00.000Z" )
                                )
                            )
            , test "its version is a creation by this browser, with the chunks and nothing before it" <|
                \_ ->
                    Decode.decodeValue Lexicon.Version.versionDecoder (plain file.version)
                        |> Result.map (\v -> ( ( v.node, v.change, v.device ), ( v.prev, v.contentsFrom, Maybe.map (List.map .cid) v.chunks ), ( v.name, v.sha256 ) ))
                        |> Expect.equal
                            (Ok
                                ( ( Just "3node", Just "created", Just "Chrome on a Mac" )
                                , ( Nothing, Nothing, Just [ "c1", "c2" ] )
                                , ( Just "notes.txt", Just "abc" )
                                )
                            )
            , test "encrypted chunks have their IDs, and the key that made them" <|
                \_ ->
                    Upload.fileChange stamp 400000 { name = "x", parent = Nothing, modified = Nothing, contents = contents [ chunk "c1" (Just "id1") ], chunkKey = Just "k1" }
                        |> .node
                        |> plain
                        |> Decode.decodeValue Lexicon.Node.nodeDecoder
                        |> Result.map (\n -> ( n.chunkIDs, n.chunkKey, n.parent ))
                        |> Expect.equal (Ok ( Just [ "id1" ], Just "k1", Nothing ))
            , test "an empty file has an empty chunk list" <|
                \_ ->
                    Upload.fileChange stamp 400000 { name = "x", parent = Nothing, modified = Nothing, contents = contents [], chunkKey = Just "k1" }
                        |> .node
                        |> plain
                        |> Decode.decodeValue Lexicon.Node.nodeDecoder
                        |> Result.map (\n -> ( n.chunks, n.chunkIDs, n.chunkKey ))
                        |> Expect.equal (Ok ( Just [], Nothing, Nothing ))
            , test "a chunk list too long for a record goes in chunks records of its version" <|
                \_ ->
                    let
                        change =
                            Upload.fileChange stamp
                                (Upload.storedSize (chunk "c1" (Just "id")) + 1)
                                { name = "big", parent = Nothing, modified = Nothing, contents = contents [ chunk "c1" (Just "i1"), chunk "c2" (Just "i2"), chunk "c3" (Just "i3") ], chunkKey = Just "k" }
                    in
                    Expect.all
                        [ \c ->
                            Decode.decodeValue Lexicon.Node.nodeDecoder (plain c.node)
                                |> Result.map (\n -> ( n.chunks, n.chunkIDs, ( n.continuations, n.contentsFrom ) ))
                                |> Expect.equal (Ok ( Nothing, Nothing, ( Just 3, Just "3vers" ) ))
                        , \c ->
                            Decode.decodeValue Lexicon.Version.versionDecoder (plain c.version)
                                |> Result.map (\v -> ( v.chunks, v.continuations ))
                                |> Expect.equal (Ok ( Nothing, Just 3 ))
                        , \c ->
                            c.continuations
                                |> List.map (\r -> ( r.rkey, Maybe.map (List.map .cid) r.chunks, List.map Tuple.first r.fields ))
                                |> Expect.equal
                                    [ ( "3vers-1", Just [ "c1" ], [ "chunkIDs", "chunkKey" ] )
                                    , ( "3vers-2", Just [ "c2" ], [ "chunkIDs", "chunkKey" ] )
                                    , ( "3vers-3", Just [ "c3" ], [ "chunkIDs", "chunkKey" ] )
                                    ]
                        ]
                        change
            , test "a folder's node and version" <|
                \_ ->
                    let
                        change =
                            Upload.folderChange stamp { name = "New", parent = Nothing }
                    in
                    ( Decode.decodeValue Lexicon.Node.nodeDecoder (plain change.node) |> Result.map (\n -> ( n.kind, n.version, n.chunks ))
                    , Decode.decodeValue Lexicon.Version.versionDecoder (plain change.version) |> Result.map (\v -> ( v.kind, v.change, v.chunks ))
                    )
                        |> Expect.equal ( Ok ( Just "folder", Just "3vers", Nothing ), Ok ( Just "folder", Just "created", Nothing ) )
            ]
        , describe "writing"
            [ test "at most 200 writes go in a transaction" <|
                \_ ->
                    List.repeat 450 { action = Space.Create, collection = "app.atdrive.node", rkey = "x", value = Nothing }
                        |> Upload.transactions
                        |> List.map List.length
                        |> Expect.equal [ 200, 200, 50 ]
            , test "the chunk list is cut in parts that fit" <|
                \_ ->
                    List.repeat 5 (chunk "c" Nothing)
                        |> Upload.continuationParts (2 * Upload.storedSize (chunk "c" Nothing))
                        |> List.map List.length
                        |> Expect.equal [ 2, 2, 1 ]
            , test "a list that fits isn't cut" <|
                \_ ->
                    List.repeat 5 (chunk "c" Nothing)
                        |> Upload.continuationParts 400000
                        |> Expect.equal []
            ]
        ]
