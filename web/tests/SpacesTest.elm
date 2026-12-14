module SpacesTest exposing (suite)

import Dict
import Drive.Spaces as Spaces
import Drive.Tree as Tree
import Expect
import Json.Decode as Decode
import Json.Encode as Encode
import Set
import Test exposing (Test, describe, test)


alice : String
alice =
    "did:plc:alice"


bob : String
bob =
    "did:plc:bob"


board : String
board =
    "at://" ++ alice ++ "/space/my.bulletin.board/home"


bobsBoard : String
bobsBoard =
    "at://" ++ bob ++ "/space/my.bulletin.board/kitchen"


note : String -> String -> Encode.Value -> { collection : String, rkey : String, cid : String, value : Encode.Value }
note collection rkey value =
    { collection = collection, rkey = rkey, cid = "bafy" ++ rkey, value = value }


repo : String -> String -> List { collection : String, rkey : String, cid : String, value : Encode.Value } -> { space : String, repo : String, rev : String, state : String, syncedAt : Int, records : List { collection : String, rkey : String, cid : String, value : Encode.Value } }
repo space did records =
    { space = space, repo = did, rev = "r1", state = "", syncedAt = 0, records = records }


picture : Encode.Value
picture =
    Encode.object
        [ ( "$type", Encode.string "blob" )
        , ( "ref", Encode.object [ ( "$link", Encode.string "bafkreipic" ) ] )
        , ( "mimeType", Encode.string "image/png" )
        , ( "size", Encode.int 1234 )
        ]


snapshot : Spaces.Snapshot
snapshot =
    { spaces =
        Dict.fromList
            [ ( board
              , { uri = board
                , repos =
                    Dict.fromList
                        [ ( alice, repo board alice [ note "my.bulletin.note" "3khuwc4a25s27" (Encode.object [ ( "text", Encode.string "Milk" ) ]) ] )
                        , ( bob
                          , repo board
                                bob
                                [ note "my.bulletin.note"
                                    "3kbobnote2222"
                                    (Encode.object
                                        [ ( "text", Encode.string "Eggs" )
                                        , ( "createdAt", Encode.string "2026-12-01T10:00:00Z" )
                                        , ( "images", Encode.list identity [ picture, picture ] )
                                        ]
                                    )
                                , note "com.example.like" "3kbobslike222" (Encode.object [])
                                ]
                          )
                        ]
                , problem = Nothing
                }
              )
            , ( bobsBoard, { uri = bobsBoard, repos = Dict.empty, problem = Just "Its owner allows only other apps to read it." } )
            ]
    , handles = Dict.fromList [ ( bob, "bob.test" ) ]
    , titles = Dict.empty
    , problem = Nothing
    , readAt = 0
    }


suite : Test
suite =
    describe "Spaces"
        [ test "ATDrive's own spaces aren't shown; other apps' are" <|
            \_ ->
                List.map Spaces.isShown
                    [ board
                    , "at://" ++ alice ++ "/space/app.atdrive.drive/default"
                    , "at://" ++ alice ++ "/space/app.atdrive.inbox/self"
                    , "not a space"
                    ]
                    |> Expect.equal [ True, False, False, False ]
        , test "an app is named by its title, else its domain; clashes say which" <|
            \_ ->
                Spaces.appNames (Set.fromList [ "my.bulletin.board", "my.bulletin.wall", "com.atmoboards.forum" ])
                    (Dict.fromList [ ( "com.atmoboards.forum", " AtmoBoards Forum " ) ])
                    |> Expect.equal
                        (Dict.fromList
                            [ ( "my.bulletin.board", "Bulletin (board)" )
                            , ( "my.bulletin.wall", "Bulletin (wall)" )
                            , ( "com.atmoboards.forum", "AtmoBoards Forum" )
                            ]
                        )
        , test "a record type drops its app's domain, unless it's another's" <|
            \_ ->
                [ Spaces.shortName "my.bulletin.note" "my.bulletin.board", Spaces.shortName "com.example.like" "my.bulletin.board" ]
                    |> Expect.equal [ "note", "com.example.like" ]
        , test "a TID's time, to the millisecond; anything else has none" <|
            \_ ->
                [ Spaces.tidMillis "3khuwc4a25s27", Spaces.tidMillis "self", Spaces.tidMillis "zzzzzzzzzzzzz" ]
                    |> Expect.equal [ Just 1704067200123, Nothing, Nothing ]
        , test "UTF-8 sizes" <|
            \_ -> Spaces.utf8Width "aé€😀" |> Expect.equal (1 + 2 + 3 + 4)
        , test "a record's blobs, each once, wherever they are" <|
            \_ ->
                Spaces.blobsIn (Encode.object [ ( "a", Encode.list identity [ picture ] ), ( "b", Encode.object [ ( "c", picture ) ] ) ])
                    |> Expect.equal [ { cid = "bafkreipic", mimeType = Just "image/png", size = 1234 } ]
        , test "laid out by app, space and record type; others' records start with their handle" <|
            \_ ->
                let
                    folder =
                        Spaces.view { did = alice, name = "Spaces" } snapshot

                    tree =
                        Tree.fromNodes folder.nodes []

                    paths =
                        Dict.values tree.nodes
                            |> List.map (\n -> String.join "/" (List.map .name (Tree.ancestors n.id tree) ++ [ n.name ]))
                            |> List.sort
                in
                paths
                    |> Expect.equal
                        [ "Spaces"
                        , "Spaces/Bulletin"
                        , "Spaces/Bulletin/@bob.test kitchen"
                        , "Spaces/Bulletin/home"
                        , "Spaces/Bulletin/home/com.example.like"
                        , "Spaces/Bulletin/home/com.example.like/@bob.test 3kbobslike222.json"
                        , "Spaces/Bulletin/home/note"
                        , "Spaces/Bulletin/home/note/3khuwc4a25s27.json"
                        , "Spaces/Bulletin/home/note/@bob.test 3kbobnote2222.blobs"
                        , "Spaces/Bulletin/home/note/@bob.test 3kbobnote2222.blobs/bafkreipic.png"
                        , "Spaces/Bulletin/home/note/@bob.test 3kbobnote2222.json"
                        ]
        , test "a space that can't be read says why; files hold their record, or a blob to fetch" <|
            \_ ->
                let
                    folder =
                        Spaces.view { did = alice, name = "Spaces" } snapshot

                    find suffix =
                        folder.nodes |> List.filter (\n -> String.endsWith suffix n.name) |> List.head

                    record =
                        find "3khuwc4a25s27.json"

                    blob =
                        find "bafkreipic.png"
                in
                Expect.all
                    [ \_ -> Dict.values folder.held |> Expect.equal [ "Its owner allows only other apps to read it." ]
                    , \_ ->
                        record
                            |> Maybe.andThen (\n -> Dict.get n.id folder.files)
                            |> Expect.equal (Just (Spaces.Record "{\n  \"text\": \"Milk\"\n}"))
                    , \_ -> record |> Maybe.andThen .size |> Expect.equal (Just 20)
                    , \_ -> record |> Maybe.andThen .createdAt |> Expect.equal (Just "2024-01-01T00:00:00.123Z")
                    , \_ ->
                        blob
                            |> Maybe.map (\n -> ( Dict.get n.id folder.files, n.chunks, n.createdAt ))
                            |> Expect.equal
                                (Just
                                    ( Just (Spaces.Blob { space = board, repo = bob })
                                    , [ { cid = "bafkreipic", size = 1234, id = Nothing } ]
                                    , Just "2026-12-01T10:00:00.000Z"
                                    )
                                )
                    , \_ ->
                        -- A folder's date is the newest inside it.
                        folder.nodes
                            |> List.filter (\n -> n.id == Spaces.folderId)
                            |> List.map .createdAt
                            |> Expect.equal [ Just "2026-12-01T10:00:00.000Z" ]
                    , \_ -> List.all (.id >> Spaces.contains) folder.nodes |> Expect.equal True
                    ]
                    ()
        , test "a space that keeps others' records from you shows yours, and says why" <|
            \_ ->
                let
                    refusing =
                        Dict.update board (Maybe.map (\space -> { space | problem = Just "No." })) snapshot.spaces

                    folder =
                        Spaces.view { did = alice, name = "Spaces" } { snapshot | spaces = refusing }
                in
                ( Dict.get (Spaces.folderId ++ "/s|" ++ board) folder.partial, Dict.member (Spaces.folderId ++ "/s|" ++ board) folder.held )
                    |> Expect.equal ( Just "No.", False )
        , test "the folder itself says why when the spaces can't be listed" <|
            \_ ->
                Spaces.view { did = alice, name = "Spaces" } { snapshot | spaces = Dict.empty, problem = Just "Your server couldn't be reached just now." }
                    |> .held
                    |> Expect.equal (Dict.fromList [ ( Spaces.folderId, "Your server couldn't be reached just now." ) ])
        , test "kept and read back as it was" <|
            \_ ->
                Encode.encode 0 (Spaces.encode snapshot)
                    |> Decode.decodeString Spaces.decoder
                    |> Result.map (Spaces.encode >> Encode.encode 0)
                    |> Expect.equal (Ok (Encode.encode 0 (Spaces.encode snapshot)))
        ]
