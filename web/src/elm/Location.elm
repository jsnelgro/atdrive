module Location exposing
    ( Step
    , fromUrl, parse, toString, display
    , steps, resolve, Resolved
    , homeUrl, shareUrl
    , searchParams, homeSearchUrl, shareSearchUrl
    )

{-| Where in a drive or a share the page is, as its address says: the path from the top, by name.

  - your drive: `/#/Photos/2024/beach.jpg`
  - a share: `/open#at=…&key=…&path=/Photos/beach.jpg`

The path is always in the fragment, as the link key is: names in an encrypted drive are as
private as its contents, and a fragment never reaches a server. Each name is percent-encoded
(so a `/` or `&` in a name is `%2F`, `%26`). Names are what a person reads and types, so they're
the address; a name that two items in the same folder share is followed by `;` and the item's
ID (`/Photos/beach.jpg;3kf2…`), which picks one.

@docs Step
@docs fromUrl, parse, toString, display
@docs steps, resolve, Resolved
@docs homeUrl, shareUrl

What's being searched for is in the fragment too, after the path (`Drive.Search.toParams`):
`/#/Photos?q=beach&kind=image` in your drive, `…&path=/Photos&q=beach` in a share.

@docs searchParams, homeSearchUrl, shareSearchUrl

-}

import Drive.Tree as Tree exposing (Node, Tree)
import Link
import Url exposing (Url)


{-| One folder (or the file) on the way down: its name, and its ID where the name alone is
ambiguous.
-}
type alias Step =
    { name : String
    , id : Maybe String
    }


{-| The path in a page's address: a share link's `path=`, or your drive's fragment (`/#/…`).
-}
fromUrl : Url -> List Step
fromUrl url =
    case url.fragment of
        Nothing ->
            []

        Just fragment ->
            case Link.fromUrl url of
                Just _ ->
                    rawParam "path" fragment |> Maybe.map parse |> Maybe.withDefault []

                Nothing ->
                    if String.startsWith "/" fragment then
                        parse (beforeQuery fragment)

                    else
                        []


{-| Reads a path: `/Photos/beach.jpg`, each name percent-encoded.
-}
parse : String -> List Step
parse text =
    String.split "/" text
        |> List.filter (not << String.isEmpty)
        |> List.map
            (\segment ->
                case String.split ";" segment of
                    [ name, id ] ->
                        { name = decode name, id = Just (decode id) }

                    _ ->
                        { name = decode segment, id = Nothing }
            )


{-| Writes a path; the top is the empty string.
-}
toString : List Step -> String
toString =
    List.map
        (\step ->
            "/"
                ++ Url.percentEncode step.name
                ++ (Maybe.map (\id -> ";" ++ Url.percentEncode id) step.id |> Maybe.withDefault "")
        )
        >> String.concat


{-| A path as a person reads it: `/Photos/beach.jpg`.
-}
display : List Step -> String
display path =
    "/" ++ String.join "/" (List.map .name path)


{-| The way down to a node, as the tree shows it (an orphan is at the top).
-}
steps : String -> Tree -> List Step
steps id tree =
    let
        trail =
            Tree.ancestors id tree ++ List.filterMap identity [ Tree.get id tree ]

        step parent node =
            { name = node.name
            , id =
                if List.length (List.filter (\sibling -> sibling.name == node.name) (Tree.children parent tree)) > 1 then
                    Just node.id

                else
                    Nothing
            }
    in
    List.map2 step (Nothing :: List.map (.id >> Just) trail) trail


{-| How far down a path goes: the deepest node it reaches (`Nothing`: the top), and whether
it reached the end.
-}
type alias Resolved =
    { node : Maybe Node
    , found : Bool
    }


{-| Follows a path down a tree. A step with an ID takes the item with that ID if it's there,
and otherwise the name; names match exactly, and the first in the tree's order wins.
-}
resolve : List Step -> Tree -> Resolved
resolve path tree =
    let
        go : Maybe Node -> List Step -> Resolved
        go at rest =
            case rest of
                [] ->
                    { node = at, found = True }

                step :: more ->
                    let
                        here =
                            Tree.children (Maybe.map .id at) tree

                        byId =
                            step.id |> Maybe.andThen (\id -> find (\node -> node.id == id) here)

                        byName =
                            find (\node -> node.name == step.name) here
                    in
                    case orElse byName byId of
                        Just node ->
                            go (Just node) more

                        Nothing ->
                            { node = at, found = False }
    in
    go Nothing path


{-| Your drive's page at a path.
-}
homeUrl : List Step -> String
homeUrl path =
    homeSearchUrl path []


{-| A share's page at a path: its link (`Link.webUrl`), and `&path=…` after the key.
-}
shareUrl : String -> List Step -> String
shareUrl link path =
    shareSearchUrl link path []


{-| Your drive's page at a path, searching (`?q=…` after the path).
-}
homeSearchUrl : List Step -> List ( String, String ) -> String
homeSearchUrl path params =
    case ( path, params ) of
        ( [], [] ) ->
            "/"

        ( [], _ ) ->
            "/#/?" ++ encodeParams params

        ( _, [] ) ->
            "/#" ++ toString path

        _ ->
            "/#" ++ toString path ++ "?" ++ encodeParams params


{-| A share's page at a path, searching (`&q=…` after the path).
-}
shareSearchUrl : String -> List Step -> List ( String, String ) -> String
shareSearchUrl link path params =
    (case path of
        [] ->
            link

        _ ->
            link ++ "&path=" ++ toString path
    )
        ++ String.concat (List.map (\p -> "&" ++ encodeParams [ p ]) params)


{-| What the address says is searched for (`Drive.Search.fromParams` reads it): in a share's,
the fragment's parameters other than the link's and the path; in your drive's, those after `?`.
-}
searchParams : Url -> List ( String, String )
searchParams url =
    case url.fragment of
        Nothing ->
            []

        Just fragment ->
            case Link.fromUrl url of
                Just _ ->
                    decodeParams fragment |> List.filter (\( k, _ ) -> not (List.member k [ "at", "key", "path" ]))

                Nothing ->
                    case String.indices "?" fragment of
                        i :: _ ->
                            decodeParams (String.dropLeft (i + 1) fragment)

                        [] ->
                            []



-- HELPERS


beforeQuery : String -> String
beforeQuery fragment =
    case String.indices "?" fragment of
        i :: _ ->
            String.left i fragment

        [] ->
            fragment


encodeParams : List ( String, String ) -> String
encodeParams =
    List.map (\( k, v ) -> Url.percentEncode k ++ "=" ++ Url.percentEncode v) >> String.join "&"


decodeParams : String -> List ( String, String )
decodeParams text =
    String.split "&" text
        |> List.filterMap
            (\pair ->
                case String.indices "=" pair of
                    i :: _ ->
                        Just ( decode (String.left i pair), decode (String.dropLeft (i + 1) pair) )

                    [] ->
                        Nothing
            )


decode : String -> String
decode text =
    Url.percentDecode text |> Maybe.withDefault text


{-| A fragment parameter's value as written (not decoded: the path's names are, one by one).
-}
rawParam : String -> String -> Maybe String
rawParam name fragment =
    String.split "&" fragment
        |> List.filterMap
            (\pair ->
                if String.startsWith (name ++ "=") pair then
                    Just (String.dropLeft (String.length name + 1) pair)

                else
                    Nothing
            )
        |> List.head


find : (a -> Bool) -> List a -> Maybe a
find good list =
    case list of
        [] ->
            Nothing

        x :: rest ->
            if good x then
                Just x

            else
                find good rest


orElse : Maybe a -> Maybe a -> Maybe a
orElse second first =
    case first of
        Just _ ->
            first

        Nothing ->
            second
