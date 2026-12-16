module Release exposing (Info, Model, Msg(..), Status, banner, decodeStatus, footerText, init, nameNextTo, update)

{-| Which release of the page is running, and updates on consent (PLAN.md, _Web client → Trust
and updates_).

The service worker serves the installed release until the person accepts another
(`src/ts/release/serviceWorker.ts`). It tells the page which is installed and which is waiting;
this shows that, and asks.

-}

import Html exposing (Html, a, button, div, p, span, strong, text)
import Html.Attributes as Attr exposing (class, href)
import Html.Events exposing (onClick)
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode


{-| A release: its version, the commit it was built from, and its fingerprint (the SHA-256 of
its `release.json`, which lists every file's SHA-256).
-}
type alias Info =
    { version : String
    , commit : String
    , fingerprint : String
    }


{-| `pinned`: the page comes from an installed release (not from the host, as on the dev server
or before the first install). `available`: another release the host serves, checked, waiting.
-}
type alias Status =
    { pinned : Bool
    , installed : Maybe Info
    , available : Maybe Info
    }


type alias Model =
    { version : String
    , status : Maybe Status
    , dismissed : Maybe String
    , accepting : Bool
    , check : Check
    }


{-| Checking for an update because the person asked.
-}
type Check
    = NotAsked
    | Checking
    | Checked


type Msg
    = Got Decode.Value
    | CheckNow
    | Accept String
    | NotNow String


{-| `version`: the one this page was built as.
-}
init : String -> Model
init version =
    { version = version, status = Nothing, dismissed = Nothing, accepting = False, check = NotAsked }


{-| `toServiceWorker`: the port to the service worker (`ReleaseRequest` in serviceWorker.ts).
-}
update : (Encode.Value -> Cmd msg) -> Msg -> Model -> ( Model, Cmd msg )
update toServiceWorker msg model =
    case msg of
        Got value ->
            case Decode.decodeValue decodeStatus value of
                Ok status ->
                    ( { model
                        | status = Just status
                        , accepting = False
                        , check =
                            if model.check == Checking then
                                Checked

                            else
                                model.check
                        , dismissed =
                            -- Asking again shows an update put off.
                            if model.check == Checking then
                                Nothing

                            else
                                model.dismissed
                      }
                    , Cmd.none
                    )

                Err _ ->
                    ( model, Cmd.none )

        CheckNow ->
            ( { model | check = Checking }, toServiceWorker (Encode.object [ ( "op", Encode.string "check" ) ]) )

        Accept fingerprint ->
            -- The service worker installs it, then every tab reloads into it.
            ( { model | accepting = True }
            , toServiceWorker (Encode.object [ ( "op", Encode.string "accept" ), ( "fingerprint", Encode.string fingerprint ) ])
            )

        NotNow fingerprint ->
            ( { model | dismissed = Just fingerprint }, Cmd.none )


decodeStatus : Decoder Status
decodeStatus =
    let
        info =
            Decode.map3 Info
                (Decode.field "version" Decode.string)
                (Decode.field "commit" Decode.string)
                (Decode.field "fingerprint" Decode.string)
    in
    Decode.map3 Status
        (Decode.field "pinned" Decode.bool)
        (Decode.field "installed" (Decode.nullable info))
        (Decode.field "available" (Decode.nullable info))


{-| The fingerprint as people compare it: its first 32 hex digits, in groups of 4.
-}
grouped : String -> String
grouped fingerprint =
    let
        groups s =
            if String.isEmpty s then
                []

            else
                String.left 4 s :: groups (String.dropLeft 4 s)
    in
    String.join " " (groups (String.left 32 fingerprint))


{-| The update on offer, unless the person said not now to it.
-}
offered : Model -> Maybe ( Info, Maybe Info )
offered model =
    case model.status of
        Just { available, installed } ->
            case available of
                Just next ->
                    if model.dismissed == Just next.fingerprint then
                        Nothing

                    else
                        Just ( next, installed )

                Nothing ->
                    Nothing

        Nothing ->
            Nothing


{-| How a release is named next to `other`: its version, and its commit too when `other` has the
same version. my.atdrive.app deploys each merge to `main`, so an update there is usually the same
version, built from a later commit.
-}
nameNextTo : Maybe Info -> Info -> String
nameNextTo other release =
    if Maybe.map .version other == Just release.version then
        release.version ++ " (" ++ String.left 7 release.commit ++ ")"

    else
        release.version


{-| A commit as `hosting.ts` writes it, from a clean tree (not `unknown`, nor with a `+`).
-}
isCommit : String -> Bool
isCommit commit =
    String.length commit >= 7 && String.all Char.isHexDigit commit


{-| Where to see what an update is: the commits since the installed one, for another build of
the same version; otherwise its published release, whose fingerprint it should match.
-}
aboutUpdate : Maybe Info -> Info -> Html msg
aboutUpdate installed next =
    let
        repo =
            "https://github.com/jsnelgro/atdrive"

        link url label =
            a [ href url, Attr.target "_blank", Attr.rel "noopener noreferrer" ] [ text label ]
    in
    case installed of
        Just current ->
            if current.version == next.version && isCommit current.commit && isCommit next.commit then
                link (repo ++ "/compare/" ++ current.commit ++ "..." ++ next.commit) "What's changed"

            else
                link (repo ++ "/releases/tag/v" ++ next.version) "Published release"

        Nothing ->
            link (repo ++ "/releases/tag/v" ++ next.version) "Published release"


{-| "ATDrive 0.8.0 is available", with what it is and what saying yes does.
-}
banner : (Msg -> msg) -> Model -> Html msg
banner toMsg model =
    case offered model of
        Nothing ->
            text ""

        Just ( next, installed ) ->
            div [ class "update card", Attr.attribute "role" "region", Attr.attribute "aria-label" "Update" ]
                [ p []
                    [ strong [] [ text ("ATDrive " ++ nameNextTo installed next ++ " is available") ]
                    , case installed of
                        Just current ->
                            span [ class "muted" ] [ text (" · you have " ++ nameNextTo (Just next) current) ]

                        Nothing ->
                            text ""
                    ]
                , -- Its fingerprint, to compare with the published release's (a self-hosted build's
                  -- differs).
                  p [ class "muted" ]
                    [ text "Fingerprint "
                    , span [ class "fingerprint", Attr.title next.fingerprint ] [ text (grouped next.fingerprint) ]
                    , text " · "
                    , aboutUpdate installed next
                    ]
                , div [ class "actions" ]
                    [ button [ class "primary", onClick (toMsg (Accept next.fingerprint)), Attr.disabled model.accepting ]
                        [ text
                            (if model.accepting then
                                "Updating…"

                             else
                                "Update"
                            )
                        ]
                    , button [ onClick (toMsg (NotNow next.fingerprint)), Attr.disabled model.accepting ] [ text "Not now" ]
                    ]
                ]


{-| For the footer: the version and the installed release's fingerprint; and an update, if one
was put off.
-}
footerText : (Msg -> msg) -> Model -> List (Html msg)
footerText toMsg model =
    let
        installed =
            model.status |> Maybe.andThen .installed

        version =
            case installed of
                Just release ->
                    [ text ("ATDrive " ++ release.version ++ " · release ")
                    , span [ class "fingerprint", Attr.title release.fingerprint ] [ text (grouped release.fingerprint) ]
                    ]

                Nothing ->
                    [ text ("ATDrive " ++ model.version) ]

        updates =
            case ( model.status, offered model ) of
                ( Just { available, pinned }, Nothing ) ->
                    case ( available, pinned, model.check ) of
                        ( Just next, _, _ ) ->
                            [ text (" · " ++ nameNextTo installed next ++ " is available: ")
                            , button [ class "link", onClick (toMsg (Accept next.fingerprint)), Attr.disabled model.accepting ] [ text "update" ]
                            ]

                        ( Nothing, True, NotAsked ) ->
                            [ text " · ", button [ class "link", onClick (toMsg CheckNow) ] [ text "Check for updates" ] ]

                        ( Nothing, True, Checking ) ->
                            [ text " · Checking for updates…" ]

                        ( Nothing, True, Checked ) ->
                            [ text " · Up to date" ]

                        ( Nothing, False, _ ) ->
                            []

                _ ->
                    []
    in
    version ++ updates
