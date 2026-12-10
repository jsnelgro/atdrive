module TimestampTest exposing (suite)

import Expect
import Test exposing (Test, describe, test)
import Time
import Timestamp


millis : String -> Maybe Int
millis =
    Timestamp.parse >> Maybe.map Time.posixToMillis


suite : Test
suite =
    describe "Timestamp"
        [ test "reads UTC" <| \_ -> millis "2026-12-08T21:50:03Z" |> Expect.equal (Just 1796766603000)
        , test "reads fractions" <| \_ -> millis "2026-12-08T21:50:03.12Z" |> Expect.equal (Just 1796766603120)
        , test "reads offsets as the same instant" <|
            \_ -> millis "2026-12-08T16:50:03-05:00" |> Expect.equal (millis "2026-12-08T21:50:03Z")
        , test "reads the epoch" <| \_ -> millis "1970-01-01T00:00:00Z" |> Expect.equal (Just 0)
        , test "reads a leap day" <| \_ -> millis "2024-02-29T00:00:00Z" |> Expect.equal (Just 1709164800000)
        , test "refuses what isn't a time" <| \_ -> millis "2026-12-08" |> Expect.equal Nothing
        , test "refuses a time without a zone" <| \_ -> millis "2026-12-08T21:50:03" |> Expect.equal Nothing
        , test "shows the day" <|
            \_ -> Timestamp.parse "2026-12-08T21:50:03Z" |> Maybe.map (Timestamp.formatDay Time.utc) |> Expect.equal (Just "Dec 8, 2026")
        , test "says how long ago, as people do" <|
            \_ ->
                List.map (\seconds -> Timestamp.ago (1000000000 + seconds * 1000) 1000000000) [ -30, 0, 59, 60, 3599, 3600, 86399, 86400, 604799, 604800 ]
                    |> Expect.equal [ "just now", "just now", "just now", "1m ago", "59m ago", "1h ago", "23h ago", "1d ago", "6d ago", "1w ago" ]
        ]
