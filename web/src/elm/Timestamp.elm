module Timestamp exposing (parse, toIso, formatDay, formatDateTime, ago)

{-| Record times (RFC 3339, as atproto writes them) as instants, and shown in the reader's own
time zone.

@docs parse, toIso, formatDay, formatDateTime, ago

-}

import Time exposing (Month(..), Posix, Zone)


{-| `2026-12-08T21:50:03.123Z` or with an offset (`-05:00`); `Nothing` if it isn't one.
-}
parse : String -> Maybe Posix
parse text =
    let
        int from len =
            String.slice from (from + len) text |> String.toInt

        rest =
            -- After the seconds: an optional fraction, then Z or ±HH:MM.
            String.dropLeft 19 text

        ( fraction, zone ) =
            if String.startsWith "." rest then
                let
                    digits =
                        String.dropLeft 1 rest |> String.toList |> List.filter Char.isDigit |> String.fromList
                in
                ( String.left 3 (digits ++ "00") |> String.toInt |> Maybe.withDefault 0
                , String.dropLeft (1 + String.length digits) rest
                )

            else
                ( 0, rest )

        offsetMinutes =
            case String.toList zone of
                [ 'Z' ] ->
                    Just 0

                [ 'z' ] ->
                    Just 0

                sign :: h1 :: h2 :: ':' :: m1 :: m2 :: [] ->
                    Maybe.map2
                        (\h m ->
                            (if sign == '-' then
                                -1

                             else
                                1
                            )
                                * (h * 60 + m)
                        )
                        (String.toInt (String.fromList [ h1, h2 ]))
                        (String.toInt (String.fromList [ m1, m2 ]))

                _ ->
                    Nothing
    in
    case ( [ int 0 4, int 5 2, int 8 2, int 11 2, int 14 2, int 17 2 ], offsetMinutes ) of
        ( [ Just year, Just month, Just day, Just hour, Just minute, Just second ], Just offset ) ->
            if
                List.map (\i -> String.slice i (i + 1) text) [ 4, 7, 10, 13, 16 ]
                    /= [ "-", "-", "T", ":", ":" ]
                    && List.map (\i -> String.slice i (i + 1) text) [ 4, 7, 10, 13, 16 ]
                    /= [ "-", "-", "t", ":", ":" ]
            then
                Nothing

            else if month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 60 then
                Nothing

            else
                Just
                    (Time.millisToPosix
                        ((daysFromCivil year month day * 86400 + hour * 3600 + (minute - offset) * 60 + second)
                            * 1000
                            + fraction
                        )
                    )

        _ ->
            Nothing


{-| Days since 1970-01-01 of a date in the proleptic Gregorian calendar (Howard Hinnant's
`days_from_civil`).
-}
daysFromCivil : Int -> Int -> Int -> Int
daysFromCivil y m d =
    let
        year =
            if m <= 2 then
                y - 1

            else
                y

        era =
            (if year >= 0 then
                year

             else
                year - 399
            )
                // 400

        yearOfEra =
            year - era * 400

        dayOfYear =
            (153
                * (if m > 2 then
                    m - 3

                   else
                    m + 9
                  )
                + 2
            )
                // 5
                + d
                - 1

        dayOfEra =
            yearOfEra * 365 + yearOfEra // 4 - yearOfEra // 100 + dayOfYear
    in
    era * 146097 + dayOfEra - 719468


{-| As atproto writes it, in UTC: `2026-12-08T21:50:03.123Z`.
-}
toIso : Posix -> String
toIso time =
    let
        pad n i =
            String.padLeft n '0' (String.fromInt i)

        month =
            case Time.toMonth Time.utc time of
                Jan ->
                    1

                Feb ->
                    2

                Mar ->
                    3

                Apr ->
                    4

                May ->
                    5

                Jun ->
                    6

                Jul ->
                    7

                Aug ->
                    8

                Sep ->
                    9

                Oct ->
                    10

                Nov ->
                    11

                Dec ->
                    12
    in
    pad 4 (Time.toYear Time.utc time)
        ++ "-"
        ++ pad 2 month
        ++ "-"
        ++ pad 2 (Time.toDay Time.utc time)
        ++ "T"
        ++ pad 2 (Time.toHour Time.utc time)
        ++ ":"
        ++ pad 2 (Time.toMinute Time.utc time)
        ++ ":"
        ++ pad 2 (Time.toSecond Time.utc time)
        ++ "."
        ++ pad 3 (Time.toMillis Time.utc time)
        ++ "Z"


{-| `Dec 8, 2026`, in `zone`.
-}
formatDay : Zone -> Posix -> String
formatDay zone time =
    monthName (Time.toMonth zone time)
        ++ " "
        ++ String.fromInt (Time.toDay zone time)
        ++ ", "
        ++ String.fromInt (Time.toYear zone time)


{-| `Dec 8, 2026, 21:50`, in `zone`.
-}
formatDateTime : Zone -> Posix -> String
formatDateTime zone time =
    formatDay zone time
        ++ ", "
        ++ String.padLeft 2 '0' (String.fromInt (Time.toHour zone time))
        ++ ":"
        ++ String.padLeft 2 '0' (String.fromInt (Time.toMinute zone time))


monthName : Month -> String
monthName month =
    case month of
        Jan ->
            "Jan"

        Feb ->
            "Feb"

        Mar ->
            "Mar"

        Apr ->
            "Apr"

        May ->
            "May"

        Jun ->
            "Jun"

        Jul ->
            "Jul"

        Aug ->
            "Aug"

        Sep ->
            "Sep"

        Oct ->
            "Oct"

        Nov ->
            "Nov"

        Dec ->
            "Dec"


{-| How long before `now` a time was (both in milliseconds), as people say it: "just now",
"5m ago", "3h ago", "2d ago", "5w ago". A time after `now` (a clock behind) is "just now".
-}
ago : Int -> Int -> String
ago now time =
    let
        minutes =
            (now - time) // 60000
    in
    if minutes < 1 then
        "just now"

    else if minutes < 60 then
        String.fromInt minutes ++ "m ago"

    else if minutes < 60 * 24 then
        String.fromInt (minutes // 60) ++ "h ago"

    else if minutes < 60 * 24 * 7 then
        String.fromInt (minutes // (60 * 24)) ++ "d ago"

    else
        String.fromInt (minutes // (60 * 24 * 7)) ++ "w ago"
