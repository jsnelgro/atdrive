module SortTest exposing (suite)

import Drive.Sort as Sort
import Drive.Tree exposing (Kind(..), Node)
import Expect
import Test exposing (Test, describe, test)


node : String -> Kind -> Maybe Int -> Maybe String -> Node
node name kind size modified =
    { id = name, name = name, parent = Nothing, kind = kind, size = size, sha256 = Nothing, createdAt = Nothing, modifiedAt = modified, chunks = [], mount = Nothing }


nodes : List Node
nodes =
    [ node "b.txt" File (Just 30) (Just "2026-12-01T00:00:00Z")
    , node "Docs" Folder Nothing Nothing
    , node "a.txt" File (Just 10) (Just "2026-12-08T00:00:00Z")
    , node "c.txt" File Nothing Nothing
    ]


names : List Node -> List String
names =
    List.map .name


suite : Test
suite =
    describe "Sort"
        [ test "by name, folders first" <|
            \_ -> Sort.sort Sort.default nodes |> names |> Expect.equal [ "Docs", "a.txt", "b.txt", "c.txt" ]
        , test "by name, reversed" <|
            \_ -> Sort.sort { key = Sort.Name, ascending = False } nodes |> names |> Expect.equal [ "Docs", "c.txt", "b.txt", "a.txt" ]
        , test "by size, missing sizes last" <|
            \_ -> Sort.sort { key = Sort.Size, ascending = True } nodes |> names |> Expect.equal [ "Docs", "a.txt", "b.txt", "c.txt" ]
        , test "by size, largest first, missing sizes still last" <|
            \_ -> Sort.sort { key = Sort.Size, ascending = False } nodes |> names |> Expect.equal [ "Docs", "b.txt", "a.txt", "c.txt" ]
        , test "dates start newest first" <|
            \_ ->
                Sort.sort (Sort.toggle Sort.Modified Sort.default) nodes
                    |> names
                    |> Expect.equal [ "Docs", "a.txt", "b.txt", "c.txt" ]
        , test "numbers in names by their value, as Finder has them" <|
            \_ ->
                [ "file 10.txt", "file 9.txt", "File 2.txt", "file 007.txt", "file 7.txt", "file.txt", "file 1a.txt" ]
                    |> List.map (\name -> node name File Nothing Nothing)
                    |> Sort.sort Sort.default
                    |> names
                    |> Expect.equal [ "file 1a.txt", "File 2.txt", "file 007.txt", "file 7.txt", "file 9.txt", "file 10.txt", "file.txt" ]
        , test "the same column again turns it around" <|
            \_ -> Sort.toggle Sort.Name Sort.default |> Expect.equal { key = Sort.Name, ascending = False }
        ]
