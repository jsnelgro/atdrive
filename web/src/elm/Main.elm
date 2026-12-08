port module Main exposing (main)

{-| The page: what's shown, and what the person did. Everything else happens in the worker
(`Worker`), which this talks to in `Protocol` messages.
-}

import Browser
import Browser.Navigation as Nav
import Dict exposing (Dict)
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Html exposing (Html, a, button, div, footer, form, h1, h2, header, iframe, img, input, label, li, main_, nav, ol, p, section, span, strong, text, ul)
import Html.Attributes as Attr exposing (class, href)
import Html.Events exposing (onClick, onInput, onSubmit)
import Json.Decode as Decode
import Link
import Mime
import Protocol exposing (FromWorker(..), ShareView, ToWorker(..))
import Url exposing (Url)



-- PORTS


port toWorker : Decode.Value -> Cmd msg


port fromWorker : (Decode.Value -> msg) -> Sub msg



-- MODEL


type alias Flags =
    { origin : String }


type alias Model =
    { key : Nav.Key
    , origin : String
    , page : Page
    , nextRequest : Int
    }


type Page
    = Home { input : String, problem : Maybe String }
    | Opening { request : Int, link : String }
    | Failed { title : String, detail : String }
    | Viewing Viewer


type alias Viewer =
    { link : String
    , share : ShareView
    , folder : Maybe String
    , selected : Maybe String
    , files : Dict String FileState
    , requests : Dict Int String
    }


type FileState
    = Preparing
    | Ready { url : String, downloadUrl : String }
    | Unavailable String


type Msg
    = UrlRequested Browser.UrlRequest
    | UrlChanged Url
    | Typed String
    | Submitted
    | FromWorker Decode.Value
    | OpenFolder (Maybe String)
    | Select Node
    | CloseFile


main : Program Flags Model Msg
main =
    Browser.application
        { init = init
        , update = update
        , view = view
        , subscriptions = \_ -> fromWorker FromWorker
        , onUrlRequest = UrlRequested
        , onUrlChange = UrlChanged
        }


init : Flags -> Url -> Nav.Key -> ( Model, Cmd Msg )
init flags url key =
    route url
        { key = key
        , origin = flags.origin
        , page = Home { input = "", problem = Nothing }
        , nextRequest = 1
        }


{-| What an address shows: a link opens its share; anything else is the start page.
-}
route : Url -> Model -> ( Model, Cmd Msg )
route url model =
    case Link.fromUrl url of
        Just _ ->
            let
                text =
                    Url.toString url
            in
            case model.page of
                Viewing viewer ->
                    if viewer.link == text then
                        ( model, Cmd.none )

                    else
                        open text model

                Opening opening ->
                    if opening.link == text then
                        ( model, Cmd.none )

                    else
                        open text model

                _ ->
                    open text model

        Nothing ->
            if String.startsWith "/file/" url.path then
                -- Reached the page instead of the service worker: the tab that served it is gone.
                ( { model
                    | page =
                        Failed
                            { title = "This file isn't available here any more"
                            , detail = "Files are served by the page their link was opened in, and that page was closed. Open the link again."
                            }
                  }
                , Cmd.none
                )

            else if url.path == "/open" then
                ( { model
                    | page =
                        Failed
                            { title = "This link is incomplete"
                            , detail = "It's missing what comes after # (the share's address). Ask for the whole link."
                            }
                  }
                , Cmd.none
                )

            else
                ( { model | page = Home { input = "", problem = Nothing } }, Cmd.none )


open : String -> Model -> ( Model, Cmd Msg )
open link model =
    ( { model | page = Opening { request = model.nextRequest, link = link }, nextRequest = model.nextRequest + 1 }
    , send (OpenLink { request = model.nextRequest, link = link })
    )


send : ToWorker -> Cmd msg
send =
    Protocol.encodeToWorker >> toWorker



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        UrlRequested (Browser.Internal url) ->
            if String.startsWith "/file/" url.path then
                ( model, Nav.load (Url.toString url) )

            else
                ( model, Nav.pushUrl model.key (Url.toString url) )

        UrlRequested (Browser.External url) ->
            ( model, Nav.load url )

        UrlChanged url ->
            route url model

        Typed input ->
            case model.page of
                Home _ ->
                    ( { model | page = Home { input = input, problem = Nothing } }, Cmd.none )

                _ ->
                    ( model, Cmd.none )

        Submitted ->
            case model.page of
                Home { input } ->
                    case Link.parse input of
                        Just link ->
                            -- Through the address bar, so the page's address is the share's.
                            ( model, Nav.pushUrl model.key (Link.webUrl model.origin link) )

                        Nothing ->
                            ( { model | page = Home { input = input, problem = Just "That isn't a link to a share." } }, Cmd.none )

                _ ->
                    ( model, Cmd.none )

        FromWorker value ->
            case Decode.decodeValue Protocol.fromWorkerDecoder value of
                Ok fromWorkerMessage ->
                    fromTheWorker fromWorkerMessage model

                Err _ ->
                    ( model, Cmd.none )

        OpenFolder folder ->
            mapViewer (\v -> ( { v | folder = folder, selected = Nothing }, Cmd.none )) model

        Select node ->
            case node.kind of
                File ->
                    mapViewer (select node.id) model

                _ ->
                    mapViewer (\v -> ( { v | folder = Just node.id, selected = Nothing }, Cmd.none )) model

        CloseFile ->
            mapViewer (\v -> ( { v | selected = Nothing }, Cmd.none )) model


{-| Shows a file, asking the worker for it the first time.
-}
select : String -> Viewer -> ( Viewer, Cmd Msg )
select id viewer =
    case Dict.get id viewer.files of
        Just (Ready _) ->
            ( { viewer | selected = Just id }, Cmd.none )

        Just Preparing ->
            ( { viewer | selected = Just id }, Cmd.none )

        _ ->
            let
                request =
                    Dict.size viewer.requests + 1
            in
            ( { viewer
                | selected = Just id
                , files = Dict.insert id Preparing viewer.files
                , requests = Dict.insert request id viewer.requests
              }
            , send (PrepareFile { request = request, file = id })
            )


mapViewer : (Viewer -> ( Viewer, Cmd Msg )) -> Model -> ( Model, Cmd Msg )
mapViewer f model =
    case model.page of
        Viewing viewer ->
            Tuple.mapFirst (\v -> { model | page = Viewing v }) (f viewer)

        _ ->
            ( model, Cmd.none )


fromTheWorker : FromWorker -> Model -> ( Model, Cmd Msg )
fromTheWorker fromWorkerMessage model =
    case ( fromWorkerMessage, model.page ) of
        ( ShareOpened { request, share }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                let
                    viewer =
                        { link = opening.link
                        , share = share
                        , folder = Nothing
                        , selected = Nothing
                        , files = Dict.empty
                        , requests = Dict.empty
                        }
                in
                -- A shared file is shown as the file.
                case ( share.isFile, Tree.children Nothing share.tree ) of
                    ( True, [ file ] ) ->
                        Tuple.mapFirst (\v -> { model | page = Viewing v }) (select file.id viewer)

                    _ ->
                        ( { model | page = Viewing viewer }, Cmd.none )

        ( ShareFailed { request, title, detail }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                ( { model | page = Failed { title = title, detail = detail } }, Cmd.none )

        ( FileReady { file, url, downloadUrl }, Viewing _ ) ->
            mapViewer (\v -> ( { v | files = Dict.insert file (Ready { url = url, downloadUrl = downloadUrl }) v.files }, Cmd.none )) model

        ( FileFailed { file, message }, Viewing _ ) ->
            mapViewer (\v -> ( { v | files = Dict.insert file (Unavailable message) v.files }, Cmd.none )) model

        _ ->
            ( model, Cmd.none )



-- VIEW


view : Model -> Browser.Document Msg
view model =
    { title =
        case model.page of
            Viewing viewer ->
                viewer.share.name ++ " · ATDrive"

            _ ->
                "ATDrive"
    , body =
        [ div [ class "app" ]
            [ header [ class "top" ]
                [ a [ class "wordmark", href "/" ] [ text "ATDrive" ] ]
            , main_ [] [ page model ]
            , footer [ class "foot" ]
                [ text "Read straight from its owner's server, in your browser. A link's key never leaves this page." ]
            ]
        ]
    }


page : Model -> Html Msg
page model =
    case model.page of
        Home home ->
            section [ class "card home" ]
                [ h1 [] [ text "Open a shared link" ]
                , p [ class "muted" ] [ text "Paste a link someone shared with you from ATDrive." ]
                , form [ onSubmit Submitted, class "paste" ]
                    [ label [ Attr.for "link", class "visually-hidden" ] [ text "Link" ]
                    , input
                        [ Attr.id "link"
                        , Attr.value home.input
                        , onInput Typed
                        , Attr.placeholder "https://atdrive.app/open#at=…"
                        , Attr.autofocus True
                        , Attr.attribute "autocomplete" "off"
                        , Attr.spellcheck False
                        ]
                        []
                    , button [ Attr.type_ "submit", class "primary" ] [ text "Open" ]
                    ]
                , case home.problem of
                    Just problem ->
                        p [ class "problem", Attr.attribute "role" "alert" ] [ text problem ]

                    Nothing ->
                        text ""
                ]

        Opening _ ->
            section [ class "card status", Attr.attribute "aria-live" "polite" ]
                [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] []
                , p [] [ text "Opening the share…" ]
                ]

        Failed { title, detail } ->
            section [ class "card failed", Attr.attribute "role" "alert" ]
                [ h1 [] [ text title ]
                , p [] [ text detail ]
                , a [ href "/", class "button" ] [ text "Open another link" ]
                ]

        Viewing viewer ->
            viewShare viewer


viewShare : Viewer -> Html Msg
viewShare viewer =
    let
        share =
            viewer.share

        owner =
            case share.ownerHandle of
                Just handle ->
                    "@" ++ handle

                Nothing ->
                    share.ownerDid
    in
    section [ class "share" ]
        [ div [ class "share-head" ]
            [ div []
                [ h1 [] [ text share.name ]
                , p [ class "muted" ]
                    [ text ("Shared by " ++ owner ++ " · ")
                    , if share.encrypted then
                        span [ class "badge encrypted", Attr.title "Its owner's server can't read it" ] [ text "Encrypted" ]

                      else
                        span [ class "badge" ] [ text "Not encrypted" ]
                    ]
                ]
            , case Link.parse viewer.link of
                Just link ->
                    a [ class "button", href (Link.atdriveUrl link) ] [ text "Open in ATDrive" ]

                Nothing ->
                    text ""
            ]
        , if share.isFile then
            text ""

          else
            breadcrumbs viewer
        , div
            [ class
                (if viewer.selected == Nothing then
                    "panes"

                 else
                    "panes with-file"
                )
            ]
            [ if share.isFile then
                text ""

              else
                listing viewer
            , case viewer.selected |> Maybe.andThen (\id -> Tree.get id share.tree) of
                Just node ->
                    fileView viewer node

                Nothing ->
                    text ""
            ]
        , if List.isEmpty share.tree.unreadable then
            text ""

          else
            p [ class "muted note" ]
                [ text
                    (String.fromInt (List.length share.tree.unreadable)
                        ++ (if List.length share.tree.unreadable == 1 then
                                " item can't be read: "

                            else
                                " items can't be read: "
                           )
                        ++ (share.tree.unreadable |> List.map .reason |> unique |> String.join "; ")
                        ++ "."
                    )
                ]
        ]


breadcrumbs : Viewer -> Html Msg
breadcrumbs viewer =
    let
        trail =
            case viewer.folder of
                Just id ->
                    Tree.ancestors id viewer.share.tree ++ List.filterMap identity [ Tree.get id viewer.share.tree ]

                Nothing ->
                    []
    in
    nav [ class "crumbs", Attr.attribute "aria-label" "Folder" ]
        [ ol []
            (li [] [ crumb Nothing viewer.share.name (List.isEmpty trail) ]
                :: List.indexedMap
                    (\i node -> li [] [ crumb (Just node.id) node.name (i == List.length trail - 1) ])
                    trail
            )
        ]


crumb : Maybe String -> String -> Bool -> Html Msg
crumb folder name current =
    if current then
        span [ Attr.attribute "aria-current" "page" ] [ text name ]

    else
        button [ class "link", onClick (OpenFolder folder) ] [ text name ]


listing : Viewer -> Html Msg
listing viewer =
    let
        items =
            Tree.children viewer.folder viewer.share.tree
    in
    if List.isEmpty items then
        p [ class "empty muted" ] [ text "This folder is empty." ]

    else
        ul [ class "listing" ]
            (List.map (row viewer) items)


row : Viewer -> Node -> Html Msg
row viewer node =
    li
        [ class
            (if viewer.selected == Just node.id then
                "selected"

             else
                ""
            )
        ]
        [ button [ class "row", onClick (Select node) ]
            [ span [ class ("icon " ++ iconClass node) ] []
            , span [ class "name" ] [ text node.name ]
            , span [ class "size muted" ]
                [ text
                    (case node.kind of
                        File ->
                            Maybe.map formatSize node.size |> Maybe.withDefault ""

                        _ ->
                            ""
                    )
                ]
            , span [ class "date muted" ] [ text (Maybe.map formatDate node.modifiedAt |> Maybe.withDefault "") ]
            ]
        ]


iconClass : Node -> String
iconClass node =
    case node.kind of
        Folder ->
            "folder"

        Mount ->
            "folder shared"

        File ->
            case Mime.preview (Mime.fromName node.name) of
                Mime.Image ->
                    "image"

                Mime.Video ->
                    "video"

                Mime.Audio ->
                    "audio"

                _ ->
                    "file"


fileView : Viewer -> Node -> Html Msg
fileView viewer node =
    let
        mimeType =
            Mime.fromName node.name
    in
    div [ class "file card" ]
        [ div [ class "file-head" ]
            [ h2 [] [ text node.name ]
            , if viewer.share.isFile then
                text ""

              else
                button [ class "link close", onClick CloseFile, Attr.attribute "aria-label" "Close" ] [ text "×" ]
            ]
        , p [ class "muted" ]
            [ text
                (String.join " · "
                    (List.filterMap identity
                        [ Maybe.map formatSize node.size
                        , Maybe.map (\d -> "modified " ++ formatDate d) node.modifiedAt
                        ]
                    )
                )
            ]
        , case Dict.get node.id viewer.files of
            Just (Ready { url, downloadUrl }) ->
                div []
                    [ preview (Mime.preview mimeType) node.name url
                    , a [ class "button primary", href downloadUrl, Attr.download node.name ] [ text "Download" ]
                    ]

            Just (Unavailable message) ->
                p [ class "problem" ] [ text ("This file can't be downloaded: " ++ message) ]

            _ ->
                div [ class "status" ] [ div [ class "spinner" ] [] ]
        ]


preview : Mime.Preview -> String -> String -> Html msg
preview kind name url =
    case kind of
        Mime.Image ->
            div [ class "preview" ] [ img [ Attr.src url, Attr.alt name ] [] ]

        Mime.Video ->
            div [ class "preview" ] [ Html.video [ Attr.src url, Attr.controls True, Attr.attribute "preload" "metadata" ] [] ]

        Mime.Audio ->
            div [ class "preview" ] [ Html.audio [ Attr.src url, Attr.controls True, Attr.attribute "preload" "metadata" ] [] ]

        Mime.Pdf ->
            div [ class "preview tall" ] [ iframe [ Attr.src url, Attr.title name ] [] ]

        Mime.Text ->
            -- Served as plain text with `Content-Security-Policy: sandbox` (src/ts/services/files.ts),
            -- which sandboxes it. Not with the iframe's `sandbox` attribute: a sandboxed frame's
            -- origin is opaque, and its request would bypass the service worker.
            div [ class "preview tall" ] [ iframe [ Attr.src url, Attr.title name ] [] ]

        Mime.NoPreview ->
            p [ class "muted" ] [ strong [] [ text "No preview. " ], text "Download it to open it." ]



-- FORMATTING


formatSize : Int -> String
formatSize bytes =
    let
        f : Float -> String -> String
        f value unit =
            let
                rounded =
                    if value < 10 then
                        toFloat (round (value * 10)) / 10

                    else
                        toFloat (round value)
            in
            String.fromFloat rounded ++ " " ++ unit
    in
    if bytes < 1000 then
        String.fromInt bytes
            ++ (if bytes == 1 then
                    " byte"

                else
                    " bytes"
               )

    else if bytes < 1000000 then
        f (toFloat bytes / 1000) "KB"

    else if bytes < 1000000000 then
        f (toFloat bytes / 1000000) "MB"

    else
        f (toFloat bytes / 1000000000) "GB"


{-| The day of an ISO 8601 time: `2026-12-08`.
-}
formatDate : String -> String
formatDate =
    String.left 10


unique : List String -> List String
unique =
    List.foldr
        (\x acc ->
            if List.member x acc then
                acc

            else
                x :: acc
        )
        []
