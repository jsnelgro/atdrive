module TreeTest exposing (suite)

import Drive.Tree as Tree exposing (Kind(..), Node)
import Expect
import Test exposing (Test, describe, test)


node : String -> String -> Maybe String -> Kind -> Node
node id name parent kind =
    { id = id, name = name, parent = parent, kind = kind, size = Nothing, sha256 = Nothing, createdAt = Nothing, modifiedAt = Nothing, chunks = [], mount = Nothing }


names : List Node -> List String
names =
    List.map .name


suite : Test
suite =
    describe "Tree"
        [ test "lists folders first, then by name" <|
            \_ ->
                Tree.fromNodes [ node "1" "b.txt" Nothing File, node "2" "Zeta" Nothing Folder, node "3" "a.txt" Nothing File, node "4" "alpha" Nothing Folder ] []
                    |> Tree.children Nothing
                    |> names
                    |> Expect.equal [ "alpha", "Zeta", "a.txt", "b.txt" ]
        , test "puts a node whose folder is gone at the top" <|
            \_ ->
                Tree.fromNodes [ node "1" "orphan.txt" (Just "deleted") File ] []
                    |> Tree.children Nothing
                    |> names
                    |> Expect.equal [ "orphan.txt" ]
        , test "puts folders moved into each other at the top" <|
            \_ ->
                Tree.fromNodes [ node "1" "a" (Just "2") Folder, node "2" "b" (Just "1") Folder ] []
                    |> Tree.children Nothing
                    |> names
                    |> Expect.equal [ "a", "b" ]
        , test "keeps what's inside an unreadable record there" <|
            \_ ->
                Tree.fromNodes [ node "1" "inside.txt" (Just "sealed") File ] [ { id = "sealed", reason = "it's sealed with a key this link doesn't give" } ]
                    |> Tree.children Nothing
                    |> Expect.equal []
        , test "knows a node's folders" <|
            \_ ->
                Tree.fromNodes [ node "1" "a" Nothing Folder, node "2" "b" (Just "1") Folder, node "3" "c.txt" (Just "2") File ] []
                    |> Tree.ancestors "3"
                    |> names
                    |> Expect.equal [ "a", "b" ]
        ]
