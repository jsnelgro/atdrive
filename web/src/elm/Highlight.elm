module Highlight exposing (Token(..), Language, language, tokens, view)

{-| Syntax highlighting for a text or code preview, in Elm: strings, comments, numbers and
keywords, by the file's extension. Coarse on purpose: one small tokenizer that does well enough
for many languages, rather than a grammar per language. Nothing is ever run or interpreted;
the text is only split into spans.

@docs Token, Language, language, tokens, view

-}

import Html exposing (Html, code, pre, span, text)
import Html.Attributes exposing (class)
import Set exposing (Set)


type Token
    = Plain String
    | Keyword String
    | Str String
    | Comment String
    | Number String


{-| How a language writes comments and strings, and its keywords.
-}
type alias Language =
    { lineComments : List (List Char)
    , blockComments : List ( List Char, List Char )
    , quotes : List Char
    , multiline : List Char
    , keywords : Set String
    }


{-| The language for a file's extension (`Nothing`: shown as plain text).
-}
language : String -> Maybe Language
language ext =
    if List.member ext [ "js", "mjs", "cjs", "ts", "tsx", "jsx", "java", "kt", "c", "h", "cpp", "cc", "hpp", "m", "cs", "go", "rs", "swift", "scss", "css", "php", "dart", "scala" ] then
        Just
            { lineComments = [ [ '/', '/' ] ]
            , blockComments = [ ( [ '/', '*' ], [ '*', '/' ] ) ]
            , quotes = [ '"', '\'' ]
            , multiline = [ '`' ]
            , keywords = cLike
            }

    else if List.member ext [ "py", "rb", "sh", "bash", "zsh", "fish", "yaml", "yml", "toml", "nix", "ini", "conf", "cfg", "env", "r", "pl", "mk" ] then
        Just
            { lineComments = [ [ '#' ] ]
            , blockComments =
                if ext == "nix" then
                    [ ( [ '/', '*' ], [ '*', '/' ] ) ]

                else
                    []
            , quotes = [ '"', '\'' ]
            , multiline = []
            , keywords = scripting
            }

    else if List.member ext [ "elm", "hs", "sql", "lua", "lex" ] then
        Just
            { lineComments = [ [ '-', '-' ] ]
            , blockComments = [ ( [ '{', '-' ], [ '-', '}' ] ), ( [ '/', '*' ], [ '*', '/' ] ) ]
            , quotes = [ '"', '\'' ]
            , multiline = []
            , keywords = functional
            }

    else if List.member ext [ "json", "geojson", "jsonl" ] then
        Just { lineComments = [], blockComments = [], quotes = [ '"' ], multiline = [], keywords = Set.fromList [ "true", "false", "null" ] }

    else if List.member ext [ "xml", "plist", "svg" ] then
        Just { lineComments = [], blockComments = [ ( String.toList "<!--", String.toList "-->" ) ], quotes = [ '"', '\'' ], multiline = [], keywords = Set.empty }

    else
        Nothing


{-| Splits a text into tokens. Text that runs on (a string or comment never closed) is what it
started as, to the end.
-}
tokens : Language -> String -> List Token
tokens lang source =
    let
        go : List Char -> List Char -> List Token -> List Token
        go chars plain acc =
            let
                flush =
                    if List.isEmpty plain then
                        acc

                    else
                        Plain (String.fromList (List.reverse plain)) :: acc
            in
            case chars of
                [] ->
                    List.reverse flush

                c :: rest ->
                    case firstMatch lang.lineComments chars of
                        Just _ ->
                            let
                                ( comment, after ) =
                                    until (\x -> x == '\n') chars
                            in
                            go after [] (Comment (String.fromList comment) :: flush)

                        Nothing ->
                            case firstBlock lang.blockComments chars of
                                Just ( open, close ) ->
                                    let
                                        ( body, after ) =
                                            untilMarker close (List.drop (List.length open) chars)
                                    in
                                    go after [] (Comment (String.fromList (open ++ body)) :: flush)

                                Nothing ->
                                    if List.member c lang.quotes || List.member c lang.multiline then
                                        let
                                            ( body, after ) =
                                                quoted c (List.member c lang.multiline) rest []
                                        in
                                        go after [] (Str (String.fromList (c :: body)) :: flush)

                                    else if Char.isDigit c && not (endsIdentifier plain) then
                                        let
                                            ( digits, after ) =
                                                until (\x -> not (Char.isAlphaNum x || x == '.' || x == '_')) chars
                                        in
                                        go after [] (Number (String.fromList digits) :: flush)

                                    else if isIdentifierStart c && not (endsIdentifier plain) then
                                        let
                                            ( word, after ) =
                                                until (\x -> not (isIdentifierChar x)) chars

                                            w =
                                                String.fromList word
                                        in
                                        if Set.member w lang.keywords then
                                            go after [] (Keyword w :: flush)

                                        else
                                            go after (List.reverse word ++ plain) acc

                                    else
                                        go rest (c :: plain) acc
    in
    go (String.toList source) [] []


view : List Token -> Html msg
view list =
    pre [ class "code" ]
        [ code []
            (List.map
                (\token ->
                    case token of
                        Plain t ->
                            text t

                        Keyword t ->
                            span [ class "tok-k" ] [ text t ]

                        Str t ->
                            span [ class "tok-s" ] [ text t ]

                        Comment t ->
                            span [ class "tok-c" ] [ text t ]

                        Number t ->
                            span [ class "tok-n" ] [ text t ]
                )
                list
            )
        ]



-- SCANNING


firstMatch : List (List Char) -> List Char -> Maybe (List Char)
firstMatch markers chars =
    case markers of
        [] ->
            Nothing

        m :: more ->
            if startsWith m chars then
                Just m

            else
                firstMatch more chars


firstBlock : List ( List Char, List Char ) -> List Char -> Maybe ( List Char, List Char )
firstBlock blocks chars =
    case blocks of
        [] ->
            Nothing

        (( open, _ ) as b) :: more ->
            if startsWith open chars then
                Just b

            else
                firstBlock more chars


startsWith : List Char -> List Char -> Bool
startsWith prefix chars =
    case ( prefix, chars ) of
        ( [], _ ) ->
            True

        ( _, [] ) ->
            False

        ( p :: ps, c :: cs ) ->
            p == c && startsWith ps cs


{-| The characters before the first that `stop` (which stays), and the rest.
-}
until : (Char -> Bool) -> List Char -> ( List Char, List Char )
until stop chars =
    let
        go rest acc =
            case rest of
                [] ->
                    ( List.reverse acc, [] )

                c :: more ->
                    if stop c then
                        ( List.reverse acc, rest )

                    else
                        go more (c :: acc)
    in
    go chars []


{-| Up to and including `close` (or the end).
-}
untilMarker : List Char -> List Char -> ( List Char, List Char )
untilMarker close chars =
    let
        go rest acc =
            case rest of
                [] ->
                    ( List.reverse acc, [] )

                c :: more ->
                    if startsWith close rest then
                        ( List.reverse acc ++ close, List.drop (List.length close) rest )

                    else
                        go more (c :: acc)
    in
    go chars []


{-| A string's body after its opening quote, through the closing one; a backslash escapes the
next character. One that isn't `multiline` ends at the end of the line.
-}
quoted : Char -> Bool -> List Char -> List Char -> ( List Char, List Char )
quoted quote multiline chars acc =
    case chars of
        [] ->
            ( List.reverse acc, [] )

        '\\' :: next :: more ->
            quoted quote multiline more (next :: '\\' :: acc)

        c :: more ->
            if c == quote then
                ( List.reverse (c :: acc), more )

            else if c == '\n' && not multiline then
                ( List.reverse acc, chars )

            else
                quoted quote multiline more (c :: acc)


isIdentifierStart : Char -> Bool
isIdentifierStart c =
    Char.isAlpha c || c == '_' || c == '$'


isIdentifierChar : Char -> Bool
isIdentifierChar c =
    Char.isAlphaNum c || c == '_' || c == '$'


{-| Whether the plain text so far (reversed) ends in the middle of a word, so a digit or letter
next continues it.
-}
endsIdentifier : List Char -> Bool
endsIdentifier plain =
    case plain of
        c :: _ ->
            isIdentifierChar c

        [] ->
            False



-- KEYWORDS


cLike : Set String
cLike =
    Set.fromList
        (String.words
            """
            abstract as async await break case catch class const continue debugger default defer
            delete do else enum export extends extern false final finally fn for from func function
            go guard if impl implements import in instanceof interface internal is let match mod
            module mut namespace new nil null override package private protected pub public readonly
            return self Self static struct super switch this throw throws trait true try type typeof
            undefined union unsafe use var void where while with yield chan select range map
            int float double bool boolean string char long short unsigned signed auto u8 u16 u32 u64
            i8 i16 i32 i64 f32 f64 usize isize
            """
        )


scripting : Set String
scripting =
    Set.fromList
        (String.words
            """
            and as assert async await break case class continue def del do done elif else end esac
            except export false False fi finally for from function global if import in is lambda
            local module nil None nonlocal not or pass raise rescue return self then true True try
            unless until while with yield null
            """
        )


functional : Set String
functional =
    Set.fromList
        (String.words
            """
            alias and as case class data deriving do else end exposing false for function if import
            in infix instance let local module nil not of or port repeat return then true type until
            where while select from where join on group by order insert into values update set delete
            create table and or not null SELECT FROM WHERE JOIN ON GROUP BY ORDER INSERT INTO VALUES
            UPDATE SET DELETE CREATE TABLE AND OR NOT NULL
            """
        )
