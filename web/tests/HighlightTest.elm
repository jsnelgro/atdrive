module HighlightTest exposing (suite)

import Expect
import Highlight exposing (Token(..))
import Test exposing (Test, describe, test)


tokens : String -> String -> List Token
tokens ext source =
    case Highlight.language ext of
        Just lang ->
            Highlight.tokens lang source

        Nothing ->
            [ Plain source ]


suite : Test
suite =
    describe "Highlight"
        [ test "keywords, strings, numbers and comments" <|
            \_ ->
                tokens "ts" "const x = \"a\\\"b\" + 42 // done"
                    |> Expect.equal [ Keyword "const", Plain " x = ", Str "\"a\\\"b\"", Plain " + ", Number "42", Plain " ", Comment "// done" ]
        , test "a keyword inside a name isn't one, nor a digit" <|
            \_ ->
                tokens "js" "letter2 = constant"
                    |> Expect.equal [ Plain "letter2 = constant" ]
        , test "block comments run across lines" <|
            \_ ->
                tokens "c" "a /* one\ntwo */ b"
                    |> Expect.equal [ Plain "a ", Comment "/* one\ntwo */", Plain " b" ]
        , test "a string never closed ends with its line" <|
            \_ ->
                tokens "py" "x = 'open\ny = 1"
                    |> Expect.equal [ Plain "x = ", Str "'open", Plain "\ny = ", Number "1" ]
        , test "template strings run across lines" <|
            \_ ->
                tokens "js" "`a\nb`"
                    |> Expect.equal [ Str "`a\nb`" ]
        , test "comments by language" <|
            \_ ->
                Expect.all
                    [ \_ -> tokens "sh" "echo # hi" |> Expect.equal [ Plain "echo ", Comment "# hi" ]
                    , \_ -> tokens "elm" "x -- hi" |> Expect.equal [ Plain "x ", Comment "-- hi" ]
                    , \_ -> tokens "json" "{\"a\": true}" |> Expect.equal [ Plain "{", Str "\"a\"", Plain ": ", Keyword "true", Plain "}" ]
                    ]
                    ()
        , test "nothing is lost: the tokens are the text" <|
            \_ ->
                let
                    source =
                        "fn main() {\n    let s = \"hé\\n\"; /* x */ // y\n    0x1F\n}\n"

                    joined =
                        tokens "rs" source
                            |> List.map
                                (\t ->
                                    case t of
                                        Plain x ->
                                            x

                                        Keyword x ->
                                            x

                                        Str x ->
                                            x

                                        Comment x ->
                                            x

                                        Number x ->
                                            x
                                )
                            |> String.concat
                in
                joined |> Expect.equal source
        , test "an unknown extension is plain text" <|
            \_ -> Highlight.language "txt" |> Expect.equal Nothing
        ]
