module OfflineTest exposing (suite)

import Drive.Offline as Offline exposing (gib)
import Drive.Tree as Tree exposing (Kind(..), Node)
import Expect
import Set
import Test exposing (Test, describe, test)


node : String -> Maybe String -> Kind -> List String -> Node
node id parent kind cids =
    { id = id
    , name = id
    , parent = parent
    , kind = kind
    , size = Nothing
    , sha256 = Nothing
    , createdAt = Nothing
    , modifiedAt = Nothing
    , chunks = List.map (\c -> { cid = c, size = 1, id = Nothing }) cids
    , mount = Nothing
    }


tree : Tree.Tree
tree =
    Tree.fromNodes
        [ node "trip" Nothing Folder []
        , node "photos" (Just "trip") Folder []
        , node "map" (Just "trip") File [ "m1", "m2" ]
        , node "beach" (Just "photos") File [ "b1" ]
        , node "todo" Nothing File [ "t1" ]
        , node "empty" Nothing File []
        ]
        []


suite : Test
suite =
    describe "Offline"
        [ describe "limits"
            [ test "leave room for the rest of the origin's storage" <|
                \_ ->
                    Offline.limits { quota = Just (10 * gib), usage = Just (3 * gib), cached = gib }
                        |> Expect.equal { total = floor (toFloat (8 * gib) * 0.8), recent = 2 * gib }
            , test "keep what's only recently read to half, at most" <|
                \_ ->
                    Offline.limits { quota = Just (2 * gib), usage = Just 0, cached = 0 }
                        |> .recent
                        |> Expect.equal (floor (toFloat (2 * gib) * 0.4))
            , test "work in sizes past 32 bits" <|
                \_ ->
                    Offline.limits { quota = Just (500 * gib), usage = Nothing, cached = 0 }
                        |> Expect.equal { total = 400 * gib, recent = 2 * gib }
            , test "take a browser that won't say as having 1 GiB" <|
                \_ ->
                    Offline.limits { quota = Nothing, usage = Nothing, cached = 0 }
                        |> .total
                        |> Expect.equal (floor (toFloat gib * 0.8))
            , test "are never negative" <|
                \_ ->
                    Offline.limits { quota = Just gib, usage = Just (3 * gib), cached = 0 }
                        |> Expect.equal { total = 0, recent = 0 }
            ]
        , test "a folder kept offline keeps everything in it" <|
            \_ ->
                ( Offline.keptBy (Set.fromList [ "trip" ]) tree "beach"
                , Offline.keptBy (Set.fromList [ "trip", "beach" ]) tree "beach"
                , Offline.keptBy (Set.fromList [ "trip" ]) tree "todo"
                )
                    |> Expect.equal ( Just "trip", Just "beach", Nothing )
        , test "the files kept offline" <|
            \_ ->
                ( Offline.keptFiles (Set.fromList [ "trip", "todo" ]) tree |> List.map .id |> List.sort
                , Offline.keptFiles Set.empty tree
                )
                    |> Expect.equal ( [ "beach", "map", "todo" ], [] )
        , test "a file opens offline once every chunk is here" <|
            \_ ->
                Offline.available (Set.fromList [ "m1", "b1" ]) tree
                    |> List.sort
                    |> Expect.equal [ "beach", "empty" ]
        ]
