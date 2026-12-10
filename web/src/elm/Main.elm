port module Main exposing (main)

{-| The page: what's shown, and what the person did. Everything else happens in the worker
(`Worker`), which this talks to in `Protocol` messages.
-}

import Browser
import Browser.Events
import Browser.Navigation as Nav
import Dict exposing (Dict)
import Drive.Device as Device exposing (Lock(..), Refusal(..))
import Drive.Offline as Offline
import Drive.Sort as Sort exposing (Sort)
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Html exposing (Html, a, button, div, footer, form, h1, h2, header, iframe, img, input, label, li, main_, nav, ol, p, section, span, text, ul)
import Html.Attributes as Attr exposing (class, href)
import Html.Events exposing (onClick, onInput, onSubmit)
import Http
import Json.Decode as Decode
import Link
import Location
import MarkdownView
import Mime
import Protocol exposing (Account, FromWorker(..), OfflineState, Pending, ShareView, Source(..), SyncState, ToWorker(..), Unlocking(..))
import Set exposing (Set)
import Task
import Time
import Timestamp
import Url exposing (Url)



-- PORTS


port toWorker : Decode.Value -> Cmd msg


port fromWorker : (Decode.Value -> msg) -> Sub msg


{-| The window got focus (src/ts/main.ts): a moment to sync.
-}
port windowFocused : (Decode.Value -> msg) -> Sub msg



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
    , account : AccountState
    , url : Url
    , pending : List Pending
    , sync : Maybe SyncState
    , offline : Maybe OfflineState
    , pins : Set String
    , available : Set String
    , visible : Bool
    }


type AccountState
    = Checking
    | Out
    | In Account


type Page
    = Home HomeForm
    | Starting
    | SigningIn
    | Opening { request : Int, link : String, source : Source }
    | Failed { title : String, detail : String }
    | Locked LockScreen
    | Viewing Viewer


{-| The account's drive is encrypted, and this browser can't read it yet (`Drive.Device`).
`request`: what the worker is doing about it (unlocking, or checking for an approval), if
anything; `busy` if the person is waiting on it.
-}
type alias LockScreen =
    { request : Int
    , busy : Bool
    , locked : Device.Locked
    , recoveryKey : String
    }


{-| The start page, signed out: signing in, or opening a link.
-}
type alias HomeForm =
    { input : String
    , problem : Maybe String
    , handle : String
    , signInProblem : Maybe String
    , signingIn : Bool
    }


emptyForm : HomeForm
emptyForm =
    { input = "", problem = Nothing, handle = "", signInProblem = Nothing, signingIn = False }


{-| A share or your drive, open. `link`: a share's own address (`Link.webUrl`, without a path).
`folder` and `selected` are where the page's address says (`Location`); `notFound`, the path it
gave, if it went further than what's there.
-}
type alias Viewer =
    { source : Source
    , link : String
    , share : ShareView
    , folder : Maybe String
    , selected : Maybe String
    , notFound : Maybe String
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
    | TypedHandle String
    | SubmittedSignIn
    | SignOutClicked
    | FromWorker Decode.Value
    | GotZone Time.Zone
    | SortBy Sort.Key
    | RenderMarkdown Bool
    | GotMarkdown String (Result Http.Error String)
    | Unlock Unlocking
    | TypedRecoveryKey String
    | CheckApproval
    | VisibilityChanged Browser.Events.Visibility
    | Poll
    | KeepOffline String Bool


main : Program Flags Model Msg
main =
    Browser.application
        { init = init
        , update = update
        , view = view
        , subscriptions = subscriptions
        , onUrlRequest = UrlRequested
        , onUrlChange = UrlChanged
        }


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.batch
        [ pageSubscriptions model
        , Browser.Events.onVisibilityChange VisibilityChanged
        , windowFocused (\_ -> Poll)
        , case model.account of
            In _ ->
                -- The drive is synced while it's in view (write notifications need a server).
                if model.visible then
                    Time.every 60000 (\_ -> Poll)

                else
                    Sub.none

            _ ->
                Sub.none
        ]


pageSubscriptions : Model -> Sub Msg
pageSubscriptions model =
    case model.page of
        Locked { busy, locked } ->
            case ( busy, locked.lock ) of
                ( False, Waiting _ ) ->
                    -- Until one of the drive's devices approves this browser.
                    Sub.batch [ fromWorker FromWorker, Time.every 5000 (\_ -> CheckApproval) ]

                _ ->
                    fromWorker FromWorker

        _ ->
            fromWorker FromWorker


init : Flags -> Url -> Nav.Key -> ( Model, Cmd Msg )
init flags url key =
    route url
        { key = key
        , origin = flags.origin
        , built = flags.built
        , commit = flags.commit
        , zone = Time.utc
        , page = Starting
        , nextRequest = 1
        , sort = Sort.default
        , renderMarkdown = True
        , account = Checking
        , url = url
        , pending = []
        , sync = Nothing
        , offline = Nothing
        , pins = Set.empty
        , available = Set.empty
        , visible = True
        }
        |> Tuple.mapSecond (\cmd -> Cmd.batch [ send Restore, cmd, Task.perform GotZone Time.here ])


{-| What an address shows: a link opens its share; the start page is your drive, or signing in;
`/oauth/callback` finishes signing in. Where in the share or the drive is in the fragment too
(`Location`): moving around is going to an address, so Back and Forward, and a copied address,
go where the page was.
-}
route : Url -> Model -> ( Model, Cmd Msg )
route url modelBefore =
    let
        model =
            { modelBefore | url = url }
    in
    case Link.fromUrl url of
        Just link ->
            let
                text =
                    Link.webUrl model.origin link
            in
            case model.page of
                Viewing viewer ->
                    if viewer.link == text then
                        goTo viewer model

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

            else if url.path == "/oauth/callback" then
                case model.page of
                    SigningIn ->
                        ( model, Cmd.none )

                    _ ->
                        -- What the sign-in page sent back: in the fragment (or the query, for
                        -- an error some servers report there).
                        ( { model | page = SigningIn }
                        , send (CompleteSignIn { params = Maybe.withDefault "" (orElse url.fragment url.query) })
                        )

            else
                case ( model.account, model.page ) of
                    ( Checking, _ ) ->
                        ( { model | page = Starting }, Cmd.none )

                    ( Out, Home _ ) ->
                        ( model, Cmd.none )

                    ( Out, _ ) ->
                        ( { model | page = Home emptyForm }, Cmd.none )

                    ( In _, Viewing viewer ) ->
                        if viewer.source == FromHome then
                            goTo viewer model

                        else
                            openHome model

                    ( In _, Opening { source } ) ->
                        if source == FromHome then
                            ( model, Cmd.none )

                        else
                            openHome model

                    ( In _, _ ) ->
                        openHome model


{-| Shows where the page's address says, in what's open.
-}
goTo : Viewer -> Model -> ( Model, Cmd Msg )
goTo viewer model =
    Tuple.mapFirst (\v -> { model | page = Viewing v }) (locate model.url viewer)


locate : Url -> Viewer -> ( Viewer, Cmd Msg )
locate url viewer =
    let
        tree =
            viewer.share.tree
    in
    case ( viewer.share.isFile, Tree.children Nothing tree ) of
        ( True, [ file ] ) ->
            -- A shared file is shown as the file.
            select file.id viewer

        _ ->
            let
                wanted =
                    Location.fromUrl url

                resolved =
                    Location.resolve wanted tree

                located =
                    { viewer
                        | notFound =
                            if resolved.found then
                                Nothing

                            else
                                Just (Location.display wanted)
                    }
            in
            case resolved.node of
                Just node ->
                    if node.kind == File then
                        select node.id { located | folder = Tree.ancestors node.id tree |> List.reverse |> List.head |> Maybe.map .id }

                    else
                        ( { located | folder = Just node.id, selected = Nothing }, Cmd.none )

                Nothing ->
                    ( { located | folder = Nothing, selected = Nothing }, Cmd.none )


{-| The page's address for a node in what's open (`Nothing`: the top).
-}
addressOf : Viewer -> Maybe String -> String
addressOf viewer node =
    let
        trail =
            node |> Maybe.map (\id -> Location.steps id viewer.share.tree) |> Maybe.withDefault []
    in
    case viewer.source of
        FromLink ->
            Location.shareUrl viewer.link trail

        FromHome ->
            Location.homeUrl trail


{-| An address from its path on (what signing in comes back to).
-}
fromPath : Url -> String
fromPath url =
    url.path
        ++ (Maybe.map ((++) "?") url.query |> Maybe.withDefault "")
        ++ (Maybe.map ((++) "#") url.fragment |> Maybe.withDefault "")


{-| A page of this site to go back to: a path on this origin, and not signing in again.
-}
ownPage : String -> Maybe String
ownPage address =
    if String.startsWith "/" address && not (String.startsWith "//" address) && not (String.contains "\\" address) && not (String.startsWith "/oauth/" address) then
        Just address

    else
        Nothing


orElse : Maybe a -> Maybe a -> Maybe a
orElse second first =
    case first of
        Just _ ->
            first

        Nothing ->
            second


open : String -> Model -> ( Model, Cmd Msg )
open link model =
    ( { model | page = Opening { request = model.nextRequest, link = link, source = FromLink }, nextRequest = model.nextRequest + 1 }
    , send (OpenLink { request = model.nextRequest, link = link })
    )


openHome : Model -> ( Model, Cmd Msg )
openHome model =
    ( { model | page = Opening { request = model.nextRequest, link = "", source = FromHome }, nextRequest = model.nextRequest + 1 }
    , send (OpenHome { request = model.nextRequest })
    )


send : ToWorker -> Cmd msg
send =
    Protocol.encodeToWorker >> toWorker


{-| Asks for the drive to be brought up to date (the worker skips it if it just was).
-}
syncNow : Model -> Cmd msg
syncNow model =
    case model.account of
        In _ ->
            send (SyncNow { force = False })

        _ ->
            Cmd.none



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        UrlRequested (Browser.Internal url) ->
            if String.startsWith "/file/" url.path then
                ( model, Nav.load (Url.toString url) )

            else if url == model.url then
                -- Already here: not another step in the history.
                ( model, Cmd.none )

            else
                ( model, Nav.pushUrl model.key (Url.toString url) )

        UrlRequested (Browser.External url) ->
            ( model, Nav.load url )

        UrlChanged url ->
            route url model

        Typed input ->
            mapForm (\form -> ( { form | input = input, problem = Nothing }, Cmd.none )) model

        Submitted ->
            mapForm
                (\form ->
                    case Link.parse form.input of
                        Just link ->
                            -- Through the address bar, so the page's address is the share's (where
                            -- in it, too, for one of this client's own addresses).
                            ( form
                            , Nav.pushUrl model.key
                                (Location.shareUrl (Link.webUrl model.origin link)
                                    (Url.fromString (String.trim form.input) |> Maybe.map Location.fromUrl |> Maybe.withDefault [])
                                )
                            )

                        Nothing ->
                            ( { form | problem = Just "That isn't a link to a share." }, Cmd.none )
                )
                model

        TypedHandle handle ->
            mapForm (\form -> ( { form | handle = handle, signInProblem = Nothing }, Cmd.none )) model

        SubmittedSignIn ->
            mapForm
                (\form ->
                    if String.isEmpty (String.trim form.handle) then
                        ( form, Cmd.none )

                    else
                        -- Back here once signed in: a pasted address into your drive still goes there.
                        ( { form | signingIn = True, signInProblem = Nothing }
                        , send (SignIn { input = form.handle, returnTo = fromPath model.url })
                        )
                )
                model

        SignOutClicked ->
            ( model, send SignOut )

        FromWorker value ->
            case Decode.decodeValue Protocol.fromWorkerDecoder value of
                Ok fromWorkerMessage ->
                    fromTheWorker fromWorkerMessage model

                Err _ ->
                    ( model, Cmd.none )

        GotZone zone ->
            ( { model | zone = zone }, Cmd.none )

        SortBy key ->
            ( { model | sort = Sort.toggle key model.sort }, Cmd.none )

        RenderMarkdown render ->
            ( { model | renderMarkdown = render }, Cmd.none )

        Unlock how ->
            case model.page of
                Locked screen ->
                    ( { model | page = Locked { screen | request = model.nextRequest, busy = True }, nextRequest = model.nextRequest + 1 }
                    , send (UnlockHome { request = model.nextRequest, how = how })
                    )

                _ ->
                    ( model, Cmd.none )

        TypedRecoveryKey key ->
            case model.page of
                Locked screen ->
                    ( { model | page = Locked { screen | recoveryKey = key } }, Cmd.none )

                _ ->
                    ( model, Cmd.none )

        CheckApproval ->
            case model.page of
                Locked screen ->
                    ( { model | page = Locked { screen | request = model.nextRequest }, nextRequest = model.nextRequest + 1 }
                    , send (OpenHome { request = model.nextRequest })
                    )

                _ ->
                    ( model, Cmd.none )

        VisibilityChanged Browser.Events.Visible ->
            ( { model | visible = True }, syncNow model )

        VisibilityChanged Browser.Events.Hidden ->
            ( { model | visible = False }, Cmd.none )

        Poll ->
            ( model, syncNow model )

        KeepOffline id on ->
            ( model, send (Protocol.KeepOffline { id = id, on = on }) )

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
            , send (PrepareFile { request = request, file = id, from = viewer.source })
            )


mapForm : (HomeForm -> ( HomeForm, Cmd Msg )) -> Model -> ( Model, Cmd Msg )
mapForm f model =
    case model.page of
        Home form ->
            Tuple.mapFirst (\v -> { model | page = Home v }) (f form)

        _ ->
            ( model, Cmd.none )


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
        ( ShareOpened { request, share }, Locked screen ) ->
            -- Unlocked.
            if request /= screen.request then
                ( model, Cmd.none )

            else
                fromTheWorker fromWorkerMessage { model | page = Opening { request = request, link = "", source = FromHome } }

        ( ShareFailed { request }, Locked screen ) ->
            if request /= screen.request then
                ( model, Cmd.none )

            else
                fromTheWorker fromWorkerMessage { model | page = Opening { request = request, link = "", source = FromHome } }

        ( HomeLocked { request, locked }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                ( { model | page = Locked { request = request, busy = False, locked = locked, recoveryKey = "" } }, Cmd.none )

        ( HomeLocked { request, locked }, Locked screen ) ->
            if request /= screen.request then
                ( model, Cmd.none )

            else
                ( { model
                    | page =
                        Locked
                            { screen
                                | busy = False
                                , locked = locked
                                , recoveryKey =
                                    if locked.problem == Nothing then
                                        ""

                                    else
                                        screen.recoveryKey
                            }
                  }
                , Cmd.none
                )

        ( ShareOpened { request, share }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                let
                    viewer =
                        { source = opening.source
                        , link = opening.link
                        , share = share
                        , folder = Nothing
                        , selected = Nothing
                        , notFound = Nothing
                        , files = Dict.empty
                        , requests = Dict.empty
                        , markdown = Dict.empty
                        }
                in
                goTo viewer model

        ( ShareFailed { request, title, detail }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                ( { model | page = Failed { title = title, detail = detail } }, Cmd.none )

        ( SignedIn { account, returnTo }, _ ) ->
            let
                signedIn =
                    { model | account = In account }
            in
            if model.url.path == "/oauth/callback" then
                ( signedIn, Nav.replaceUrl model.key (returnTo |> Maybe.andThen ownPage |> Maybe.withDefault "/") )

            else
                route model.url signedIn

        ( SignedOut, _ ) ->
            let
                signedOut =
                    { model | account = Out, pending = [], sync = Nothing, offline = Nothing, pins = Set.empty, available = Set.empty }
            in
            case model.page of
                Viewing viewer ->
                    if viewer.source == FromHome then
                        ( { signedOut | page = Home emptyForm }, Nav.pushUrl model.key "/" )

                    else
                        ( signedOut, Cmd.none )

                _ ->
                    route model.url signedOut

        ( PendingShares shares, _ ) ->
            ( { model | pending = shares }, Cmd.none )

        ( HomeChanged { share }, Viewing viewer ) ->
            if viewer.source == FromHome then
                let
                    -- A file that changed is asked for again (its chunks are new).
                    version tree id =
                        Tree.get id tree |> Maybe.map (\n -> ( n.size, n.modifiedAt, n.sha256 ))

                    same id _ =
                        version viewer.share.tree id == version share.tree id
                in
                goTo { viewer | share = share, files = Dict.filter same viewer.files, markdown = Dict.filter same viewer.markdown } model

            else
                ( model, Cmd.none )

        ( HomeChanged { share }, Failed _ ) ->
            -- Your drive couldn't be reached, and now it could.
            case ( model.account, Link.fromUrl model.url ) of
                ( In _, Nothing ) ->
                    goTo
                        { source = FromHome
                        , link = ""
                        , share = share
                        , folder = Nothing
                        , selected = Nothing
                        , notFound = Nothing
                        , files = Dict.empty
                        , requests = Dict.empty
                        , markdown = Dict.empty
                        }
                        model

                _ ->
                    ( model, Cmd.none )

        ( Syncing state, _ ) ->
            ( { model | sync = Just state }, Cmd.none )

        ( Offline state, _ ) ->
            ( { model | offline = Just state, pins = Set.fromList state.pinned, available = Set.fromList state.available }, Cmd.none )

        ( GoSignIn { url }, _ ) ->
            ( model, Nav.load url )

        ( SignInFailed { message }, SigningIn ) ->
            ( { model | page = Failed { title = "Couldn't sign in", detail = message } }, Cmd.none )

        ( SignInFailed { message }, Home form ) ->
            ( { model | page = Home { form | signInProblem = Just message, signingIn = False } }, Cmd.none )

        ( SignInFailed _, Starting ) ->
            route model.url { model | account = Out }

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
                -- Where you are, then the share: what the history lists.
                (orElse viewer.folder viewer.selected
                    |> Maybe.andThen (\id -> Tree.get id viewer.share.tree)
                    |> Maybe.andThen
                        (\node ->
                            if viewer.share.isFile then
                                Nothing

                            else
                                Just node
                        )
                    |> Maybe.map (\node -> node.name ++ " · ")
                    |> Maybe.withDefault ""
                )
                    ++ viewer.share.name
                    ++ " · ATDrive"

            _ ->
                "ATDrive"
    , body =
        [ div [ class "app" ]
            [ header [ class "top" ]
                [ a [ class "wordmark", href "/" ] [ text "ATDrive" ]
                , accountArea model
                ]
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


{-| Who's signed in, and signing out; or a way to sign in.
-}
accountArea : Model -> Html Msg
accountArea model =
    case model.account of
        In account ->
            div [ class "account" ]
                [ span [ class "who", Attr.title account.did ] [ text (Maybe.map ((++) "@") account.handle |> Maybe.withDefault account.did) ]
                , button [ class "link", onClick SignOutClicked ] [ text "Sign out" ]
                ]

        Out ->
            case model.page of
                Home _ ->
                    text ""

                _ ->
                    a [ class "account subtle", href "/" ] [ text "Sign in" ]

        Checking ->
            text ""


spinner : Html msg
spinner =
    section [ class "card status", Attr.attribute "aria-live" "polite", Attr.attribute "aria-label" "Loading" ]
        [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] [] ]


page : Model -> Html Msg
page model =
    case model.page of
        Starting ->
            spinner

        SigningIn ->
            spinner

        Home home ->
            div [ class "home" ]
                [ section [ class "card" ]
                    [ h1 [] [ text "Sign in" ]
                    , form [ onSubmit SubmittedSignIn, class "paste" ]
                        [ label [ Attr.for "handle", class "visually-hidden" ] [ text "Handle" ]
                        , input
                            [ Attr.id "handle"
                            , Attr.value home.handle
                            , onInput TypedHandle
                            , Attr.placeholder "you.bsky.social"
                            , Attr.autofocus True
                            , Attr.attribute "autocomplete" "username"
                            , Attr.attribute "autocapitalize" "none"
                            , Attr.spellcheck False
                            ]
                            []
                        , button [ Attr.type_ "submit", class "primary", Attr.disabled home.signingIn ] [ text "Sign in" ]
                        ]
                    , case home.signInProblem of
                        Just problem ->
                            p [ class "problem", Attr.attribute "role" "alert" ] [ text problem ]

                        Nothing ->
                            text ""
                    ]
                , linkForm home
                ]

        Opening _ ->
            spinner

        Failed { title, detail } ->
            section [ class "card failed", Attr.attribute "role" "alert" ]
                [ h1 [] [ text title ]
                , p [] [ text detail ]
                , a [ href "/", class "button" ] [ text "Back" ]
                ]

        Locked screen ->
            lockScreen screen

        Viewing viewer ->
            viewShare model viewer


{-| The account's drive, encrypted and locked on this browser: what it takes to unlock it.
-}
lockScreen : LockScreen -> Html Msg
lockScreen { busy, locked, recoveryKey } =
    let
        requestButton label =
            button [ class "primary", onClick (Unlock RequestApproval), Attr.disabled busy ] [ text label ]

        ( title, body ) =
            case locked.lock of
                NotADevice ->
                    ( "Your drive is encrypted", [ requestButton "Ask to approve this browser" ] )

                Waiting { code } ->
                    ( "Waiting for approval"
                    , [ codeField "Request code" code
                      , div [ class "waiting" ] [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] [] ]
                      ]
                    )

                Arrived { sender, senderName, code } ->
                    ( "Approved by " ++ senderName
                    , [ codeField "Approval code" code
                      , div [ class "actions" ]
                            [ button [ class "primary", onClick (Unlock (ConfirmApproval sender)), Attr.disabled busy ] [ text "Codes match" ]
                            , button [ onClick (Unlock RequestApproval), Attr.disabled busy ] [ text "Codes don't match" ]
                            ]
                      ]
                    )

                Refused refusal ->
                    ( case refusal of
                        UntrustedSender (Just name) ->
                            "Keys from " ++ name ++ " weren't taken"

                        UntrustedSender Nothing ->
                            "Keys from an unknown device weren't taken"

                        MissingKnownKeys ->
                            "Keys missing some this browser had weren't taken"

                        RolledBack ->
                            "Your drive's settings went back to older ones"
                    , [ requestButton "Ask to approve this browser again" ]
                    )
    in
    section [ class "card lock", Attr.attribute "aria-busy" (boolText busy) ]
        ([ h1 [] [ text title ]
         , div [ class "field" ] [ span [ class "label" ] [ text "This browser" ], span [] [ text locked.device ] ]
         ]
            ++ body
            ++ [ if locked.recovery then
                    form [ onSubmit (Unlock (UseRecoveryKey recoveryKey)), class "paste recovery" ]
                        [ label [ Attr.for "recovery-key" ] [ text "Recovery key" ]
                        , input
                            [ Attr.id "recovery-key"
                            , Attr.value recoveryKey
                            , onInput TypedRecoveryKey
                            , Attr.placeholder "XXXX-XXXX-…"
                            , Attr.attribute "autocomplete" "off"
                            , Attr.attribute "autocapitalize" "characters"
                            , Attr.spellcheck False
                            ]
                            []
                        , button [ Attr.type_ "submit", Attr.disabled (busy || String.isEmpty (String.trim recoveryKey)) ] [ text "Unlock" ]
                        ]

                 else
                    text ""
               , case locked.problem of
                    Just problem ->
                        p [ class "problem", Attr.attribute "role" "alert" ] [ text problem ]

                    Nothing ->
                        text ""
               ]
        )


codeField : String -> String -> Html msg
codeField name code =
    div [ class "field" ] [ span [ class "label" ] [ text name ], span [ class "code" ] [ text code ] ]


linkForm : HomeForm -> Html Msg
linkForm home =
    section [ class "card" ]
        [ h2 [] [ text "Open a shared link" ]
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
            , if viewer.source == FromLink then
                shareInfo viewer

              else
                driveInfo model viewer
            ]
        , case viewer.notFound of
            Just missing ->
                p [ class "problem note", Attr.attribute "role" "alert" ]
                    [ text (missing ++ " isn't here (moved, renamed or deleted?): this is as far as it goes.") ]

            Nothing ->
                text ""
        , if viewer.source == FromHome && viewer.folder == Nothing && not (List.isEmpty model.pending) then
            pendingShares model

          else
            text ""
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
        , if viewer.source == FromHome then
            storage model

          else
            text ""
        ]


{-| Shares waiting for you: each opens like a link (as its members read it).
-}
pendingShares : Model -> Html Msg
pendingShares model =
    section [ class "pending", Attr.attribute "aria-label" "Shared with you" ]
        [ h2 [] [ text "Shared with you" ]
        , ul []
            (List.map
                (\p ->
                    li []
                        [ span
                            [ class
                                ("icon "
                                    ++ (if p.isFile then
                                            "file"

                                        else
                                            "shared"
                                       )
                                )
                            ]
                            []
                        , case ( p.name, Link.parse p.space ) of
                            ( Just name, Just link ) ->
                                a [ class "name", href (Link.webUrl model.origin link) ] [ text name ]

                            _ ->
                                span [ class "name muted" ] [ text (Maybe.withDefault "A share" p.problem) ]
                        , span [ class "muted" ] [ text (Maybe.map ((++) "@") p.ownerHandle |> Maybe.withDefault p.owner) ]
                        , span [ class "muted date" ] [ text (day model p.sentAt) ]
                        ]
                )
                model.pending
            )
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
                        span [ class "crumb" ] [ a [ href (addressOf viewer folder) ] [ text name ] ]
                )
                crumbs
            )
        ]


listing : Model -> Viewer -> Html Msg
listing model viewer =
    let
        items =
            Tree.children viewer.folder viewer.share.tree |> Sort.sort model.sort

        held =
            viewer.folder |> Maybe.andThen (\folder -> Dict.get folder viewer.share.held)
    in
    div [ class "listing", Attr.attribute "role" "region", Attr.attribute "aria-label" "Contents" ]
        [ div [ class "list-head" ]
            [ span [] []
            , column model Sort.Name "Name"
            , column model Sort.Size "Size"
            , column model Sort.Created "Created"
            , column model Sort.Modified "Modified"
            ]
        , case held of
            Just why ->
                -- A mount that can't be read: held, never shown as empty.
                p [ class "empty problem", Attr.attribute "role" "alert" ] [ text why ]

            Nothing ->
                if List.isEmpty items then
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
            (String.join " "
                [ if viewer.selected == Just node.id then
                    "selected"

                  else
                    ""
                , if Dict.member node.id viewer.share.held then
                    "held"

                  else
                    ""
                , if viewer.source == FromHome && isOffline model && node.kind == File && not (Set.member node.id (availableOf model)) then
                    -- Offline, and not here: it won't open.
                    "unavailable"

                  else
                    ""
                ]
            )
        ]
        [ a [ class "row", href (addressOf viewer (Just node.id)) ]
            [ span [ class ("icon " ++ iconClass node) ] []
            , span [ class "name" ] (text node.name :: offlineMarks model viewer node)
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
            "shared"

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
                a [ class "close", href (addressOf viewer viewer.folder), Attr.attribute "aria-label" "Close" ] [ text "×" ]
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
        , if viewer.source == FromHome then
            div [ class "offline-file" ]
                [ keepControl model viewer node.id
                , if Set.member node.id (availableOf model) then
                    span [ class "muted" ] [ text "Available offline" ]

                  else if isOffline model then
                    span [ class "problem" ] [ text "Not available offline: it opens once you're online." ]

                  else
                    text ""
                ]

          else
            text ""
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


{-| How your drive stands: synced when, or offline (showing what was synced), and keeping the
folder you're in offline.
-}
driveInfo : Model -> Viewer -> Html Msg
driveInfo model viewer =
    p [ class "meta muted" ]
        [ case model.sync of
            Just state ->
                let
                    at =
                        state.syncedAt |> Maybe.map (Time.millisToPosix >> Timestamp.formatDateTime model.zone)
                in
                case ( state.unreachable, at ) of
                    ( Just why, Just when ) ->
                        span [ class "sync offline", Attr.title why ] [ text ("Offline · as of " ++ when) ]

                    ( Just why, Nothing ) ->
                        span [ class "sync offline", Attr.title why ] [ text "Offline" ]

                    ( Nothing, _ ) ->
                        if state.syncing then
                            span [ class "sync" ] [ text "Syncing…" ]

                        else
                            case at of
                                Just when ->
                                    span [ class "sync" ] [ text ("Synced " ++ when) ]

                                Nothing ->
                                    text ""

            Nothing ->
                text ""
        , case viewer.folder of
            Just id ->
                if Dict.member id viewer.share.held then
                    text ""

                else
                    keepControl model viewer id

            Nothing ->
                text ""
        ]


{-| Keeping a file or folder offline: a toggle, or what keeps it already.
-}
keepControl : Model -> Viewer -> String -> Html Msg
keepControl model viewer id =
    case Offline.keptBy (pinsOf model) viewer.share.tree id of
        Just by ->
            if by == id then
                button [ class "keep on", onClick (KeepOffline id False), Attr.attribute "aria-pressed" "true", Attr.title "Stop keeping it offline" ]
                    [ text "Kept offline" ]

            else
                span [ class "keep-note" ]
                    [ text
                        ("Kept offline with "
                            ++ (Tree.get by viewer.share.tree |> Maybe.map .name |> Maybe.withDefault "a folder above")
                        )
                    ]

        Nothing ->
            button [ class "keep", onClick (KeepOffline id True), Attr.attribute "aria-pressed" "false" ] [ text "Keep offline" ]


{-| Marks on a row: kept offline, or available offline (every chunk here).
-}
offlineMarks : Model -> Viewer -> Node -> List (Html msg)
offlineMarks model viewer node =
    if viewer.source /= FromHome then
        []

    else if Set.member node.id (pinsOf model) then
        [ span [ class "mark kept", Attr.title "Kept offline", Attr.attribute "aria-label" "Kept offline" ] [] ]

    else if node.kind == File && Set.member node.id (availableOf model) then
        [ span [ class "mark available", Attr.title "Available offline", Attr.attribute "aria-label" "Available offline" ] [] ]

    else
        []


{-| What this browser keeps of the drive.
-}
storage : Model -> Html msg
storage model =
    case model.offline of
        Just state ->
            p [ class "muted note storage" ]
                (List.filterMap identity
                    [ Just
                        (text
                            ("This browser keeps "
                                ++ formatSize state.kept
                                ++ " offline and "
                                ++ formatSize (max 0 (state.cached - state.kept))
                                ++ " of recently opened files"
                                ++ (case state.quota of
                                        Just quota ->
                                            ", of the " ++ formatSize quota ++ " it may use."

                                        Nothing ->
                                            "."
                                   )
                            )
                        )
                    , if state.fetching > 0 then
                        Just
                            (text
                                (" Fetching "
                                    ++ String.fromInt state.fetching
                                    ++ (if state.fetching == 1 then
                                            " file"

                                        else
                                            " files"
                                       )
                                    ++ " to keep offline…"
                                )
                            )

                      else
                        Nothing
                    , if not state.persisted && not (List.isEmpty state.pinned) then
                        Just (text " The browser may clear it if it runs short of space.")

                      else
                        Nothing
                    , state.problem |> Maybe.map (\problem -> span [ class "problem" ] [ text (" " ++ problem) ])
                    ]
                )

        Nothing ->
            text ""


pinsOf : Model -> Set String
pinsOf =
    .pins


availableOf : Model -> Set String
availableOf =
    .available


{-| The last sync couldn't reach the server: what's shown is what's kept here.
-}
isOffline : Model -> Bool
isOffline model =
    model.sync |> Maybe.andThen .unreachable |> (/=) Nothing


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
