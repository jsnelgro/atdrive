module Location exposing
    ( Step
    , fromUrl, parse, toString, display
    , steps, resolve, Resolved
    , homeUrl, shareUrl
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
                        parse fragment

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
    case path of
        [] ->
            "/"

        _ ->
            "/#" ++ toString path


{-| A share's page at a path: its link (`Link.webUrl`), and `&path=…` after the key.
-}
shareUrl : String -> List Step -> String
shareUrl link path =
    case path of
        [] ->
            link

        _ ->
            link ++ "&path=" ++ toString path



-- HELPERS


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
