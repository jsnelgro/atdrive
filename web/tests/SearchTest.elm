module SearchTest exposing (suite)

import Dict
import Drive.Search as Search exposing (Criteria)
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Expect
import Test exposing (Test, describe, test)


node : String -> String -> Maybe String -> Kind -> Maybe Int -> Maybe String -> Node
node id name parent kind size modified =
    { id = id, name = name, parent = parent, kind = kind, size = size, sha256 = Nothing, createdAt = Nothing, modifiedAt = modified, chunks = [], mount = Nothing }


nodes : List Node
nodes =
    [ node "docs" "Docs" Nothing Folder Nothing Nothing
    , node "report" "Annual report 2026.pdf" (Just "docs") File (Just 2000000) (Just "2026-12-08T00:00:00Z")
    , node "cafe" "Café menu.PNG" (Just "docs") File (Just 300000) (Just "2026-11-01T00:00:00Z")
    , node "zip" "backup.tar.gz" Nothing File (Just 3000000000) (Just "2025-01-01T00:00:00Z")
    , node "mine" "Shared by me" Nothing Mount Nothing Nothing
    , node "mine/a" "plans.md" (Just "mine") File (Just 10) Nothing
    , node "bobs" "From Bob" Nothing Mount Nothing Nothing
    , node "bobs/b" "soup.mp4" (Just "bobs") File (Just 50000000) Nothing
    ]


tree : Tree
tree =
    Tree.fromNodes nodes []


{-| 2026-12-09T00:00:00Z
-}
now : Int
now =
    1796774400000


context : Search.Context
context =
    { now = now
    , me = Just "did:plc:me"
    , owners = Dict.fromList [ ( "mine", "did:plc:me" ), ( "bobs", "did:plc:bob" ) ]
    , offline = \n -> n.id == "cafe"
    }


passing : Criteria -> List String
passing criteria =
    nodes |> List.filter (Search.matches context criteria) |> List.map .id


none : Criteria
none =
    Search.none


suite : Test
suite =
    describe "Search"
        [ test "a name's words: lower case, accents off, split at punctuation" <|
            \_ -> Search.words "Café menu.PNG (v2)—final" |> Expect.equal [ "cafe", "menu", "png", "v2", "final" ]
        , test "every word typed starts a word of the name" <|
            \_ ->
                Expect.all
                    [ \_ -> Search.nameMatches [ "ann", "rep" ] "Annual report 2026.pdf" |> Expect.equal True
                    , \_ -> Search.nameMatches [ "port" ] "Annual report 2026.pdf" |> Expect.equal False
                    , \_ -> Search.nameMatches [ "cafe" ] "Café menu.PNG" |> Expect.equal True
                    , \_ -> Search.nameMatches [ "2026", "pdf" ] "Annual report 2026.pdf" |> Expect.equal True
                    ]
                    ()
        , test "by name, without the index: the name itself first, then names it starts" <|
            \_ ->
                Search.byName "plans"
                    [ node "1" "old plans.md" Nothing File Nothing Nothing
                    , node "2" "plans" Nothing File Nothing Nothing
                    , node "3" "plans.md" Nothing File Nothing Nothing
                    , node "4" "nothing" Nothing File Nothing Nothing
                    ]
                    |> Expect.equal [ "2", "3", "1" ]
        , test "nothing typed finds nothing by name" <|
            \_ -> Search.byName "  ()" nodes |> Expect.equal []
        , test "nothing set is no search" <|
            \_ ->
                Expect.all
                    [ \_ -> Search.isActive none |> Expect.equal False
                    , \_ -> Search.isActive { none | text = " (" } |> Expect.equal False
                    , \_ -> Search.isActive { none | text = "a" } |> Expect.equal True
                    , \_ -> Search.isActive { none | offline = True } |> Expect.equal True
                    ]
                    ()
        , test "kinds" <|
            \_ ->
                Expect.all
                    [ \_ -> passing { none | kind = Just Search.Folders } |> Expect.equal [ "docs", "mine", "bobs" ]
                    , \_ -> passing { none | kind = Just Search.Documents } |> Expect.equal [ "report", "mine/a" ]
                    , \_ -> passing { none | kind = Just Search.Images } |> Expect.equal [ "cafe" ]
                    , \_ -> passing { none | kind = Just Search.Archives } |> Expect.equal [ "zip" ]
                    , \_ -> passing { none | kind = Just Search.Videos } |> Expect.equal [ "bobs/b" ]
                    ]
                    ()
        , test "modified within, and no date passes none" <|
            \_ ->
                Expect.all
                    [ \_ -> passing { none | modified = Just Search.PastDay } |> Expect.equal [ "report" ]
                    , \_ -> passing { none | modified = Just Search.PastMonth } |> Expect.equal [ "report" ]
                    , \_ -> passing { none | modified = Just Search.PastYear } |> Expect.equal [ "report", "cafe" ]
                    ]
                    ()
        , test "sizes: files only" <|
            \_ ->
                Expect.all
                    [ \_ -> passing { none | size = Just Search.Small } |> Expect.equal [ "cafe", "mine/a" ]
                    , \_ -> passing { none | size = Just Search.Medium } |> Expect.equal [ "report", "bobs/b" ]
                    , \_ -> passing { none | size = Just Search.Huge } |> Expect.equal [ "zip" ]
                    ]
                    ()
        , test "shared with me, and by me: the mount and what's in it" <|
            \_ ->
                Expect.all
                    [ \_ -> passing { none | shared = Just Search.WithMe } |> Expect.equal [ "bobs", "bobs/b" ]
                    , \_ -> passing { none | shared = Just Search.ByMe } |> Expect.equal [ "mine", "mine/a" ]
                    , \_ -> List.filter (Search.matches { context | me = Nothing } { none | shared = Just Search.ByMe }) nodes |> Expect.equal []
                    ]
                    ()
        , test "available offline" <|
            \_ -> passing { none | offline = True } |> Expect.equal [ "cafe" ]
        , test "filters together" <|
            \_ -> passing { none | kind = Just Search.Documents, shared = Just Search.ByMe } |> Expect.equal [ "mine/a" ]
        , test "in a folder: what's below it, not the folder" <|
            \_ ->
                Expect.all
                    [ \_ -> nodes |> List.filter (Search.inScope tree (Just "docs")) |> List.map .id |> Expect.equal [ "report", "cafe" ]
                    , \_ -> nodes |> List.filter (Search.inScope tree Nothing) |> List.length |> Expect.equal (List.length nodes)
                    ]
                    ()
        , test "the address carries what's set, and reads it back" <|
            \_ ->
                let
                    criteria =
                        { text = "beach", kind = Just Search.Images, modified = Just Search.PastWeek, size = Just Search.Large, shared = Just Search.WithMe, offline = True }
                in
                Expect.all
                    [ \_ -> Search.toParams criteria |> Search.fromParams |> Expect.equal criteria
                    , \_ -> Search.toParams none |> Expect.equal []
                    , \_ -> Search.toParams { none | kind = Just Search.Audio } |> Expect.equal [ ( "kind", "audio" ) ]
                    ]
                    ()
        , test "values that aren't ours are ignored" <|
            \_ ->
                Search.fromParams [ ( "kind", "spreadsheets" ), ( "offline", "yes" ), ( "q", "x" ), ( "at", "at://…" ) ]
                    |> Expect.equal { none | text = "x" }
        ]
