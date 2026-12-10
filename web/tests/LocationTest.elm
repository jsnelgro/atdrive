module LocationTest exposing (suite)

import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Expect
import Link
import Location
import Test exposing (Test, describe, test)
import Url


node : String -> String -> Maybe String -> Kind -> Node
node id name parent kind =
    { id = id, name = name, parent = parent, kind = kind, size = Nothing, sha256 = Nothing, createdAt = Nothing, modifiedAt = Nothing, chunks = [], mount = Nothing }


tree : Tree
tree =
    Tree.fromNodes
        [ node "p" "Photos" Nothing Folder
        , node "t" "Trip 2024" (Just "p") Folder
        , node "b" "beach & sun/2.jpg" (Just "t") File
        , node "x1" "notes.txt" Nothing File
        , node "x2" "notes.txt" Nothing File
        , node "m" "From Bob" Nothing Mount
        , node "m/r1" "soup.txt" (Just "m") File
        ]
        []


{-| Where a page's address goes in `tree`: the node's ID, and whether it got all the way.
-}
at : String -> ( Maybe String, Bool )
at address =
    case Url.fromString address of
        Just url ->
            let
                resolved =
                    Location.resolve (Location.fromUrl url) tree
            in
            ( Maybe.map .id resolved.node, resolved.found )

        Nothing ->
            ( Nothing, False )


share : String
share =
    Link.webUrl "https://atdrive.app"
        { space = { authority = "did:plc:abcdefghijklmnopqrstuvwx", spaceType = "app.atdrive.drive", key = "3fk4abcdefghijklmnopqrstuv" }
        , key = Just "wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8"
        }


suite : Test
suite =
    describe "Location"
        [ test "writes a path by name, each name encoded" <|
            \_ ->
                Location.homeUrl (Location.steps "b" tree)
                    |> Expect.equal "/#/Photos/Trip%202024/beach%20%26%20sun%2F2.jpg"
        , test "the top of the drive is its plain address" <|
            \_ ->
                Location.homeUrl [] |> Expect.equal "/"
        , test "reads back what it writes, in your drive" <|
            \_ ->
                at ("https://atdrive.app" ++ Location.homeUrl (Location.steps "b" tree))
                    |> Expect.equal ( Just "b", True )
        , test "reads back what it writes, in a share, and keeps the link" <|
            \_ ->
                let
                    address =
                        Location.shareUrl share (Location.steps "t" tree)
                in
                Expect.all
                    [ \_ -> at address |> Expect.equal ( Just "t", True )
                    , \_ -> Url.fromString address |> Maybe.andThen Link.fromUrl |> Expect.equal (Link.parse share)
                    ]
                    ()
        , test "a share's path can come before its key" <|
            \_ ->
                at "https://atdrive.app/open#at=at%3A%2F%2Fdid%3Aplc%3Aabcdefghijklmnopqrstuvwx%2Fspace%2Fapp.atdrive.drive%2F3fk4abcdefghijklmnopqrstuv&path=/Photos&key=wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8"
                    |> Expect.equal ( Just "p", True )
        , test "a name two items share takes the ID, which picks one" <|
            \_ ->
                Expect.all
                    [ \_ -> Location.homeUrl (Location.steps "x2" tree) |> Expect.equal "/#/notes.txt;x2"
                    , \_ -> at "https://atdrive.app/#/notes.txt;x2" |> Expect.equal ( Just "x2", True )
                    , \_ -> at "https://atdrive.app/#/notes.txt" |> Expect.equal ( Just "x1", True )
                    ]
                    ()
        , test "an ID that's gone falls back to the name" <|
            \_ ->
                at "https://atdrive.app/#/Photos;gone" |> Expect.equal ( Just "p", True )
        , test "a mount's contents, under joined IDs" <|
            \_ ->
                Expect.all
                    [ \_ -> Location.homeUrl (Location.steps "m/r1" tree) |> Expect.equal "/#/From%20Bob/soup.txt"
                    , \_ -> at "https://atdrive.app/#/From%20Bob/soup.txt" |> Expect.equal ( Just "m/r1", True )
                    ]
                    ()
        , test "a path that isn't there goes as far as it can" <|
            \_ ->
                at "https://atdrive.app/#/Photos/Gone/x.jpg" |> Expect.equal ( Just "p", False )
        , test "nothing inside a file" <|
            \_ ->
                at "https://atdrive.app/#/notes.txt/more" |> Expect.equal ( Just "x1", False )
        , test "a name typed unencoded still reads" <|
            \_ ->
                at "https://atdrive.app/#/Photos/Trip 2024/" |> Expect.equal ( Just "t", True )
        , test "a stray % is taken as written" <|
            \_ ->
                Location.parse "/100%" |> Expect.equal [ { name = "100%", id = Nothing } ]
        , test "no fragment, or one that isn't a path, is the top" <|
            \_ ->
                Expect.all
                    [ \_ -> at "https://atdrive.app/" |> Expect.equal ( Nothing, True )
                    , \_ -> at "https://atdrive.app/#top" |> Expect.equal ( Nothing, True )
                    , \_ -> at share |> Expect.equal ( Nothing, True )
                    ]
                    ()
        , test "shows a path as it's read" <|
            \_ ->
                Location.display (Location.steps "b" tree) |> Expect.equal "/Photos/Trip 2024/beach & sun/2.jpg"
        , test "what's searched for follows the path, in your drive" <|
            \_ ->
                let
                    address =
                        Location.homeSearchUrl (Location.steps "p" tree) [ ( "q", "beach & sun?" ), ( "kind", "image" ) ]
                in
                Expect.all
                    [ \_ -> address |> Expect.equal "/#/Photos?q=beach%20%26%20sun%3F&kind=image"
                    , \_ -> at ("https://atdrive.app" ++ address) |> Expect.equal ( Just "p", True )
                    , \_ ->
                        Url.fromString ("https://atdrive.app" ++ address)
                            |> Maybe.map Location.searchParams
                            |> Expect.equal (Just [ ( "q", "beach & sun?" ), ( "kind", "image" ) ])
                    ]
                    ()
        , test "searching the top of your drive" <|
            \_ ->
                Expect.all
                    [ \_ -> Location.homeSearchUrl [] [ ( "q", "x" ) ] |> Expect.equal "/#/?q=x"
                    , \_ -> at "https://atdrive.app/#/?q=x" |> Expect.equal ( Nothing, True )
                    , \_ -> Location.homeSearchUrl [] [] |> Expect.equal "/"
                    ]
                    ()
        , test "what's searched for follows the path, in a share, and keeps the link" <|
            \_ ->
                let
                    address =
                        Location.shareSearchUrl share (Location.steps "t" tree) [ ( "q", "a&b" ) ]
                in
                Expect.all
                    [ \_ -> at address |> Expect.equal ( Just "t", True )
                    , \_ -> Url.fromString address |> Maybe.map Location.searchParams |> Expect.equal (Just [ ( "q", "a&b" ) ])
                    , \_ -> Url.fromString address |> Maybe.andThen Link.fromUrl |> Expect.equal (Link.parse share)
                    ]
                    ()
        , test "an address with no search has none" <|
            \_ ->
                Expect.all
                    [ \_ -> Url.fromString share |> Maybe.map Location.searchParams |> Expect.equal (Just [])
                    , \_ -> Url.fromString "https://atdrive.app/#/Photos" |> Maybe.map Location.searchParams |> Expect.equal (Just [])
                    ]
                    ()
        ]
