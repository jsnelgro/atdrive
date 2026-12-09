module ReadableTest exposing (suite)

import Drive.Readable as Readable exposing (Decision(..), Reason(..))
import Expect
import Test exposing (Test, describe, test)


encrypted : Readable.Keys
encrypted =
    { encrypted = True
    , keyring = Just { handle = "ring", ids = [ "a", "b" ] }
    , retired = Just { handle = "retired", ids = [ "r" ] }
    , former = [ "f" ]
    , converting = False
    , rotating = False
    }


plain : Readable.Keys
plain =
    { encrypted
        | encrypted = False
        , keyring = Nothing
        , former = []
    }


{-| docs/FORMAT.md's table, row by row.
-}
suite : Test
suite =
    describe "Readable"
        [ describe "a plain drive"
            [ test "reads plain records" <| \_ -> Readable.decide plain Nothing |> Expect.equal ReadPlain
            , test "reads records sealed with its retired keys" <| \_ -> Readable.decide plain (Just "r") |> Expect.equal (OpenWith "retired")
            , test "can't read other sealed records" <| \_ -> Readable.decide plain (Just "x") |> Expect.equal (Unreadable MissingKey)
            ]
        , describe "an encrypted drive"
            [ test "reads records sealed with its keyring" <| \_ -> Readable.decide encrypted (Just "b") |> Expect.equal (OpenWith "ring")
            , test "refuses plain records" <| \_ -> Readable.decide encrypted Nothing |> Expect.equal (Unreadable NotSealed)
            , test "reads plain records while converting" <|
                \_ -> Readable.decide { encrypted | converting = True } Nothing |> Expect.equal ReadPlain
            , test "refuses records sealed with retired keys" <|
                \_ -> Readable.decide encrypted (Just "r") |> Expect.equal (Unreadable NotSealed)
            , test "reads them while rotating" <|
                \_ -> Readable.decide { encrypted | rotating = True } (Just "r") |> Expect.equal (OpenWith "retired")
            , test "reads them while converting" <|
                \_ -> Readable.decide { encrypted | converting = True } (Just "r") |> Expect.equal (OpenWith "retired")
            , test "says when a former key sealed one" <| \_ -> Readable.decide encrypted (Just "f") |> Expect.equal (Unreadable FormerKey)
            , test "can't read one sealed with any other key" <| \_ -> Readable.decide encrypted (Just "x") |> Expect.equal (Unreadable MissingKey)
            ]
        ]
