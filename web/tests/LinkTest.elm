module LinkTest exposing (suite)

import Expect
import Link
import Test exposing (Test, describe, test)


space : Link.Space
space =
    { authority = "did:plc:abcdefghijklmnopqrstuvwx", spaceType = "app.atdrive.drive", key = "3fk4abcdefghijklmnopqrstuv" }


key : String
key =
    "wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8"


suite : Test
suite =
    describe "Link"
        [ test "reads a bare at:// address" <|
            \_ ->
                Link.parse "at://did:plc:abcdefghijklmnopqrstuvwx/space/app.atdrive.drive/3fk4abcdefghijklmnopqrstuv"
                    |> Expect.equal (Just { space = space, key = Nothing })
        , test "reads the PDS's form, with a key" <|
            \_ ->
                Link.parse ("at:space/did:plc:abcdefghijklmnopqrstuvwx/app.atdrive.drive/3fk4abcdefghijklmnopqrstuv#" ++ key)
                    |> Expect.equal (Just { space = space, key = Just key })
        , test "reads atdrive:// links" <|
            \_ ->
                Link.parse ("atdrive://open?at=at%3A%2F%2Fdid%3Aplc%3Aabcdefghijklmnopqrstuvwx%2Fspace%2Fapp.atdrive.drive%2F3fk4abcdefghijklmnopqrstuv#" ++ key)
                    |> Expect.equal (Just { space = space, key = Just key })
        , test "round-trips the web page's links" <|
            \_ ->
                Link.parse (Link.webUrl "https://atdrive.app" { space = space, key = Just key })
                    |> Expect.equal (Just { space = space, key = Just key })
        , test "round-trips atdrive:// links" <|
            \_ ->
                Link.parse (Link.atdriveUrl { space = space, key = Nothing })
                    |> Expect.equal (Just { space = space, key = Nothing })
        , test "refuses a zero byte in an address" <|
            \_ ->
                Link.parse "atdrive://open?at=at%3A%2F%2Fdid%3Aplc%3Aabc%2Fspace%2Fapp.atdrive.drive%2Fk%00x"
                    |> Expect.equal Nothing
        , test "refuses a key that isn't 32 bytes" <|
            \_ ->
                Link.parse "at://did:plc:abcdefghijklmnopqrstuvwx/space/app.atdrive.drive/k#short"
                    |> Expect.equal Nothing
        , test "refuses what isn't a space" <|
            \_ ->
                Link.parse "at://did:plc:abc/app.bsky.feed.post/3k"
                    |> Expect.equal Nothing
        , test "knows a drive from another app's space" <|
            \_ ->
                Link.isDrive { space = { space | spaceType = "app.bulletin.board" }, key = Nothing }
                    |> Expect.equal False
        ]
