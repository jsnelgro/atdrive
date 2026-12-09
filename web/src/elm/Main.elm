port module Main exposing (main)

{-| The page: what's shown, and what the person did. Everything else happens in the worker
(`Worker`), which this talks to in `Protocol` messages.
-}

import Browser
import Browser.Navigation as Nav
import Dict exposing (Dict)
import Drive.Sort as Sort exposing (Sort)
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Html exposing (Html, a, button, div, footer, form, h1, h2, header, iframe, img, input, label, li, main_, nav, ol, p, section, span, text, ul)
import Html.Attributes as Attr exposing (class, href)
import Html.Events exposing (onClick, onInput, onSubmit)
import Http
import Json.Decode as Decode
import Link
import MarkdownView
import Mime
import Protocol exposing (FromWorker(..), ShareView, ToWorker(..))
import Task
import Time
import Timestamp
import Url exposing (Url)



-- PORTS


port toWorker : Decode.Value -> Cmd msg


port fromWorker : (Decode.Value -> msg) -> Sub msg



-- MODEL


{-| When this copy of the page was built (RFC 3339), and from which commit (`+` if it had
uncommitted changes), for the footer.
-}
type alias Flags =
    { origin : String
    , built : String
    , commit : String
    }


type alias Model =
    { key : Nav.Key
    , origin : String
    , built : String
    , commit : String
    , zone : Time.Zone
    , page : Page
    , nextRequest : Int
    , sort : Sort
    , renderMarkdown : Bool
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
    , markdown : Dict String (Result String String)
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
    | GotZone Time.Zone
    | SortBy Sort.Key
    | RenderMarkdown Bool
    | GotMarkdown String (Result Http.Error String)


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
        , built = flags.built
        , commit = flags.commit
        , zone = Time.utc
        , page = Home { input = "", problem = Nothing }
        , nextRequest = 1
        , sort = Sort.default
        , renderMarkdown = True
        }
        |> Tuple.mapSecond (\cmd -> Cmd.batch [ cmd, Task.perform GotZone Time.here ])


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

        GotZone zone ->
            ( { model | zone = zone }, Cmd.none )

        SortBy key ->
            ( { model | sort = Sort.toggle key model.sort }, Cmd.none )

        RenderMarkdown render ->
            ( { model | renderMarkdown = render }, Cmd.none )

        GotMarkdown file result ->
            mapViewer
                (\v ->
                    ( { v
                        | markdown =
                            Dict.insert file
                                (Result.mapError (\_ -> "it couldn't be read") result)
                                v.markdown
                      }
                    , Cmd.none
                    )
                )
                model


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
                        , markdown = Dict.empty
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
            mapViewer
                (\v ->
                    ( { v | files = Dict.insert file (Ready { url = url, downloadUrl = downloadUrl }) v.files }
                    , -- Markdown is fetched to render (the service worker serves it, from this tab's worker).
                      case Tree.get file v.share.tree of
                        Just node ->
                            if isMarkdown node then
                                Http.get { url = url, expect = Http.expectString (GotMarkdown file) }

                            else
                                Cmd.none

                        Nothing ->
                            Cmd.none
                    )
                )
                model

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
                [ text
                    ("Built "
                        ++ (Timestamp.parse model.built |> Maybe.map (Timestamp.formatDateTime model.zone) |> Maybe.withDefault model.built)
                        ++ " · "
                        ++ model.commit
                    )
                ]
            ]
        ]
    }


page : Model -> Html Msg
page model =
    case model.page of
        Home home ->
            section [ class "card home" ]
                [ h1 [] [ text "Open a shared link" ]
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
            section [ class "card status", Attr.attribute "aria-live" "polite", Attr.attribute "aria-label" "Opening" ]
                [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] [] ]

        Failed { title, detail } ->
            section [ class "card failed", Attr.attribute "role" "alert" ]
                [ h1 [] [ text title ]
                , p [] [ text detail ]
                , a [ href "/", class "button" ] [ text "Open another link" ]
                ]

        Viewing viewer ->
            viewShare model viewer


viewShare : Model -> Viewer -> Html Msg
viewShare model viewer =
    let
        share =
            viewer.share

        selected =
            viewer.selected |> Maybe.andThen (\id -> Tree.get id share.tree)
    in
    section [ class "share" ]
        [ div [ class "share-head" ]
            [ if share.isFile then
                text ""

              else
                path viewer
            , shareInfo viewer
            ]
        , div
            [ class
                (if selected == Nothing || share.isFile then
                    "panes"

                 else
                    "panes with-file"
                )
            ]
            [ if share.isFile then
                text ""

              else
                listing model viewer
            , case selected of
                Just node ->
                    fileView model viewer node

                Nothing ->
                    text ""
            ]
        , -- Where an unreadable record sits is unknown: it's counted at the top of the share.
          if List.isEmpty share.tree.unreadable || viewer.folder /= Nothing then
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
                    )
                ]
        ]


{-| Who shared it, whether it's encrypted, and the link to open it in the app (`atdrive://`,
which adds it to your drive or downloads it with the native client).
-}
shareInfo : Viewer -> Html Msg
shareInfo viewer =
    let
        share =
            viewer.share
    in
    p [ class "meta muted" ]
        [ span [] [ text (Maybe.map ((++) "@") share.ownerHandle |> Maybe.withDefault share.ownerDid) ]
        , if share.encrypted then
            span [ class "badge encrypted" ] [ text "Encrypted" ]

          else
            span [ class "badge" ] [ text "Not encrypted" ]
        , case Link.parse viewer.link of
            Just link ->
                a [ class "subtle", href (Link.atdriveUrl link) ] [ text "Open in ATDrive app" ]

            Nothing ->
                text ""
        ]


{-| The page's heading: where you are, from the share down.
-}
path : Viewer -> Html Msg
path viewer =
    let
        trail =
            case viewer.folder of
                Just id ->
                    Tree.ancestors id viewer.share.tree ++ List.filterMap identity [ Tree.get id viewer.share.tree ]

                Nothing ->
                    []

        crumbs =
            ( Nothing, viewer.share.name ) :: List.map (\node -> ( Just node.id, node.name )) trail

        last =
            List.length crumbs - 1
    in
    nav [ class "path", Attr.attribute "aria-label" "Folder" ]
        [ h1 []
            (List.indexedMap
                (\i ( folder, name ) ->
                    if i == last then
                        span [ class "crumb", Attr.attribute "aria-current" "page" ] [ text name ]

                    else
                        span [ class "crumb" ] [ button [ class "link", onClick (OpenFolder folder) ] [ text name ] ]
                )
                crumbs
            )
        ]


listing : Model -> Viewer -> Html Msg
listing model viewer =
    let
        items =
            Tree.children viewer.folder viewer.share.tree |> Sort.sort model.sort
    in
    div [ class "listing", Attr.attribute "role" "region", Attr.attribute "aria-label" "Contents" ]
        [ div [ class "list-head" ]
            [ span [] []
            , column model Sort.Name "Name"
            , column model Sort.Size "Size"
            , column model Sort.Created "Created"
            , column model Sort.Modified "Modified"
            ]
        , if List.isEmpty items then
            p [ class "empty muted" ] [ text "Empty folder" ]

          else
            ul [] (List.map (row model viewer) items)
        ]


{-| A column heading, which sorts by it.
-}
column : Model -> Sort.Key -> String -> Html Msg
column model key name =
    let
        current =
            model.sort.key == key
    in
    button
        [ class
            ("column "
                ++ String.toLower name
                ++ (if current then
                        " current"

                    else
                        ""
                   )
            )
        , onClick (SortBy key)
        , Attr.attribute "aria-sort"
            (if not current then
                "none"

             else if model.sort.ascending then
                "ascending"

             else
                "descending"
            )
        ]
        [ text name
        , span [ class "arrow", Attr.attribute "aria-hidden" "true" ]
            [ text
                (if not current then
                    ""

                 else if model.sort.ascending then
                    "↑"

                 else
                    "↓"
                )
            ]
        ]


row : Model -> Viewer -> Node -> Html Msg
row model viewer node =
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
            , span [ class "created muted" ] [ text (day model node.createdAt) ]
            , span [ class "modified muted" ] [ text (day model node.modifiedAt) ]
            ]
        ]


day : Model -> Maybe String -> String
day model =
    Maybe.andThen Timestamp.parse >> Maybe.map (Timestamp.formatDay model.zone) >> Maybe.withDefault ""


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


isMarkdown : Node -> Bool
isMarkdown node =
    Mime.fromName node.name == "text/markdown"


fileView : Model -> Viewer -> Node -> Html Msg
fileView model viewer node =
    let
        mimeType =
            Mime.fromName node.name

        time label value =
            value
                |> Maybe.andThen Timestamp.parse
                |> Maybe.map (\t -> label ++ " " ++ Timestamp.formatDateTime model.zone t)
    in
    div [ class "file card" ]
        [ div [ class "file-head" ]
            [ (if viewer.share.isFile then
                h1

               else
                h2
              )
                []
                [ text node.name ]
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
                        , time "Created" node.createdAt
                        , time "Modified" node.modifiedAt
                        ]
                    )
                )
            ]
        , case Dict.get node.id viewer.files of
            Just (Ready { url, downloadUrl }) ->
                div []
                    [ if isMarkdown node then
                        markdownPreview model viewer node url

                      else
                        preview (Mime.preview mimeType) node.name url
                    , a [ class "button primary", href downloadUrl, Attr.download node.name ] [ text "Download" ]
                    ]

            Just (Unavailable message) ->
                p [ class "problem" ] [ text ("Can't be downloaded: " ++ message) ]

            _ ->
                div [ class "status" ] [ div [ class "spinner" ] [] ]
        ]


{-| Markdown, rendered or as source.
-}
markdownPreview : Model -> Viewer -> Node -> String -> Html Msg
markdownPreview model viewer node url =
    let
        toggle =
            div [ class "segmented", Attr.attribute "role" "group", Attr.attribute "aria-label" "Show" ]
                [ button [ onClick (RenderMarkdown True), Attr.attribute "aria-pressed" (boolText model.renderMarkdown) ] [ text "Rendered" ]
                , button [ onClick (RenderMarkdown False), Attr.attribute "aria-pressed" (boolText (not model.renderMarkdown)) ] [ text "Source" ]
                ]
    in
    div []
        [ toggle
        , if not model.renderMarkdown then
            preview Mime.Text node.name url

          else
            case Dict.get node.id viewer.markdown of
                Nothing ->
                    div [ class "preview status" ] [ div [ class "spinner" ] [] ]

                Just (Err why) ->
                    p [ class "problem" ] [ text ("Can't be shown: " ++ why) ]

                Just (Ok source) ->
                    case MarkdownView.view source of
                        Ok rendered ->
                            div [ class "preview tall document" ] [ rendered ]

                        Err why ->
                            div []
                                [ p [ class "problem" ] [ text ("Can't be rendered: " ++ why) ]
                                , preview Mime.Text node.name url
                                ]
        ]


boolText : Bool -> String
boolText b =
    if b then
        "true"

    else
        "false"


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
            -- Chrome's viewer without its toolbar (its drawing and editing tools): this is
            -- read-only. Other browsers ignore the fragment.
            div [ class "preview tall" ] [ iframe [ Attr.src (url ++ "#toolbar=0&navpanes=0&view=FitH"), Attr.title name ] [] ]

        Mime.Text ->
            -- Served as plain text with `Content-Security-Policy: sandbox` (src/ts/services/files.ts),
            -- which sandboxes it. Not with the iframe's `sandbox` attribute: a sandboxed frame's
            -- origin is opaque, and its request would bypass the service worker.
            div [ class "preview tall" ] [ iframe [ Attr.src url, Attr.title name ] [] ]

        Mime.NoPreview ->
            text ""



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
