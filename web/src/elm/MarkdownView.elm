module MarkdownView exposing (view)

{-| A Markdown file, rendered. Pure Elm (dillonkearns/elm-markdown), so nothing in a file can
run: raw HTML isn't rendered (a file that has some can't be rendered, and is shown as source),
links only go to http(s) and mailto, and images aren't loaded, since loading one would tell its
host who's reading. They're links instead.

@docs view

-}

import Html exposing (Html, a, span, text)
import Html.Attributes exposing (class, href, rel, target, title)
import Markdown.Parser
import Markdown.Renderer


view : String -> Result String (Html msg)
view source =
    Markdown.Parser.parse source
        |> Result.mapError (\_ -> "it isn't Markdown this can read")
        |> Result.andThen (Markdown.Renderer.render renderer)
        |> Result.map (Html.div [ class "markdown" ])


renderer : Markdown.Renderer.Renderer (Html msg)
renderer =
    let
        default =
            Markdown.Renderer.defaultHtmlRenderer
    in
    { default
        | link =
            \{ destination } content ->
                if safe destination then
                    a [ href destination, target "_blank", rel "noopener noreferrer" ] content

                else
                    span [] content
        , image =
            \image ->
                if safe image.src then
                    a [ href image.src, target "_blank", rel "noopener noreferrer", class "md-image", title image.src ]
                        [ text (nonEmpty image.alt image.src) ]

                else
                    span [ class "md-image" ] [ text (nonEmpty image.alt image.src) ]
    }


safe : String -> Bool
safe url =
    List.any (\scheme -> String.startsWith scheme (String.toLower url)) [ "https://", "http://", "mailto:" ]


nonEmpty : String -> String -> String
nonEmpty value fallback =
    if String.isEmpty (String.trim value) then
        fallback

    else
        value
