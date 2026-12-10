module Link exposing
    ( Link, Space
    , parse, fromUrl
    , spaceUri, isDrive, webUrl, atdriveUrl
    )

{-| Links to shared spaces (PLAN.md, "Links"; docs/FORMAT.md, "Sharing"), in every form one is
written:

  - this web client's page: `https://<host>/open#at=<address, percent-encoded>[&key=<link key>]`
  - `atdrive://open?at=<address, percent-encoded>[#<link key>]`
  - a bare address, `at://<did>/space/<type>/<key>` or the PDS's form `at:space/<did>/<type>/<key>`,
    with `#<link key>` or not

The link key (an encrypted share's) only ever travels in a fragment, so no server sees it.

@docs Link, Space
@docs parse, fromUrl
@docs spaceUri, isDrive, webUrl, atdriveUrl

-}

import Url exposing (Url)


{-| A link: the space, and an encrypted share's link key (base64url, 32 bytes).
-}
type alias Link =
    { space : Space
    , key : Maybe String
    }


{-| A space's address: its authority (the owner's DID), type (an NSID) and key.
-}
type alias Space =
    { authority : String
    , spaceType : String
    , key : String
    }


{-| Reads a link in any of its forms; `Nothing` if it isn't one.
-}
parse : String -> Maybe Link
parse input =
    let
        text =
            String.trim input

        ( base, fragment ) =
            case String.indices "#" text of
                i :: _ ->
                    ( String.left i text, Just (String.dropLeft (i + 1) text) )

                [] ->
                    ( text, Nothing )
    in
    if String.startsWith "https://" base || String.startsWith "http://" base then
        Url.fromString text |> Maybe.andThen fromUrl

    else if String.startsWith "atdrive://" base then
        queryParam "at" (afterFirst "?" base)
            |> Maybe.andThen (\at -> link at fragment)

    else
        link base fragment


{-| Reads this client's own page address: `/open#at=…&key=…`.
-}
fromUrl : Url -> Maybe Link
fromUrl url =
    if url.path == "/open" || String.endsWith "/open" url.path then
        url.fragment
            |> Maybe.andThen
                (\fragment ->
                    queryParam "at" fragment
                        |> Maybe.andThen (\at -> link at (queryParam "key" fragment))
                )

    else
        Nothing


link : String -> Maybe String -> Maybe Link
link address key =
    Maybe.map2 Link
        (spaceFrom address)
        (case key of
            Nothing ->
                Just Nothing

            Just "" ->
                Just Nothing

            Just k ->
                if isLinkKey k then
                    Just (Just (String.replace "=" "" k))

                else
                    Nothing
        )


spaceFrom : String -> Maybe Space
spaceFrom address =
    let
        trimmed =
            dropTrailing "/" address

        parts =
            if String.startsWith "at://" trimmed then
                case String.split "/" (String.dropLeft 5 trimmed) of
                    [ did, "space", spaceType, key ] ->
                        Just ( did, spaceType, key )

                    _ ->
                        Nothing

            else if String.startsWith "at:space/" trimmed then
                case String.split "/" (String.dropLeft 9 trimmed) of
                    [ did, spaceType, key ] ->
                        Just ( did, spaceType, key )

                    _ ->
                        Nothing

            else
                Nothing
    in
    parts
        |> Maybe.andThen
            (\( did, spaceType, key ) ->
                if
                    String.startsWith "did:" did
                        && allowed True did
                        && allowed False spaceType
                        && allowed False key
                        && not (String.isEmpty spaceType || String.isEmpty key)
                then
                    Just { authority = did, spaceType = spaceType, key = key }

                else
                    Nothing
            )


{-| Each part of an address is made of `A-Z a-z 0-9 . - _ : ~`, and `%` in the DID
(docs/FORMAT.md): anything else, such as a zero byte a link carries percent-encoded, is refused,
since the address goes into associated data where a zero byte ends it.
-}
allowed : Bool -> String -> Bool
allowed isDid =
    String.all
        (\c ->
            Char.isAlphaNum c
                && Char.toCode c
                < 128
                || List.member c [ '.', '-', '_', ':', '~' ]
                || (isDid && c == '%')
        )


{-| A link key is 32 bytes, base64url: 43 characters (padding tolerated).
-}
isLinkKey : String -> Bool
isLinkKey key =
    let
        bare =
            dropTrailing "=" key
    in
    String.length bare
        == 43
        && String.all (\c -> Char.isAlphaNum c && Char.toCode c < 128 || c == '-' || c == '_') bare


{-| The space's `at://` address, the form ATDrive stores and seals with.
-}
spaceUri : Space -> String
spaceUri space =
    "at://" ++ space.authority ++ "/space/" ++ space.spaceType ++ "/" ++ space.key


{-| Whether it's an ATDrive drive (a share), not another app's space.
-}
isDrive : Link -> Bool
isDrive l =
    l.space.spaceType == "app.atdrive.drive"


{-| This client's page for a link, on the host at `origin` (`https://my.atdrive.app`).
-}
webUrl : String -> Link -> String
webUrl origin l =
    origin
        ++ "/open#at="
        ++ Url.percentEncode (spaceUri l.space)
        ++ (Maybe.map (\k -> "&key=" ++ k) l.key |> Maybe.withDefault "")


{-| The `atdrive://` link, which opens the native app.
-}
atdriveUrl : Link -> String
atdriveUrl l =
    "atdrive://open?at="
        ++ Url.percentEncode (spaceUri l.space)
        ++ (Maybe.map (\k -> "#" ++ k) l.key |> Maybe.withDefault "")



-- HELPERS


queryParam : String -> String -> Maybe String
queryParam name query =
    String.split "&" query
        |> List.filterMap
            (\pair ->
                case String.indices "=" pair of
                    i :: _ ->
                        if String.left i pair == name then
                            Url.percentDecode (String.dropLeft (i + 1) pair)

                        else
                            Nothing

                    [] ->
                        Nothing
            )
        |> List.head


afterFirst : String -> String -> String
afterFirst separator text =
    case String.indices separator text of
        i :: _ ->
            String.dropLeft (i + String.length separator) text

        [] ->
            ""


dropTrailing : String -> String -> String
dropTrailing suffix text =
    if String.endsWith suffix text && not (String.isEmpty suffix) then
        dropTrailing suffix (String.dropRight (String.length suffix) text)

    else
        text
