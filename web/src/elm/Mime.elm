module Mime exposing (Preview(..), fromName, preview)

{-| A file's type from its name (blobs are stored as `application/octet-stream`), and whether
the page can show it.

@docs Preview, fromName, preview

-}

import Dict exposing (Dict)


{-| How a file can be shown in the page. Only types a browser shows without running anything
are previewed: never HTML or SVG, which would run with this page's access (the service worker
refuses them as well).
-}
type Preview
    = Image
    | Video
    | Audio
    | Pdf
    | Text
    | NoPreview


fromName : String -> String
fromName name =
    Dict.get (extension name) types |> Maybe.withDefault "application/octet-stream"


preview : String -> Preview
preview mimeType =
    if List.member mimeType [ "image/png", "image/jpeg", "image/gif", "image/webp", "image/avif", "image/bmp" ] then
        Image

    else if String.startsWith "video/" mimeType then
        Video

    else if String.startsWith "audio/" mimeType then
        Audio

    else if mimeType == "application/pdf" then
        Pdf

    else if String.startsWith "text/" mimeType && mimeType /= "text/html" || mimeType == "application/json" then
        Text

    else
        NoPreview


extension : String -> String
extension name =
    case String.indices "." name |> List.reverse of
        i :: _ ->
            if i == 0 then
                ""

            else
                String.toLower (String.dropLeft (i + 1) name)

        [] ->
            ""


types : Dict String String
types =
    Dict.fromList
        [ ( "png", "image/png" )
        , ( "jpg", "image/jpeg" )
        , ( "jpeg", "image/jpeg" )
        , ( "gif", "image/gif" )
        , ( "webp", "image/webp" )
        , ( "avif", "image/avif" )
        , ( "bmp", "image/bmp" )
        , ( "svg", "image/svg+xml" )
        , ( "heic", "image/heic" )
        , ( "mp4", "video/mp4" )
        , ( "m4v", "video/mp4" )
        , ( "mov", "video/quicktime" )
        , ( "webm", "video/webm" )
        , ( "mp3", "audio/mpeg" )
        , ( "m4a", "audio/mp4" )
        , ( "aac", "audio/aac" )
        , ( "wav", "audio/wav" )
        , ( "flac", "audio/flac" )
        , ( "ogg", "audio/ogg" )
        , ( "opus", "audio/opus" )
        , ( "pdf", "application/pdf" )
        , ( "txt", "text/plain" )
        , ( "md", "text/markdown" )
        , ( "markdown", "text/markdown" )
        , ( "csv", "text/csv" )
        , ( "tsv", "text/tab-separated-values" )
        , ( "log", "text/plain" )
        , ( "json", "application/json" )
        , ( "xml", "text/xml" )
        , ( "yaml", "text/yaml" )
        , ( "yml", "text/yaml" )
        , ( "toml", "text/plain" )
        , ( "ini", "text/plain" )
        , ( "swift", "text/plain" )
        , ( "elm", "text/plain" )
        , ( "ts", "text/plain" )
        , ( "js", "text/plain" )
        , ( "py", "text/plain" )
        , ( "rs", "text/plain" )
        , ( "go", "text/plain" )
        , ( "c", "text/plain" )
        , ( "h", "text/plain" )
        , ( "sh", "text/plain" )
        , ( "css", "text/plain" )
        , ( "html", "text/html" )
        , ( "htm", "text/html" )
        , ( "zip", "application/zip" )
        , ( "gz", "application/gzip" )
        , ( "tar", "application/x-tar" )
        , ( "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" )
        , ( "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" )
        , ( "pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" )
        ]
