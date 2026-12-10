module Drive.Search exposing
    ( Criteria, Kind(..), Within(..), SizeRange(..), Sharing(..)
    , none, isActive, clearText
    , toParams, fromParams
    , Context, matches, inScope, kindOf
    , words, nameMatches, byName
    , kinds, kindName, kindLabel, withins, withinName, withinLabel, sizes, sizeName, sizeLabel, sharings, sharingName, sharingLabel
    )

{-| Finding things in a drive: what's looked for (`Criteria`), and whether a node is it.

Names are matched as the local database's full-text index matches them (`store/ops.ts`,
`ftsQuery`): each word typed is the start of a word of the name, case and accents ignored. The
index answers for your drive; `byName` answers the same way where there's no index (a share
opened from its link, or a browser that can't keep a database). Filters are checked here, on
what the index found or on everything in the folder searched.

@docs Criteria, Kind, Within, SizeRange, Sharing
@docs none, isActive, clearText
@docs toParams, fromParams
@docs Context, matches, inScope, kindOf
@docs words, nameMatches, byName
@docs kinds, kindName, kindLabel, withins, withinName, withinLabel, sizes, sizeName, sizeLabel, sharings, sharingName, sharingLabel

-}

import Dict exposing (Dict)
import Drive.Tree as Tree exposing (Node, Tree)
import Mime
import Time
import Timestamp


{-| What's looked for: words of a name, and filters. Nothing set is the folder as it is.
-}
type alias Criteria =
    { text : String
    , kind : Maybe Kind
    , modified : Maybe Within
    , size : Maybe SizeRange
    , shared : Maybe Sharing
    , offline : Bool
    }


type Kind
    = Folders
    | Images
    | Videos
    | Audio
    | Documents
    | Archives


{-| Modified within the past day, week, month (30 days) or year (365 days).
-}
type Within
    = PastDay
    | PastWeek
    | PastMonth
    | PastYear


{-| Under 1 MB, 1–100 MB, 100 MB–1 GB, over 1 GB.
-}
type SizeRange
    = Small
    | Medium
    | Large
    | Huge


{-| In a share of someone else's, or in one of yours (a folder or file you shared).
-}
type Sharing
    = WithMe
    | ByMe


none : Criteria
none =
    { text = "", kind = Nothing, modified = Nothing, size = Nothing, shared = Nothing, offline = False }


{-| Whether anything is looked for (else the folder is shown as it is).
-}
isActive : Criteria -> Bool
isActive c =
    not (List.isEmpty (words c.text)) || c /= { none | text = c.text }


clearText : Criteria -> Criteria
clearText c =
    { c | text = "" }



-- THE ADDRESS


{-| The criteria as the page's address carries them: `q`, `kind`, `modified`, `size`, `shared`,
`offline`, only those set.
-}
toParams : Criteria -> List ( String, String )
toParams c =
    List.filterMap identity
        [ if String.isEmpty (String.trim c.text) then
            Nothing

          else
            Just ( "q", c.text )
        , Maybe.map (\k -> ( "kind", kindName k )) c.kind
        , Maybe.map (\w -> ( "modified", withinName w )) c.modified
        , Maybe.map (\s -> ( "size", sizeName s )) c.size
        , Maybe.map (\s -> ( "shared", sharingName s )) c.shared
        , if c.offline then
            Just ( "offline", "1" )

          else
            Nothing
        ]


{-| Reads them back. A value that isn't one of ours is ignored, as is anything else there.
-}
fromParams : List ( String, String ) -> Criteria
fromParams params =
    let
        get name =
            params |> List.filter (\( k, _ ) -> k == name) |> List.head |> Maybe.map Tuple.second

        named all toName name =
            get name |> Maybe.andThen (\v -> all |> List.filter (\x -> toName x == v) |> List.head)
    in
    { text = get "q" |> Maybe.withDefault ""
    , kind = named kinds kindName "kind"
    , modified = named withins withinName "modified"
    , size = named sizes sizeName "size"
    , shared = named sharings sharingName "shared"
    , offline = get "offline" == Just "1"
    }



-- FILTERS


{-| What filters need beyond the node: the time now (ms), the signed-in account, who owns each
mount (mount ID → owner's DID), and whether a node opens offline.
-}
type alias Context =
    { now : Int
    , me : Maybe String
    , owners : Dict String String
    , offline : Node -> Bool
    }


{-| Whether a node passes the filters (the text is the index's, or `nameMatches`).
-}
matches : Context -> Criteria -> Node -> Bool
matches context c node =
    let
        check : Maybe a -> (a -> Bool) -> Bool
        check filter good =
            Maybe.map good filter |> Maybe.withDefault True
    in
    check c.kind (\k -> kindOf node == Just k)
        && check c.modified (modifiedWithin context.now node)
        && check c.size (sizeWithin node)
        && check c.shared (sharedAs context node)
        && (not c.offline || context.offline node)


{-| The kind a node is listed under (a file of a type none of them covers: `Nothing`).
-}
kindOf : Node -> Maybe Kind
kindOf node =
    case node.kind of
        Tree.File ->
            case Mime.category (Mime.fromName node.name) of
                Mime.ImageFile ->
                    Just Images

                Mime.VideoFile ->
                    Just Videos

                Mime.AudioFile ->
                    Just Audio

                Mime.DocumentFile ->
                    Just Documents

                Mime.ArchiveFile ->
                    Just Archives

                Mime.OtherFile ->
                    Nothing

        _ ->
            Just Folders


modifiedWithin : Int -> Node -> Within -> Bool
modifiedWithin now node within =
    let
        day =
            24 * 60 * 60 * 1000

        span =
            case within of
                PastDay ->
                    day

                PastWeek ->
                    7 * day

                PastMonth ->
                    30 * day

                PastYear ->
                    365 * day
    in
    case node.modifiedAt |> Maybe.andThen Timestamp.parse of
        Just at ->
            now - Time.posixToMillis at <= span

        Nothing ->
            False


sizeWithin : Node -> SizeRange -> Bool
sizeWithin node range =
    case ( node.kind, node.size ) of
        ( Tree.File, Just size ) ->
            case range of
                Small ->
                    size < 1000000

                Medium ->
                    size >= 1000000 && size < 100000000

                Large ->
                    size >= 100000000 && size < 1000000000

                Huge ->
                    size >= 1000000000

        _ ->
            False


{-| A mount, or anything in one: its owner says whose share it is. (A mounted space's nodes are
`<mount>/<rkey>`.)
-}
sharedAs : Context -> Node -> Sharing -> Bool
sharedAs context node sharing =
    let
        mount =
            case String.split "/" node.id of
                m :: _ :: _ ->
                    m

                _ ->
                    node.id
    in
    case Dict.get mount context.owners of
        Just owner ->
            case sharing of
                ByMe ->
                    context.me == Just owner

                WithMe ->
                    context.me /= Just owner

        Nothing ->
            False


{-| Whether a node is below a folder (`Nothing`: the top, which has everything).
-}
inScope : Tree -> Maybe String -> Node -> Bool
inScope tree scope node =
    case scope of
        Nothing ->
            True

        Just folder ->
            node.id /= folder && List.any (\a -> a.id == folder) (Tree.ancestors node.id tree)



-- NAMES


{-| A text's words, as the index reads them: runs of letters and digits, lower case, accents
taken off.
-}
words : String -> List String
words text =
    text
        |> String.toLower
        |> String.map (\c -> Dict.get c unaccented |> Maybe.withDefault c)
        |> String.map
            (\c ->
                if Char.isAlphaNum c || Char.toCode c > 127 && not (isPunctuation c) then
                    c

                else
                    ' '
            )
        |> String.words
        |> List.filter (not << String.isEmpty)


{-| Whether every word looked for starts a word of the name.
-}
nameMatches : List String -> String -> Bool
nameMatches wanted name =
    let
        have =
            words name
    in
    List.all (\w -> List.any (String.startsWith w) have) wanted


{-| What `text` finds among `nodes`, best first: the name itself, then a name that starts with
it, then the rest, shorter names first. For where the index isn't.
-}
byName : String -> List Node -> List String
byName text nodes =
    let
        wanted =
            words text

        whole =
            String.join " " wanted

        score node =
            let
                name =
                    String.join " " (words node.name)
            in
            ( if name == whole then
                0

              else if String.startsWith whole name then
                1

              else
                2
            , String.length node.name
            , String.toLower node.name
            )
    in
    if List.isEmpty wanted then
        []

    else
        nodes
            |> List.filter (\n -> nameMatches wanted n.name)
            |> List.map (\n -> ( score n, n.id ))
            |> List.sortBy Tuple.first
            |> List.map Tuple.second


isPunctuation : Char -> Bool
isPunctuation c =
    String.contains (String.fromChar c) "–—‘’“”«»…·•¡¿§¶°±×÷€£¥©®™"


{-| Latin letters with accents, and the letter without (as `remove_diacritics` reads them).
-}
unaccented : Dict Char Char
unaccented =
    [ ( "àáâãäåāăą", 'a' )
    , ( "çćĉċč", 'c' )
    , ( "ďđ", 'd' )
    , ( "èéêëēĕėęě", 'e' )
    , ( "ĝğġģ", 'g' )
    , ( "ĥħ", 'h' )
    , ( "ìíîïĩīĭįı", 'i' )
    , ( "ĵ", 'j' )
    , ( "ķ", 'k' )
    , ( "ĺļľŀł", 'l' )
    , ( "ñńņňŉ", 'n' )
    , ( "òóôõöøōŏő", 'o' )
    , ( "ŕŗř", 'r' )
    , ( "śŝşš", 's' )
    , ( "ţťŧ", 't' )
    , ( "ùúûüũūŭůűų", 'u' )
    , ( "ŵ", 'w' )
    , ( "ýÿŷ", 'y' )
    , ( "źżž", 'z' )
    ]
        |> List.concatMap (\( accented, plain ) -> String.toList accented |> List.map (\c -> ( c, plain )))
        |> Dict.fromList



-- NAMES OF FILTERS


kinds : List Kind
kinds =
    [ Folders, Images, Videos, Audio, Documents, Archives ]


kindName : Kind -> String
kindName kind =
    case kind of
        Folders ->
            "folder"

        Images ->
            "image"

        Videos ->
            "video"

        Audio ->
            "audio"

        Documents ->
            "document"

        Archives ->
            "archive"


kindLabel : Kind -> String
kindLabel kind =
    case kind of
        Folders ->
            "Folders"

        Images ->
            "Images"

        Videos ->
            "Videos"

        Audio ->
            "Audio"

        Documents ->
            "Documents"

        Archives ->
            "Archives"


withins : List Within
withins =
    [ PastDay, PastWeek, PastMonth, PastYear ]


withinName : Within -> String
withinName within =
    case within of
        PastDay ->
            "day"

        PastWeek ->
            "week"

        PastMonth ->
            "month"

        PastYear ->
            "year"


withinLabel : Within -> String
withinLabel within =
    case within of
        PastDay ->
            "Past day"

        PastWeek ->
            "Past week"

        PastMonth ->
            "Past month"

        PastYear ->
            "Past year"


sizes : List SizeRange
sizes =
    [ Small, Medium, Large, Huge ]


sizeName : SizeRange -> String
sizeName size =
    case size of
        Small ->
            "small"

        Medium ->
            "medium"

        Large ->
            "large"

        Huge ->
            "huge"


sizeLabel : SizeRange -> String
sizeLabel size =
    case size of
        Small ->
            "Under 1 MB"

        Medium ->
            "1–100 MB"

        Large ->
            "100 MB–1 GB"

        Huge ->
            "Over 1 GB"


sharings : List Sharing
sharings =
    [ WithMe, ByMe ]


sharingName : Sharing -> String
sharingName sharing =
    case sharing of
        WithMe ->
            "with-me"

        ByMe ->
            "by-me"


sharingLabel : Sharing -> String
sharingLabel sharing =
    case sharing of
        WithMe ->
            "Shared with me"

        ByMe ->
            "Shared by me"
