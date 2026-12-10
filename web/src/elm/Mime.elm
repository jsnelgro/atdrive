module Mime exposing (Preview(..), Category(..), fromName, preview, category, describe, extension)

{-| A file's type from its name (blobs are stored as `application/octet-stream`), whether the
page can show it, and the kind of file it is (for filters).

@docs Preview, Category, fromName, preview, category, describe, extension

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


{-| The kinds of file search filters by.
-}
type Category
    = ImageFile
    | VideoFile
    | AudioFile
    | DocumentFile
    | ArchiveFile
    | OtherFile


category : String -> Category
category mimeType =
    if String.startsWith "image/" mimeType then
        ImageFile

    else if String.startsWith "video/" mimeType then
        VideoFile

    else if String.startsWith "audio/" mimeType then
        AudioFile

    else if List.member mimeType archives then
        ArchiveFile

    else if String.startsWith "text/" mimeType || List.member mimeType documents then
        DocumentFile

    else
        OtherFile


{-| What a file is, in a few words, for one that can't be previewed (`Nothing`: nothing more
than "a file" can be said).
-}
describe : String -> Maybe String
describe name =
    let
        ext =
            String.toUpper (extension name)
    in
    case Dict.get (extension name) described of
        Just known ->
            Just known

        Nothing ->
            describeAs ext (category (fromName name))


{-| What some types are called, where "<EXT> document" would read oddly.
-}
described : Dict String String
described =
    Dict.fromList
        [ ( "md", "Markdown document" )
        , ( "markdown", "Markdown document" )
        , ( "txt", "Plain text" )
        , ( "pdf", "PDF document" )
        , ( "json", "JSON" )
        , ( "csv", "CSV spreadsheet" )
        , ( "ts", "TypeScript" )
        , ( "tsx", "TypeScript" )
        , ( "js", "JavaScript" )
        , ( "mjs", "JavaScript" )
        , ( "jsx", "JavaScript" )
        , ( "py", "Python" )
        , ( "swift", "Swift" )
        , ( "elm", "Elm" )
        , ( "rs", "Rust" )
        , ( "go", "Go" )
        , ( "rb", "Ruby" )
        , ( "java", "Java" )
        , ( "kt", "Kotlin" )
        , ( "c", "C" )
        , ( "h", "C header" )
        , ( "cpp", "C++" )
        , ( "sh", "Shell script" )
        , ( "css", "CSS" )
        , ( "yaml", "YAML" )
        , ( "yml", "YAML" )
        , ( "toml", "TOML" )
        , ( "sql", "SQL" )
        , ( "docx", "Word document" )
        , ( "doc", "Word document" )
        , ( "xlsx", "Excel spreadsheet" )
        , ( "xls", "Excel spreadsheet" )
        , ( "pptx", "PowerPoint presentation" )
        , ( "ppt", "PowerPoint presentation" )
        , ( "key", "Keynote presentation" )
        , ( "pages", "Pages document" )
        , ( "numbers", "Numbers spreadsheet" )
        ]


describeAs : String -> Category -> Maybe String
describeAs ext kind =
    case kind of
        ArchiveFile ->
            Just (ext ++ " archive")

        DocumentFile ->
            Just (ext ++ " document")

        ImageFile ->
            Just (ext ++ " image")

        VideoFile ->
            Just (ext ++ " video")

        AudioFile ->
            Just (ext ++ " audio")

        OtherFile ->
            if String.isEmpty ext then
                Nothing

            else
                Just (ext ++ " file")


archives : List String
archives =
    [ "application/zip", "application/gzip", "application/x-tar", "application/x-7z-compressed", "application/vnd.rar", "application/x-bzip2", "application/x-xz", "application/zstd", "application/x-apple-diskimage", "application/x-iso9660-image" ]


documents : List String
documents =
    [ "application/pdf"
    , "application/json"
    , "application/rtf"
    , "application/epub+zip"
    , "application/msword"
    , "application/vnd.ms-excel"
    , "application/vnd.ms-powerpoint"
    , "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    , "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    , "application/vnd.openxmlformats-officedocument.presentationml.presentation"
    , "application/vnd.oasis.opendocument.text"
    , "application/vnd.oasis.opendocument.spreadsheet"
    , "application/vnd.oasis.opendocument.presentation"
    , "application/vnd.apple.pages"
    , "application/vnd.apple.numbers"
    ]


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


{-| A name's extension, lower case, without the dot (`""` if it has none).
-}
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
        , ( "heif", "image/heif" )
        , ( "tif", "image/tiff" )
        , ( "tiff", "image/tiff" )
        , ( "ico", "image/x-icon" )
        , ( "psd", "image/vnd.adobe.photoshop" )
        , ( "raw", "image/x-raw" )
        , ( "dng", "image/x-adobe-dng" )
        , ( "cr2", "image/x-canon-cr2" )
        , ( "nef", "image/x-nikon-nef" )
        , ( "mp4", "video/mp4" )
        , ( "m4v", "video/mp4" )
        , ( "mov", "video/quicktime" )
        , ( "webm", "video/webm" )
        , ( "mkv", "video/x-matroska" )
        , ( "avi", "video/x-msvideo" )
        , ( "mp3", "audio/mpeg" )
        , ( "m4a", "audio/mp4" )
        , ( "aac", "audio/aac" )
        , ( "wav", "audio/wav" )
        , ( "flac", "audio/flac" )
        , ( "ogg", "audio/ogg" )
        , ( "opus", "audio/opus" )
        , ( "oga", "audio/ogg" )
        , ( "aiff", "audio/aiff" )
        , ( "aif", "audio/aiff" )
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
        , ( "tsx", "text/plain" )
        , ( "jsx", "text/plain" )
        , ( "mjs", "text/plain" )
        , ( "java", "text/plain" )
        , ( "kt", "text/plain" )
        , ( "cpp", "text/plain" )
        , ( "cc", "text/plain" )
        , ( "hpp", "text/plain" )
        , ( "m", "text/plain" )
        , ( "cs", "text/plain" )
        , ( "rb", "text/plain" )
        , ( "php", "text/plain" )
        , ( "lua", "text/plain" )
        , ( "hs", "text/plain" )
        , ( "sql", "text/plain" )
        , ( "nix", "text/plain" )
        , ( "zsh", "text/plain" )
        , ( "bash", "text/plain" )
        , ( "fish", "text/plain" )
        , ( "scss", "text/plain" )
        , ( "lex", "text/plain" )
        , ( "diff", "text/plain" )
        , ( "patch", "text/plain" )
        , ( "env", "text/plain" )
        , ( "conf", "text/plain" )
        , ( "cfg", "text/plain" )
        , ( "rtf", "application/rtf" )
        , ( "epub", "application/epub+zip" )
        , ( "doc", "application/msword" )
        , ( "xls", "application/vnd.ms-excel" )
        , ( "ppt", "application/vnd.ms-powerpoint" )
        , ( "odt", "application/vnd.oasis.opendocument.text" )
        , ( "ods", "application/vnd.oasis.opendocument.spreadsheet" )
        , ( "odp", "application/vnd.oasis.opendocument.presentation" )
        , ( "pages", "application/vnd.apple.pages" )
        , ( "numbers", "application/vnd.apple.numbers" )
        , ( "html", "text/html" )
        , ( "htm", "text/html" )
        , ( "zip", "application/zip" )
        , ( "gz", "application/gzip" )
        , ( "tar", "application/x-tar" )
        , ( "tgz", "application/gzip" )
        , ( "7z", "application/x-7z-compressed" )
        , ( "rar", "application/vnd.rar" )
        , ( "bz2", "application/x-bzip2" )
        , ( "xz", "application/x-xz" )
        , ( "zst", "application/zstd" )
        , ( "dmg", "application/x-apple-diskimage" )
        , ( "iso", "application/x-iso9660-image" )
        , ( "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" )
        , ( "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" )
        , ( "pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" )
        ]
