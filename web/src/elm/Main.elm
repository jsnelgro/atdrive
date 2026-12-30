port module Main exposing (main)

{-| The page: what's shown, and what the person did. Everything else happens in the worker
(`Worker`), which this talks to in `Protocol` messages.
-}

import Array exposing (Array)
import Browser
import Browser.Dom
import Browser.Events
import Browser.Navigation as Nav
import Dict exposing (Dict)
import Drive.Device as Device exposing (Lock(..), Refusal(..))
import Drive.Offline as Offline
import Drive.Search as Search exposing (Criteria)
import Drive.Sort as Sort exposing (Sort)
import Drive.Spaces as Spaces
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Highlight
import Html exposing (Html, a, button, div, footer, form, h1, h2, header, img, input, label, li, main_, nav, option, p, section, span, text, ul)
import Html.Attributes as Attr exposing (class, href)
import Html.Events exposing (onClick, onInput, onSubmit)
import Html.Keyed
import Html.Lazy
import Http
import Json.Decode as Decode
import Link
import Location
import MarkdownView
import Mime
import Process
import Protocol exposing (Account, FromWorker(..), OfflineState, Pending, Profile, Progress, ShareView, Source(..), SyncState, ToWorker(..), Unlocking(..), UploadItem, UploadState(..))
import Release
import Set exposing (Set)
import Task
import Time
import Timestamp
import Url exposing (Url)



-- PORTS


port toWorker : Decode.Value -> Cmd msg


port fromWorker : (Decode.Value -> msg) -> Sub msg


{-| From the service worker: which release is installed, and whether another is waiting
(`Release`).
-}
port releaseStatus : (Decode.Value -> msg) -> Sub msg


{-| To the service worker: check for an update now, or install the one offered (`Release`).
-}
port toServiceWorker : Decode.Value -> Cmd msg


{-| The window got focus (src/ts/main.ts): a moment to sync.
-}
port windowFocused : (Decode.Value -> msg) -> Sub msg


{-| Keeps whether the drive is shown in columns, in this browser (src/ts/main.ts).
-}
port rememberColumns : Bool -> Cmd msg


{-| Whether files are being uploaded from this tab: closing it then asks first (src/ts/main.ts).
-}
port uploading : Bool -> Cmd msg



-- MODEL


{-| Which version this copy of the page is, when it was built (RFC 3339), and from which commit
(`+` if it had uncommitted changes), for the footer.
-}
type alias Flags =
    { origin : String
    , version : String
    , built : String
    , commit : String
    , columns : Bool
    }


type alias Model =
    { key : Nav.Key
    , origin : String
    , built : String
    , commit : String
    , release : Release.Model
    , zone : Time.Zone
    , now : Int
    , page : Page
    , nextRequest : Int
    , sort : Sort
    , searchSort : Maybe Sort
    , listFocused : Bool
    , columns : Bool
    , renderMarkdown : Bool
    , account : AccountState
    , url : Url
    , pending : List Pending
    , sync : Maybe SyncState
    , reading : Maybe Progress
    , offline : Maybe OfflineState
    , pins : Set String
    , available : Set String
    , visible : Bool
    , signIn : SignInForm
    , panel : Maybe Panel
    , profile : Maybe Profile
    , spacesShown : Bool
    , uploads : List UploadItem
    , uploadMenu : Bool
    , dropping : Bool
    }


{-| Signing in, from the page's top right: the handle typed, why it didn't work, and whether
it's under way.
-}
type alias SignInForm =
    { handle : String
    , problem : Maybe String
    , busy : Bool
    }


{-| What's open from the page's top right: signing in, or the account's menu.
-}
type Panel
    = SignInPanel
    | AccountPanel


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


{-| The start page, signed out: opening a link (signing in is at the top right).
-}
type alias HomeForm =
    { input : String
    , problem : Maybe String
    }


emptyForm : HomeForm
emptyForm =
    { input = "", problem = Nothing }


emptySignIn : SignInForm
emptySignIn =
    { handle = "", problem = Nothing, busy = False }


{-| A share or your drive, open. `link`: a share's own address (`Link.webUrl`, without a path).
`folder` and `selected` are where the page's address says (`Location`); `notFound`, the path it
gave, if it went further than what's there.

Searching: `criteria` is what's looked for, as typed; `written`, what the address says (it's
written once typing pauses); `found`, what the name index found for `criteria.text` (`request`
the latest asked for). Searching looks in `folder` and everything below it.

`items` is what the list shows (the folder, or what was found), worked out when any of that
changes rather than at each frame; only the rows in view (`scroll`) are drawn. `cursor` is the
row the keyboard is on; `moves` counts its moves while a preview follows it (`follow`). In
columns (`columnsShown`), `items` is the column the keyboard is in; `trail`, the folders it's in,
each a column to its left; `peek`, the folder the cursor is on, a column to its right; and
`columnScroll`, where each of those is scrolled to (by `Column.key`). `texts`: text files' contents, for previews (the first `textLimit`
bytes).

-}
type alias Viewer =
    { source : Source
    , link : String
    , share : ShareView
    , folder : Maybe String
    , selected : Maybe String
    , notFound : Maybe String
    , files : Dict String FileState
    , nextFile : Int
    , texts : Dict String (Result String String)
    , criteria : Criteria
    , written : Criteria
    , found : Maybe Matches
    , request : Int
    , typing : Int
    , moves : Int
    , items : Array Node
    , trail : List Column
    , peek : Maybe Column
    , columnScroll : Dict String Scroll
    , scroll : Scroll
    , cursor : Int
    , large : Set String
    , menu : Maybe Menu
    }


{-| A folder shown as a column (in columns, beside the one the keyboard is in): what's in it, in
order, and the one of them that's open to its right (`on`). `key`: its own, for its element
(`col-<key>`) and its place in `columnScroll`.
-}
type alias Column =
    { key : String
    , folder : Maybe String
    , items : Array Node
    , on : Maybe String
    }


{-| A file's or folder's actions, open: for which node, where on screen (fixed, in pixels), the
item the keyboard is on, and the element to give the keyboard back to when it closes.
-}
type alias Menu =
    { node : String
    , left : Float
    , top : Float
    , focus : Int
    , opener : String
    }


{-| Where a menu opens: under a button (its element's ID), or where the pointer was (a right
click), from a row (the element given back the keyboard).
-}
type MenuAt
    = AtElement String
    | AtPoint String Float Float


{-| Where a menu's anchor is, on screen, and the screen's size.
-}
type alias Anchor =
    { x : Float
    , y : Float
    , width : Float
    , height : Float
    , screenWidth : Float
    , screenHeight : Float
    }


{-| What a menu offers: a link, a download, something done, or a note.
-}
type Entry
    = Go String String
    | Save String String String
    | Act String Msg
    | Info String


{-| What the name index found: for which text, the node IDs, best first, and whether there were
more than were asked for.
-}
type alias Matches =
    { text : String
    , ids : List String
    , more : Bool
    }


{-| Where the list is scrolled to, and how tall its window is (pixels).
-}
type alias Scroll =
    { top : Float
    , height : Float
    }


newViewer : Int -> Source -> String -> ShareView -> Viewer
newViewer first source link share =
    { source = source
    , link = link
    , share = share
    , folder = Nothing
    , selected = Nothing
    , notFound = Nothing
    , files = Dict.empty
    , nextFile = first
    , texts = Dict.empty
    , criteria = Search.none
    , written = Search.none
    , found = Nothing
    , request = 0
    , typing = 0
    , moves = 0
    , items = Array.empty
    , trail = []
    , peek = Nothing
    , columnScroll = Dict.empty
    , scroll = { top = 0, height = 600 }
    , cursor = 0
    , large = Set.empty
    , menu = Nothing
    }


type FileState
    = Preparing Int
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
    | ToggleSpaces
    | TogglePanel Panel
    | ClosePanel
    | FromWorker Decode.Value
    | GotZone Time.Zone
    | SortBy Sort.Key
    | RenderMarkdown Bool
    | GotText String String (Result Http.Error String)
    | SearchTyped String
    | TypingPaused Int
    | MovePaused Int
    | SetColumns Bool
    | ColumnScrolled String Scroll
    | SetCriteria (Criteria -> Criteria)
    | ClearSearch
    | Scrolled Scroll
    | ListKey String
    | FocusList
    | ListFocus Bool
    | ShowLarge String
    | Tick Time.Posix
    | OpenMenu String MenuAt
    | MenuPlaced String String Anchor
    | CloseMenu Bool
    | MenuKey String
    | Chosen Msg
    | NoOp
    | Unlock Unlocking
    | TypedRecoveryKey String
    | CheckApproval
    | ReleaseMsg Release.Msg
    | VisibilityChanged Browser.Events.Visibility
    | Poll
    | KeepOffline String Bool
    | UploadMenu Bool
    | SignInToUpload
    | Dropping Bool
    | CancelUpload String
    | ClearUploads


main : Program Flags Model Msg
main =
    Browser.application
        { init = init
        , update = updateWithFiles
        , view = view
        , subscriptions = subscriptions
        , onUrlRequest = UrlRequested
        , onUrlChange = UrlChanged
        }


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.batch
        [ releaseStatus (ReleaseMsg << Release.Got)
        , pageSubscriptions model
        , Browser.Events.onVisibilityChange VisibilityChanged
        , Time.every 20000 Tick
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
        , release = Release.init flags.version
        , zone = Time.utc
        , now = 0
        , page = Starting
        , nextRequest = 1
        , sort = Sort.default
        , searchSort = Nothing
        , listFocused = False
        , columns = flags.columns
        , renderMarkdown = True
        , account = Checking
        , url = url
        , pending = []
        , sync = Nothing
        , reading = Nothing
        , offline = Nothing
        , pins = Set.empty
        , available = Set.empty
        , visible = True
        , signIn = emptySignIn
        , panel = Nothing
        , profile = Nothing
        , spacesShown = False
        , uploads = []
        , uploadMenu = False
        , dropping = False
        }
        |> Tuple.mapSecond
            (\cmd ->
                Cmd.batch
                    [ -- Not while signing in: that's who's signed in. Signing in again as the same
                      -- account (for the Spaces folder) replaces its session, so restoring that
                      -- one meanwhile would use one that's being revoked.
                      if url.path == "/oauth/callback" then
                        Cmd.none

                      else
                        send Restore
                    , cmd
                    , Task.perform GotZone Time.here
                    , Task.perform Tick Time.now
                    ]
            )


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
            -- Determine whether this browser is a member before opening the link.
            if model.account == Checking then
                ( { model | page = Starting }, Cmd.none )

            else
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


{-| Shows where the page's address says, in what's open: the folder or file, and what's
searched for there. Moving to another folder (or search) puts the keyboard on where you came
from, if it's listed (going up), or else on the first row.
-}
goTo : Viewer -> Model -> ( Model, Cmd Msg )
goTo viewer model =
    let
        ( located, cmd ) =
            locate model.url viewer

        wanted =
            Search.fromParams (Location.searchParams model.url)

        -- The address is behind what's typed while it waits to be written: what's typed stays.
        ( searched, searchCmd, afterSearch ) =
            if wanted == viewer.written then
                ( located, Cmd.none, model )

            else
                search model { located | criteria = wanted, written = wanted }

        moved =
            viewer.folder /= searched.folder || Search.isActive viewer.criteria /= Search.isActive searched.criteria

        refreshed =
            refresh afterSearch searched

        ( placed, scrollCmd ) =
            if moved then
                let
                    from =
                        viewer.folder
                            |> Maybe.map (\id -> Set.fromList (id :: List.map .id (Tree.ancestors id viewer.share.tree)))
                            |> Maybe.withDefault Set.empty

                    at =
                        orElse (refreshed.selected |> Maybe.andThen (indexOf refreshed.items)) (findIndex (\n -> Set.member n.id from) refreshed.items)
                in
                scrollTo (Maybe.withDefault 0 at) { refreshed | cursor = 0, scroll = { top = 0, height = refreshed.scroll.height } } True

            else
                case refreshed.selected |> Maybe.andThen (indexOf refreshed.items) of
                    Just i ->
                        scrollTo i refreshed False

                    Nothing ->
                        if viewer.selected /= Nothing then
                            -- A file closed: on a narrow screen the list was hidden while it
                            -- was open, and comes back scrolled to the top unless it's told.
                            ( refreshed, setScroll refreshed.scroll.top )

                        else
                            ( refreshed, Cmd.none )

        ( columned, columnsCmd ) =
            if moved || viewer.selected /= placed.selected then
                placeColumns moved afterSearch (withPeek afterSearch placed)

            else
                ( withPeek afterSearch placed, Cmd.none )
    in
    ( { afterSearch | page = Viewing columned }
    , Cmd.batch
        [ cmd
        , searchCmd
        , scrollCmd
        , columnsCmd
        , if moved && model.listFocused then
            -- The keyboard stays in the list (the row it was on is gone).
            focusRow placed.cursor

          else
            Cmd.none
        ]
    )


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


{-| Keep URLs only while a preview or menu uses them. Also drop obsolete
preparations, so a late reply cannot replace a newer version of the same file.
-}
updateWithFiles : Msg -> Model -> ( Model, Cmd Msg )
updateWithFiles msg before =
    let
        ( after, cmd ) =
            update msg before

        urls screen =
            case screen of
                Viewing v ->
                    Dict.values v.files |> List.filterMap readyUrl

                _ ->
                    []

        kept =
            case after.page of
                Viewing v ->
                    let
                        visible id _ =
                            Just id == v.selected || Just id == Maybe.map .node v.menu
                    in
                    { after
                        | nextRequest = max after.nextRequest v.nextFile
                        , page = Viewing { v | files = Dict.filter visible v.files, texts = Dict.filter visible v.texts }
                    }

                _ ->
                    after

        retired =
            urls before.page |> List.filter (\url -> not (List.member url (urls kept.page)))
    in
    ( kept, Cmd.batch (cmd :: List.map (send << ReleaseFile) retired) )


readyUrl : FileState -> Maybe String
readyUrl state =
    case state of
        Ready file ->
            Just file.url

        _ ->
            Nothing


clearPrivateData : Model -> Model
clearPrivateData model =
    { model
        | page = Home emptyForm
        , profile = Nothing
        , signIn = emptySignIn
        , panel = Nothing
        , pending = []
        , uploads = []
        , uploadMenu = False
        , dropping = False
        , sync = Nothing
        , reading = Nothing
        , offline = Nothing
        , pins = Set.empty
        , available = Set.empty
        , spacesShown = False
    }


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
            route url { model | panel = Nothing }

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
            let
                form =
                    model.signIn
            in
            ( { model | signIn = { form | handle = handle, problem = Nothing } }, Cmd.none )

        SubmittedSignIn ->
            let
                form =
                    model.signIn
            in
            if String.isEmpty (String.trim form.handle) || form.busy then
                ( model, Cmd.none )

            else
                -- Back here once signed in: a pasted address into your drive, or a share's
                -- page, still goes there.
                ( { model | signIn = { form | busy = True, problem = Nothing } }
                , send (SignIn { input = form.handle, returnTo = fromPath model.url, spaces = False })
                )

        SignOutClicked ->
            ( { model | panel = Nothing }, send SignOut )

        ToggleSpaces ->
            case model.account of
                In account ->
                    if not model.spacesShown && not account.readsSpaces then
                        -- Reading every space takes a sign-in that asks for it (sign-in asks only
                        -- for ATDrive's spaces); back here, it's switched on.
                        ( model, send (SignIn { input = account.did, returnTo = fromPath model.url, spaces = True }) )

                    else
                        ( { model | spacesShown = not model.spacesShown }, send (ShowSpaces { on = not model.spacesShown }) )

                _ ->
                    ( model, Cmd.none )

        TogglePanel which ->
            if model.panel == Just which then
                ( { model | panel = Nothing }, focusPanelButton which )

            else
                ( { model | panel = Just which }
                , Browser.Dom.focus
                    (case which of
                        SignInPanel ->
                            "handle"

                        AccountPanel ->
                            "sign-out"
                    )
                    |> Task.attempt (\_ -> NoOp)
                )

        ClosePanel ->
            case model.panel of
                Just which ->
                    ( { model | panel = Nothing }, focusPanelButton which )

                Nothing ->
                    ( model, Cmd.none )

        FromWorker value ->
            case Decode.decodeValue Protocol.fromWorkerDecoder value of
                Ok fromWorkerMessage ->
                    fromTheWorker fromWorkerMessage model

                Err _ ->
                    ( model, Cmd.none )

        ReleaseMsg releaseMsg ->
            Release.update toServiceWorker releaseMsg model.release
                |> Tuple.mapFirst (\release -> { model | release = release })

        GotZone zone ->
            ( { model | zone = zone }, Cmd.none )

        SortBy key ->
            let
                sorted =
                    case model.page of
                        Viewing viewer ->
                            if Search.isActive viewer.criteria then
                                { model | searchSort = Just (Sort.toggle key (Maybe.withDefault { key = Sort.Name, ascending = False } model.searchSort)) }

                            else
                                { model | sort = Sort.toggle key model.sort }

                        _ ->
                            { model | sort = Sort.toggle key model.sort }
            in
            ( refreshModel sorted, Cmd.none )

        SearchTyped text ->
            case model.page of
                Viewing viewer ->
                    let
                        criteria =
                            viewer.criteria
                    in
                    changeSearch False { criteria | text = text } model

                _ ->
                    ( model, Cmd.none )

        TypingPaused typing ->
            mapViewer
                (\v ->
                    if v.typing == typing then
                        writeSearch model v

                    else
                        ( v, Cmd.none )
                )
                model

        MovePaused moves ->
            mapViewer
                (\v ->
                    if v.moves == moves && not (Search.isActive v.criteria) then
                        -- Replaced, not added: Back goes to before the preview opened.
                        ( v, Nav.replaceUrl model.key (addressOf v (orElse v.folder v.selected)) )

                    else
                        ( v, Cmd.none )
                )
                model

        SetColumns on ->
            let
                columned =
                    { model | columns = on }
            in
            case model.page of
                Viewing viewer ->
                    let
                        ( placed, cmd ) =
                            placeColumns True columned (refresh columned viewer)
                    in
                    ( { columned | page = Viewing placed }, Cmd.batch [ cmd, rememberColumns on ] )

                _ ->
                    ( columned, rememberColumns on )

        ColumnScrolled key scroll ->
            mapViewer (\v -> ( { v | columnScroll = Dict.insert key scroll v.columnScroll, menu = Nothing }, Cmd.none )) model

        SetCriteria change ->
            -- A change, not the whole criteria: the page may not have been drawn again since
            -- the last one (a filter picked just after Clear), and what it was drawn with is old.
            case model.page of
                Viewing viewer ->
                    changeSearch True (change viewer.criteria) model

                _ ->
                    ( model, Cmd.none )

        ClearSearch ->
            changeSearch True Search.none model

        Scrolled scroll ->
            -- A menu stays where it opened: it goes when what it's for moves.
            mapViewer (\v -> ( { v | scroll = scroll, menu = Nothing }, Cmd.none )) model

        ListKey key ->
            case model.page of
                Viewing viewer ->
                    listKey key model viewer

                _ ->
                    ( model, Cmd.none )

        FocusList ->
            case model.page of
                Viewing viewer ->
                    let
                        ( v, cmd ) =
                            scrollTo viewer.cursor viewer False
                    in
                    ( { model | page = Viewing v }, Cmd.batch [ cmd, focusRow v.cursor ] )

                _ ->
                    ( model, Cmd.none )

        ListFocus focused ->
            ( { model | listFocused = focused }, Cmd.none )

        ShowLarge id ->
            mapViewer (\v -> ( { v | large = Set.insert id v.large }, Cmd.none )) model

        Tick now ->
            ( { model | now = Time.posixToMillis now }, Cmd.none )

        OpenMenu id at ->
            mapViewer
                (\v ->
                    let
                        screen viewport =
                            ( viewport.viewport.width, viewport.viewport.height )

                        place =
                            case at of
                                AtElement element ->
                                    Task.map2
                                        (\e viewport ->
                                            { x = e.element.x - e.viewport.x
                                            , y = e.element.y - e.viewport.y
                                            , width = e.element.width
                                            , height = e.element.height
                                            , screenWidth = Tuple.first (screen viewport)
                                            , screenHeight = Tuple.second (screen viewport)
                                            }
                                        )
                                        (Browser.Dom.getElement element)
                                        Browser.Dom.getViewport
                                        |> Task.attempt
                                            (\result ->
                                                case result of
                                                    Ok anchor ->
                                                        MenuPlaced id element anchor

                                                    Err _ ->
                                                        NoOp
                                            )

                                AtPoint opener x y ->
                                    Browser.Dom.getViewport
                                        |> Task.perform
                                            (\viewport ->
                                                MenuPlaced id
                                                    opener
                                                    { x = x
                                                    , y = y
                                                    , width = 0
                                                    , height = 0
                                                    , screenWidth = Tuple.first (screen viewport)
                                                    , screenHeight = Tuple.second (screen viewport)
                                                    }
                                            )
                    in
                    ( v, place )
                )
                model

        MenuPlaced id opener anchor ->
            mapViewer
                (\v ->
                    let
                        ( prepared, cmd ) =
                            case Tree.get id v.share.tree of
                                Just node ->
                                    if node.kind == File then
                                        prepare id v

                                    else
                                        ( v, Cmd.none )

                                Nothing ->
                                    ( v, Cmd.none )

                        entries =
                            Tree.get id v.share.tree |> Maybe.map (menuEntries model v) |> Maybe.withDefault []

                        width =
                            232

                        height =
                            toFloat (List.length entries) * 40 + 52

                        -- Under a button, its right edge with the button's; at a point, from it.
                        left =
                            if anchor.width > 0 then
                                anchor.x + anchor.width - width

                            else
                                anchor.x

                        below =
                            anchor.y + anchor.height + 4

                        top =
                            if below + height > anchor.screenHeight && anchor.y - height - 4 > 0 then
                                anchor.y - height - 4

                            else
                                below
                    in
                    ( { prepared
                        | menu =
                            Just
                                { node = id
                                , left = clamp 8 (max 8 (anchor.screenWidth - width - 8)) left
                                , top = max 8 top
                                , focus = 0
                                , opener = opener
                                }
                      }
                    , Cmd.batch [ cmd, focusMenuItem 0 ]
                    )
                )
                model

        CloseMenu giveBack ->
            mapViewer
                (\v ->
                    case v.menu of
                        Just menu ->
                            ( { v | menu = Nothing }
                            , if giveBack then
                                Browser.Dom.focus menu.opener |> Task.attempt (\_ -> NoOp)

                              else
                                Cmd.none
                            )

                        Nothing ->
                            ( v, Cmd.none )
                )
                model

        MenuKey key ->
            mapViewer
                (\v ->
                    case v.menu of
                        Just menu ->
                            let
                                count =
                                    Tree.get menu.node v.share.tree |> Maybe.map (menuEntries model v >> List.length) |> Maybe.withDefault 0

                                to i =
                                    let
                                        focus =
                                            modBy (max 1 count) i
                                    in
                                    ( { v | menu = Just { menu | focus = focus } }, focusMenuItem focus )
                            in
                            case key of
                                "ArrowDown" ->
                                    to (menu.focus + 1)

                                "ArrowUp" ->
                                    to (menu.focus - 1)

                                "Home" ->
                                    to 0

                                "End" ->
                                    to (count - 1)

                                _ ->
                                    ( { v | menu = Nothing }, Browser.Dom.focus menu.opener |> Task.attempt (\_ -> NoOp) )

                        Nothing ->
                            ( v, Cmd.none )
                )
                model

        Chosen chosen ->
            let
                ( closed, closeCmd ) =
                    update (CloseMenu True) model

                ( done, cmd ) =
                    update chosen closed
            in
            ( done, Cmd.batch [ closeCmd, cmd ] )

        NoOp ->
            ( model, Cmd.none )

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

        UploadMenu shown ->
            ( { model | uploadMenu = shown }
            , if shown then
                Cmd.none

              else
                Browser.Dom.focus "upload-button" |> Task.attempt (\_ -> NoOp)
            )

        SignInToUpload ->
            case model.account of
                In account ->
                    -- A session from before uploading was asked for: signing in again asks for it
                    -- (and keeps the Spaces folder's access, if it had it).
                    ( { model | uploadMenu = False }, send (SignIn { input = account.did, returnTo = fromPath model.url, spaces = account.readsSpaces }) )

                _ ->
                    ( model, Cmd.none )

        Dropping on ->
            ( { model | dropping = on }, Cmd.none )

        CancelUpload id ->
            ( model, send (Protocol.CancelUpload { id = id }) )

        ClearUploads ->
            ( { model | uploads = List.filter isUploading model.uploads }, send Protocol.ClearUploads )

        GotText file url result ->
            mapViewer
                (\v ->
                    if (Dict.get file v.files |> Maybe.andThen readyUrl) /= Just url then
                        ( v, Cmd.none )

                    else
                        ( { v
                            | texts =
                                Dict.insert file
                                    (Result.mapError (\_ -> "it couldn't be read") result)
                                    v.texts
                          }
                        , Cmd.none
                        )
                )
                model


{-| Shows a file, asking the worker for it the first time.
-}
select : String -> Viewer -> ( Viewer, Cmd Msg )
select id viewer =
    prepare id { viewer | selected = Just id }


{-| Asks the worker for a file's address, the first time (for its preview, or its download).
-}
prepare : String -> Viewer -> ( Viewer, Cmd Msg )
prepare id viewer =
    case Dict.get id viewer.files of
        Just (Ready _) ->
            ( viewer, Cmd.none )

        Just (Preparing _) ->
            ( viewer, Cmd.none )

        _ ->
            let
                request =
                    viewer.nextFile
            in
            ( { viewer
                | files = Dict.insert id (Preparing request) viewer.files
                , nextFile = request + 1
              }
            , send (PrepareFile { request = request, file = id, from = viewer.source })
            )


focusMenuItem : Int -> Cmd Msg
focusMenuItem i =
    Browser.Dom.focus ("menu-item-" ++ String.fromInt i) |> Task.attempt (\_ -> NoOp)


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


{-| The list worked out again (the order changed, or what filters see).
-}
refreshModel : Model -> Model
refreshModel model =
    case model.page of
        Viewing viewer ->
            { model | page = Viewing (refresh model viewer) }

        _ ->
            model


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
                goTo (newViewer model.nextRequest opening.source opening.link share) { model | reading = Nothing }

        ( ShareFailed { request, title, detail }, Opening opening ) ->
            if request /= opening.request then
                ( model, Cmd.none )

            else
                ( { model | page = Failed { title = title, detail = detail } }, Cmd.none )

        ( SignedIn { account, returnTo }, _ ) ->
            let
                signedIn =
                    { model
                        | account = In account
                        , signIn = emptySignIn
                        , panel = Nothing
                        , profile = model.profile |> Maybe.andThen (keepIf (\p -> p.did == account.did))
                    }
            in
            if model.url.path == "/oauth/callback" then
                ( signedIn, Nav.replaceUrl model.key (returnTo |> Maybe.andThen ownPage |> Maybe.withDefault "/") )

            else
                route model.url signedIn

        ( SignOutFailed { message }, _ ) ->
            let
                cleared =
                    clearPrivateData model
            in
            ( { cleared | page = Failed { title = "Couldn't confirm sign-out", detail = message } }, uploading False )

        ( SignedOut, _ ) ->
            let
                cleared =
                    clearPrivateData model

                signedOut =
                    { cleared | account = Out }

                -- Never reuse an opening or viewer that had a member's access.
                -- A public link can open afresh, with a new request and no login.
                ( next, cmd ) =
                    case model.page of
                        Viewing { source } ->
                            if source == FromHome then
                                ( signedOut, Nav.pushUrl model.key "/" )

                            else
                                route model.url signedOut

                        _ ->
                            route model.url signedOut
            in
            ( next, Cmd.batch [ cmd, uploading False ] )

        ( SpacesShown { on }, _ ) ->
            ( { model | spacesShown = on }, Cmd.none )

        ( Uploads items, _ ) ->
            ( { model | uploads = items }
            , if List.any isUploading items /= List.any isUploading model.uploads then
                uploading (List.any isUploading items)

              else
                Cmd.none
            )

        ( GotProfile profile, _ ) ->
            case model.account of
                In account ->
                    if account.did == profile.did then
                        ( { model | profile = Just profile }, Cmd.none )

                    else
                        ( model, Cmd.none )

                _ ->
                    ( model, Cmd.none )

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
                -- What was found is asked for again: the index follows the drive.
                goTo { viewer | share = share, files = Dict.filter same viewer.files, texts = Dict.filter same viewer.texts, found = Nothing } model
                    |> (\( m, cmd ) ->
                            case m.page of
                                Viewing v ->
                                    let
                                        ( searched, searchCmd, afterSearch ) =
                                            search m v
                                    in
                                    ( { afterSearch | page = Viewing (refresh afterSearch searched) }, Cmd.batch [ cmd, searchCmd ] )

                                _ ->
                                    ( m, cmd )
                       )

            else
                ( model, Cmd.none )

        ( HomeChanged { share }, Failed _ ) ->
            -- Your drive couldn't be reached, and now it could.
            case ( model.account, Link.fromUrl model.url ) of
                ( In _, Nothing ) ->
                    goTo (newViewer model.nextRequest FromHome "" share) model

                _ ->
                    ( model, Cmd.none )

        ( Syncing state, _ ) ->
            ( { model | sync = Just state }, Cmd.none )

        ( Reading progress, Opening { source } ) ->
            if source == FromHome then
                ( { model | reading = Just progress }, Cmd.none )

            else
                ( model, Cmd.none )

        ( Reading _, _ ) ->
            ( model, Cmd.none )

        ( Offline state, _ ) ->
            let
                updated =
                    { model | offline = Just state, pins = Set.fromList state.pinned, available = Set.fromList state.available }
            in
            case model.page of
                Viewing viewer ->
                    if viewer.criteria.offline then
                        ( refreshModel updated, Cmd.none )

                    else
                        ( updated, Cmd.none )

                _ ->
                    ( updated, Cmd.none )

        ( Found { request, ids }, Viewing viewer ) ->
            if request /= viewer.request then
                ( model, Cmd.none )

            else
                let
                    found =
                        { viewer | found = Just { text = String.trim viewer.criteria.text, ids = ids, more = List.length ids >= searchLimit } }
                in
                ( { model | page = Viewing (refresh model found) }, Cmd.none )

        ( GoSignIn { url }, _ ) ->
            ( model, Nav.load url )

        ( SignInFailed { message }, SigningIn ) ->
            -- Still signed in, if it was signing in again (to switch the Spaces folder on).
            ( { model | page = Failed { title = "Couldn't sign in", detail = message } }, send Restore )

        ( SignInFailed _, Starting ) ->
            route model.url { model | account = Out }

        ( SignInFailed { message }, _ ) ->
            if model.signIn.busy then
                -- Signing in from the top right: why, there.
                ( { model | signIn = { handle = model.signIn.handle, problem = Just message, busy = False }, panel = Just SignInPanel }, Cmd.none )

            else
                ( model, Cmd.none )

        ( FileReady { file, url, downloadUrl, request }, Viewing viewer ) ->
            if Dict.get file viewer.files /= Just (Preparing request) then
                ( model, send (ReleaseFile url) )

            else
                mapViewer
                    (\v ->
                        ( { v | files = Dict.insert file (Ready { url = url, downloadUrl = downloadUrl }) v.files }
                        , Cmd.batch
                            [ -- Text is fetched to show (the service worker serves it, from this tab's
                              -- worker): only its start, so only the chunks that holds are fetched.
                              case Tree.get file v.share.tree of
                                Just node ->
                                    if Mime.preview (Mime.fromName node.name) == Mime.Text then
                                        Http.request
                                            { method = "GET"
                                            , headers = [ Http.header "Range" ("bytes=0-" ++ String.fromInt (textLimit - 1)) ]
                                            , url = url
                                            , body = Http.emptyBody
                                            , expect = Http.expectString (GotText file url)
                                            , timeout = Nothing
                                            , tracker = Nothing
                                            }

                                    else
                                        Cmd.none

                                Nothing ->
                                    Cmd.none
                            , -- Its menu open meanwhile: "getting it ready…" is now a link, a new
                              -- element, and the focus went with the old one (to the page, where the
                              -- menu's keys, Escape and the arrows, don't reach it).
                              case v.menu of
                                Just menu ->
                                    if menu.node == file then
                                        focusMenuItem menu.focus

                                    else
                                        Cmd.none

                                Nothing ->
                                    Cmd.none
                            ]
                        )
                    )
                    model

        ( FileReady { url }, _ ) ->
            ( model, send (ReleaseFile url) )

        ( FileFailed { file, message, request }, Viewing viewer ) ->
            if Dict.get file viewer.files == Just (Preparing request) then
                mapViewer (\v -> ( { v | files = Dict.insert file (Unavailable message) v.files }, Cmd.none )) model

            else
                ( model, Cmd.none )

        _ ->
            ( model, Cmd.none )



-- SEARCHING AND THE LIST


{-| How many matches the name index is asked for. What's shown is what of them is in the
folder searched and passes the filters.
-}
searchLimit : Int
searchLimit =
    5000


{-| Looks for `criteria.text` by name: in the drive's index (the worker answers), or in a share's
tree here (no index for those). Filters need nothing looked up.
-}
search : Model -> Viewer -> ( Viewer, Cmd Msg, Model )
search model viewer =
    let
        text =
            String.trim viewer.criteria.text
    in
    if List.isEmpty (Search.words text) then
        ( { viewer | found = Nothing }, Cmd.none, model )

    else if Maybe.map .text viewer.found == Just text then
        ( viewer, Cmd.none, model )

    else
        case viewer.source of
            FromHome ->
                ( { viewer | request = model.nextRequest }
                , send (Protocol.Search { request = model.nextRequest, query = text, limit = searchLimit })
                , { model | nextRequest = model.nextRequest + 1 }
                )

            FromLink ->
                let
                    ids =
                        Search.byName text (Dict.values viewer.share.tree.nodes)
                in
                ( { viewer | found = Just { text = text, ids = List.take searchLimit ids, more = List.length ids > searchLimit } }, Cmd.none, model )


{-| Works out what the list shows.
-}
refresh : Model -> Viewer -> Viewer
refresh model viewer =
    let
        items =
            Array.fromList (listed model viewer)
    in
    withPeek model
        { viewer
            | items = items
            , cursor = clamp 0 (max 0 (Array.length items - 1)) viewer.cursor
            , trail = trailOf model viewer
            , peek = Nothing
        }


{-| Whether what's open is shown in columns: when they're chosen, and not for search results (from
everywhere below here, a list) or a shared file.
-}
columnsShown : Model -> Viewer -> Bool
columnsShown model viewer =
    model.columns && not (Search.isActive viewer.criteria) && not viewer.share.isFile


{-| The folders the open one is in, outermost first, as columns, each with the next one open.
-}
trailOf : Model -> Viewer -> List Column
trailOf model viewer =
    case ( columnsShown model viewer, viewer.folder ) of
        ( True, Just folder ) ->
            let
                chain =
                    List.map .id (Tree.ancestors folder viewer.share.tree)
            in
            List.map2 (columnOf model viewer)
                (Nothing :: List.map Just chain)
                (List.map Just (chain ++ [ folder ]))

        _ ->
            []


columnOf : Model -> Viewer -> Maybe String -> Maybe String -> Column
columnOf model viewer folder on =
    { key = "/" ++ Maybe.withDefault "" folder
    , folder = folder
    , items = Tree.children folder viewer.share.tree |> Sort.sort model.sort |> Array.fromList
    , on = on
    }


{-| In columns, what's in the folder the cursor is on, to its right (worked out when the cursor
gets to it, not as the page is drawn: a folder can hold tens of thousands).
-}
withPeek : Model -> Viewer -> Viewer
withPeek model viewer =
    let
        wanted =
            if columnsShown model viewer then
                Array.get viewer.cursor viewer.items |> Maybe.andThen (\node -> nonFile node)

            else
                Nothing

        nonFile node =
            if node.kind == File then
                Nothing

            else
                Just node.id
    in
    case wanted of
        Nothing ->
            { viewer | peek = Nothing }

        Just _ ->
            if Maybe.map .folder viewer.peek == Just wanted then
                viewer

            else
                let
                    peek =
                        columnOf model viewer wanted Nothing
                in
                -- Drawn from the top: a column for it is a new element.
                { viewer | peek = Just peek, columnScroll = Dict.remove peek.key viewer.columnScroll }


{-| Scrolls the columns to the right, where the keyboard is (and with `moved`, each folder's
column to the folder open from it: it's a new element, at the top).
-}
placeColumns : Bool -> Model -> Viewer -> ( Viewer, Cmd Msg )
placeColumns moved model viewer =
    if not (columnsShown model viewer) then
        ( viewer, Cmd.none )

    else
        let
            h =
                rowHeight viewer

            height =
                viewer.scroll.height

            placed =
                viewer.trail
                    |> List.map
                        (\c ->
                            let
                                i =
                                    c.on |> Maybe.andThen (\id -> findIndex (\n -> n.id == id) c.items) |> Maybe.withDefault 0
                            in
                            ( c.key, { top = max 0 (toFloat i * h - height / 2 + h / 2), height = height } )
                        )

            toRight =
                Browser.Dom.getViewportOf "cols"
                    |> Task.andThen (\v -> Browser.Dom.setViewportOf "cols" v.scene.width 0)
                    |> Task.attempt (\_ -> NoOp)
        in
        if moved then
            ( { viewer | columnScroll = Dict.union (Dict.fromList placed) viewer.columnScroll }
            , Cmd.batch
                (toRight
                    :: List.map (\( key, scroll ) -> Browser.Dom.setViewportOf ("col-" ++ key) 0 scroll.top |> Task.attempt (\_ -> NoOp)) placed
                )
            )

        else
            ( viewer, toRight )


listed : Model -> Viewer -> List Node
listed model viewer =
    let
        tree =
            viewer.share.tree

        criteria =
            viewer.criteria

        wanted =
            Search.words criteria.text
    in
    if not (Search.isActive criteria) then
        Tree.children viewer.folder tree |> Sort.sort model.sort

    else
        let
            candidates =
                if List.isEmpty wanted then
                    Dict.values tree.nodes |> List.filter (Search.inScope tree viewer.folder)

                else
                    -- What was found for what's typed, or for less of it (narrowed here until
                    -- the index answers).
                    case viewer.found of
                        Just found ->
                            found.ids
                                |> List.filterMap (\id -> Tree.get id tree)
                                |> List.filter (\n -> Search.inScope tree viewer.folder n && Search.nameMatches wanted n.name)

                        Nothing ->
                            []

            matching =
                List.filter (Search.matches (searchContext model viewer) criteria) candidates
        in
        case ( model.searchSort, wanted ) of
            ( Just order, _ ) ->
                Sort.sort order matching

            ( Nothing, [] ) ->
                Sort.sort model.sort matching

            ( Nothing, _ ) ->
                -- Best match first.
                matching


searchContext : Model -> Viewer -> Search.Context
searchContext model viewer =
    { now = model.now
    , me =
        case model.account of
            In account ->
                Just account.did

            _ ->
                Nothing
    , owners = viewer.share.owners
    , offline =
        \node ->
            if node.kind == File then
                Set.member node.id model.available

            else
                Offline.keptBy model.pins viewer.share.tree node.id /= Nothing
    }


{-| The address of a node in what's open, with what's searched for.
-}
searchAddress : Viewer -> Maybe String -> Criteria -> String
searchAddress viewer node criteria =
    let
        trail =
            node |> Maybe.map (\id -> Location.steps id viewer.share.tree) |> Maybe.withDefault []
    in
    case viewer.source of
        FromLink ->
            Location.shareSearchUrl viewer.link trail (Search.toParams criteria)

        FromHome ->
            Location.homeSearchUrl trail (Search.toParams criteria)


{-| Writes what's searched for in the address: a new step in the history when searching starts,
the same step as it changes.
-}
writeSearch : Model -> Viewer -> ( Viewer, Cmd Msg )
writeSearch model viewer =
    let
        address =
            searchAddress viewer viewer.folder viewer.criteria

        go =
            if Search.isActive viewer.written then
                Nav.replaceUrl

            else
                Nav.pushUrl
    in
    if viewer.criteria == viewer.written then
        ( viewer, Cmd.none )

    else
        ( { viewer | written = viewer.criteria }, go model.key address )


{-| A change to what's searched for: looked for, listed, and written in the address (`now`, or
once typing pauses).
-}
changeSearch : Bool -> Criteria -> Model -> ( Model, Cmd Msg )
changeSearch now criteria model =
    case model.page of
        Viewing viewer ->
            let
                wasActive =
                    Search.isActive viewer.criteria

                ( searched, searchCmd, afterSearch ) =
                    search model { viewer | criteria = criteria, typing = viewer.typing + 1 }

                -- A new search starts at the top, in its best order.
                ( started, sortReset ) =
                    if wasActive /= Search.isActive criteria then
                        ( { searched | cursor = 0, scroll = { top = 0, height = searched.scroll.height } }, True )

                    else
                        ( searched, False )

                afterSort =
                    if sortReset then
                        { afterSearch | searchSort = Nothing }

                    else
                        afterSearch

                refreshed =
                    refresh afterSort started

                ( written, writeCmd ) =
                    if now then
                        writeSearch afterSort refreshed

                    else
                        ( refreshed, Process.sleep 500 |> Task.perform (\_ -> TypingPaused refreshed.typing) )
            in
            ( { afterSort | page = Viewing written }
            , Cmd.batch
                [ searchCmd
                , writeCmd
                , if sortReset then
                    setScroll 0

                  else
                    Cmd.none
                ]
            )

        _ ->
            ( model, Cmd.none )


{-| A row's height in pixels (as the style sheet has it): a search result has its folder under
its name.
-}
rowHeight : Viewer -> Float
rowHeight viewer =
    if Search.isActive viewer.criteria then
        52

    else
        40


{-| Puts the keyboard on row `i`, scrolling it into view (`center`: in the middle).
-}
scrollTo : Int -> Viewer -> Bool -> ( Viewer, Cmd Msg )
scrollTo i viewer center =
    let
        h =
            rowHeight viewer

        y =
            toFloat i * h

        { top, height } =
            viewer.scroll

        newTop =
            if center then
                max 0 (y - height / 2 + h / 2)

            else if y < top then
                y

            else if y + h > top + height then
                y + h - height

            else
                top
    in
    ( { viewer | cursor = i, scroll = { top = newTop, height = height } }
    , if newTop /= top || center then
        setScroll newTop

      else
        Cmd.none
    )


{-| Puts the keyboard's focus on a row (drawn by then: it's in view).
-}
focusRow : Int -> Cmd Msg
focusRow i =
    Browser.Dom.focus ("row-" ++ String.fromInt i) |> Task.attempt (\_ -> NoOp)


setScroll : Float -> Cmd Msg
setScroll top =
    Browser.Dom.setViewportOf "rows" 0 top
        |> Task.andThen (\_ -> Browser.Dom.getViewportOf "rows")
        |> Task.attempt
            (\result ->
                case result of
                    Ok v ->
                        Scrolled { top = v.viewport.y, height = v.viewport.height }

                    Err _ ->
                        NoOp
            )


{-| What a key does in the list.
-}
listKey : String -> Model -> Viewer -> ( Model, Cmd Msg )
listKey key model viewer =
    let
        count =
            Array.length viewer.items

        current =
            Array.get viewer.cursor viewer.items

        pageRows =
            max 1 (floor (viewer.scroll.height / rowHeight viewer) - 1)

        move i =
            if count == 0 then
                ( model, Cmd.none )

            else
                let
                    ( v, cmd ) =
                        scrollTo (clamp 0 (count - 1) i) viewer False

                    ( followed, followCmd ) =
                        follow model v

                    ( placed, placeCmd ) =
                        placeColumns False model (withPeek model followed)
                in
                ( { model | page = Viewing placed }, Cmd.batch [ cmd, followCmd, placeCmd, focusRow placed.cursor ] )

        searching =
            Search.isActive viewer.criteria

        go address =
            ( model, Nav.pushUrl model.key address )

        here =
            -- This folder, still searching.
            searchAddress viewer viewer.folder viewer.criteria
    in
    case key of
        "ArrowDown" ->
            move (viewer.cursor + 1)

        "ArrowUp" ->
            move (viewer.cursor - 1)

        "Home" ->
            move 0

        "End" ->
            move (count - 1)

        "PageDown" ->
            move (viewer.cursor + pageRows)

        "PageUp" ->
            move (viewer.cursor - pageRows)

        "Enter" ->
            case current of
                Just node ->
                    go (addressOf viewer (Just node.id))

                Nothing ->
                    ( model, Cmd.none )

        " " ->
            -- A preview of the file, beside the list (in a folder, at its address; among
            -- search results, in place).
            case current of
                Just node ->
                    if node.kind /= File then
                        ( model, Cmd.none )

                    else if viewer.selected == Just node.id then
                        if searching then
                            ( { model | page = Viewing { viewer | selected = Nothing } }, Cmd.none )

                        else
                            go here

                    else if searching then
                        let
                            ( selected, cmd ) =
                                select node.id viewer
                        in
                        ( { model | page = Viewing selected }, cmd )

                    else
                        go (addressOf viewer (Just node.id))

                Nothing ->
                    ( model, Cmd.none )

        "Escape" ->
            if viewer.selected /= Nothing then
                if searching then
                    ( { model | page = Viewing { viewer | selected = Nothing } }, Cmd.none )

                else
                    go here

            else if searching then
                go (addressOf viewer viewer.folder)

            else
                ( model, Cmd.none )

        "ArrowRight" ->
            case current of
                Just node ->
                    if node.kind == File then
                        ( model, Cmd.none )

                    else
                        go (addressOf viewer (Just node.id))

                Nothing ->
                    ( model, Cmd.none )

        "ArrowLeft" ->
            up model viewer

        "Backspace" ->
            up model viewer

        "Alt+ArrowUp" ->
            up model viewer

        _ ->
            ( model, Cmd.none )


{-| While a preview is open it follows the cursor, as Quick Look does: to the file the cursor
moved to, or closed on a folder. In columns it's always open, as in Finder: the file the cursor's
on is shown in the last column. Among search results that's all; in a folder, the address says
which file is open, and it's written once the keys pause (holding j down would change it dozens
of times a second, and browsers limit how often a page may).
-}
follow : Model -> Viewer -> ( Viewer, Cmd Msg )
follow model viewer =
    let
        showing =
            if columnsShown model viewer then
                Just (Maybe.withDefault "" viewer.selected)

            else
                viewer.selected
    in
    case ( showing, Array.get viewer.cursor viewer.items ) of
        ( Just shown, Just node ) ->
            if node.id == shown || (node.kind /= File && viewer.selected == Nothing) then
                ( viewer, Cmd.none )

            else
                let
                    ( following, cmd ) =
                        if node.kind == File then
                            select node.id viewer

                        else
                            -- On a narrow screen the list was hidden while the file was open,
                            -- and comes back scrolled to the top unless it's told.
                            ( { viewer | selected = Nothing }, setScroll viewer.scroll.top )
                in
                if Search.isActive viewer.criteria then
                    ( following, cmd )

                else
                    let
                        moved =
                            { following | moves = following.moves + 1 }
                    in
                    ( moved, Cmd.batch [ cmd, Process.sleep 300 |> Task.perform (\_ -> MovePaused moved.moves) ] )

        _ ->
            ( viewer, Cmd.none )


{-| To the folder above (where Back would go, if you came down).
-}
up : Model -> Viewer -> ( Model, Cmd Msg )
up model viewer =
    case viewer.folder of
        Just id ->
            ( model
            , Nav.pushUrl model.key
                (addressOf viewer (Tree.get id viewer.share.tree |> Maybe.andThen .parent |> Maybe.andThen (\p -> Tree.get p viewer.share.tree) |> Maybe.map .id))
            )

        Nothing ->
            ( model, Cmd.none )


indexOf : Array Node -> String -> Maybe Int
indexOf items id =
    findIndex (\n -> n.id == id) items


findIndex : (Node -> Bool) -> Array Node -> Maybe Int
findIndex good items =
    let
        go i =
            case Array.get i items of
                Just node ->
                    if good node then
                        Just i

                    else
                        go (i + 1)

                Nothing ->
                    Nothing
    in
    go 0


{-| How much of a text file is shown (a preview fetches only that much of it).
-}
textLimit : Int
textLimit =
    1000000


{-| Images larger than this are previewed when asked (it fetches the whole file).
-}
imageLimit : Int
imageLimit =
    50000000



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
                [ div [ class "bar" ]
                    [ a [ class "wordmark", href "/" ] [ span [ class "logo", Attr.attribute "aria-hidden" "true" ] [], text "ATDrive" ]
                    , accountArea model
                    ]
                ]
            , div [ class "body" ]
                [ Release.banner ReleaseMsg model.release
                , main_ [] [ page model ]
                , uploadsPanel model
                , footer [ class "foot" ]
                    (Release.footerText ReleaseMsg model.release
                        ++ [ text
                                (" · built "
                                    ++ (Timestamp.parse model.built |> Maybe.map (Timestamp.formatDateTime model.zone) |> Maybe.withDefault model.built)
                                    ++ " from "
                                    ++ model.commit
                                )
                           ]
                    )
                ]
            ]
        ]
    }


{-| The page's top right: who's signed in (their avatar, which opens a menu with signing out);
or signing in, which opens where it is.
-}
accountArea : Model -> Html Msg
accountArea model =
    let
        isOpen which =
            model.panel == Just which
    in
    case model.account of
        In account ->
            let
                shown =
                    model.profile |> Maybe.andThen (keepIf (\p -> p.did == account.did))

                handle =
                    Maybe.map ((++) "@") account.handle

                name =
                    shown |> Maybe.andThen .name |> orElse handle |> Maybe.withDefault account.did
            in
            div [ class "account" ]
                [ button
                    [ class "avatar-button"
                    , Attr.id "account-button"
                    , onClick (TogglePanel AccountPanel)
                    , Attr.attribute "aria-label" "Account"
                    , Attr.attribute "aria-haspopup" "dialog"
                    , Attr.attribute "aria-expanded" (boolText (isOpen AccountPanel))
                    , Attr.title name
                    ]
                    [ avatar shown name ]
                , if isOpen AccountPanel then
                    panelView "Account"
                        [ div [ class "who" ]
                            [ avatar shown name
                            , div [ class "names" ]
                                [ span [ class "name" ] [ text name ]
                                , span [ class "muted", Attr.title account.did ]
                                    [ text
                                        (if Just name == handle then
                                            account.did

                                         else
                                            Maybe.withDefault account.did handle
                                        )
                                    ]
                                ]
                            ]
                        , button
                            [ class "panel-item switch-item"
                            , Attr.id "spaces-switch"
                            , Attr.attribute "role" "switch"
                            , Attr.attribute "aria-checked" (boolText model.spacesShown)
                            , onClick ToggleSpaces
                            ]
                            [ span [ class "icon spaces" ] [], span [ class "label" ] [ text "Spaces folder" ], span [ class "switch" ] [] ]
                        , if account.readsSpaces then
                            text ""

                          else
                            p [ class "panel-note muted", Attr.id "spaces-note" ] [ text "Other apps' data too. Switching it on asks your PDS for access to all your spaces." ]
                        , button [ class "panel-item", Attr.id "sign-out", onClick SignOutClicked ] [ text "Sign out" ]
                        ]

                  else
                    text ""
                ]

        Out ->
            div [ class "account" ]
                [ button
                    [ class "primary compact"
                    , Attr.id "sign-in-button"
                    , onClick (TogglePanel SignInPanel)
                    , Attr.attribute "aria-haspopup" "dialog"
                    , Attr.attribute "aria-expanded" (boolText (isOpen SignInPanel))
                    ]
                    [ text "Sign in" ]
                , if isOpen SignInPanel then
                    signInPanel model.signIn

                  else
                    text ""
                ]

        Checking ->
            -- Holds the place, so the bar doesn't move once it's known.
            div [ class "account checking", Attr.attribute "aria-hidden" "true" ] []


{-| A panel that opens from the top right, over the page: a click outside it, or Escape, closes
it.
-}
panelView : String -> List (Html Msg) -> Html Msg
panelView label content =
    div []
        [ div [ class "panel-backdrop", onClick ClosePanel ] []
        , div
            [ class "panel"
            , Attr.attribute "role" "dialog"
            , Attr.attribute "aria-label" label
            , Html.Events.on "keydown"
                (Decode.field "key" Decode.string
                    |> Decode.andThen
                        (\key ->
                            if key == "Escape" then
                                Decode.succeed ClosePanel

                            else
                                Decode.fail key
                        )
                )
            ]
            content
        ]


signInPanel : SignInForm -> Html Msg
signInPanel form_ =
    panelView "Sign in"
        [ form [ onSubmit SubmittedSignIn, class "stack" ]
            [ label [ Attr.for "handle" ] [ text "Handle" ]
            , input
                [ Attr.id "handle"
                , Attr.value form_.handle
                , onInput TypedHandle
                , Attr.placeholder "you.bsky.social"
                , Attr.attribute "autocomplete" "username"
                , Attr.attribute "autocapitalize" "none"
                , Attr.spellcheck False
                ]
                []
            , button [ Attr.type_ "submit", class "primary", Attr.disabled form_.busy ]
                [ text
                    (if form_.busy then
                        "Continuing…"

                     else
                        "Continue"
                    )
                ]
            ]
        , case form_.problem of
            Just problem ->
                p [ class "problem", Attr.attribute "role" "alert" ] [ text problem ]

            Nothing ->
                text ""
        ]


{-| The account's picture: its avatar, or the first letter of its name.
-}
avatar : Maybe Profile -> String -> Html msg
avatar shown name =
    case shown |> Maybe.andThen .avatar of
        Just url ->
            span [ class "avatar" ] [ img [ Attr.src url, Attr.alt "" ] [] ]

        Nothing ->
            span [ class "avatar initial", Attr.attribute "aria-hidden" "true" ]
                [ text
                    (name
                        |> (\n ->
                                if String.startsWith "@" n then
                                    String.dropLeft 1 n

                                else if String.startsWith "did:" n then
                                    "?"

                                else
                                    n
                           )
                        |> String.left 1
                        |> String.toUpper
                    )
                ]


focusPanelButton : Panel -> Cmd Msg
focusPanelButton which =
    Browser.Dom.focus
        (case which of
            SignInPanel ->
                "sign-in-button"

            AccountPanel ->
                "account-button"
        )
        |> Task.attempt (\_ -> NoOp)


keepIf : (a -> Bool) -> a -> Maybe a
keepIf good a =
    if good a then
        Just a

    else
        Nothing


spinner : Html msg
spinner =
    section [ class "card status", Attr.attribute "aria-live" "polite", Attr.attribute "aria-label" "Loading" ]
        [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] [] ]


{-| Your drive, read for the first time: how far it's got (a large one takes a while on a slow
network).
-}
readingDrive : Progress -> Html msg
readingDrive progress =
    section [ class "card status", Attr.attribute "aria-live" "polite", Attr.attribute "aria-label" "Loading" ]
        [ div [ class "spinner", Attr.attribute "aria-hidden" "true" ] []
        , p [ class "reading" ]
            [ text "Reading your drive"
            , span [ class "muted" ]
                [ text
                    (" · "
                        ++ formatCount progress.items
                        ++ (if progress.items == 1 then
                                " item"

                            else
                                " items"
                           )
                        ++ " · "
                        ++ formatSize progress.bytes
                    )
                ]
            ]
        ]


{-| A count with its thousands apart: 12,345.
-}
formatCount : Int -> String
formatCount n =
    let
        go digits =
            if String.length digits <= 3 then
                digits

            else
                go (String.dropRight 3 digits) ++ "," ++ String.right 3 digits
    in
    if n < 0 then
        "-" ++ go (String.fromInt (negate n))

    else
        go (String.fromInt n)


page : Model -> Html Msg
page model =
    case model.page of
        Starting ->
            spinner

        SigningIn ->
            spinner

        Home home ->
            linkForm home

        Opening { source } ->
            case ( source, model.reading ) of
                ( FromHome, Just progress ) ->
                    readingDrive progress

                _ ->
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


{-| The start page, signed out: a link to open, the one thing to do here (signing in is at the
top right, as everywhere). The page says what to do by its shape, not in sentences.
-}
linkForm : HomeForm -> Html Msg
linkForm home =
    section [ class "landing" ]
        [ div [ class "landing-mark", Attr.attribute "aria-hidden" "true" ] [ span [ class "logo" ] [] ]
        , h1 [] [ text "Open a shared link" ]
        , form [ onSubmit Submitted, class "paste" ]
            [ label [ Attr.for "link", class "visually-hidden" ] [ text "Link" ]
            , input
                [ Attr.id "link"
                , Attr.value home.input
                , onInput Typed
                , Attr.placeholder "https://my.atdrive.app/open#at=…"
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
    section
        ([ class "share"
         , -- On a narrow screen, a file open is shown in place of the list (the style sheet):
           -- under it, it would be out of sight.
           Attr.classList [ ( "showing-file", selected /= Nothing && not share.isFile ) ]
         ]
            ++ dropTarget model viewer
        )
        [ div [ class "share-head" ]
            [ if share.isFile then
                text ""

              else
                path viewer
            , if viewer.source == FromLink then
                shareInfo viewer

              else
                driveInfo model viewer
            , uploadControl model viewer
            ]
        , if share.isFile then
            text ""

          else
            searchBar model viewer
        , case viewer.notFound of
            Just missing ->
                p [ class "problem note", Attr.attribute "role" "alert" ]
                    [ text (missing ++ " isn't here (moved, renamed or deleted?): this is as far as it goes.") ]

            Nothing ->
                text ""
        , -- A space in the Spaces folder that keeps some of what's in it from you.
          case ( viewer.folder |> Maybe.andThen (\folder -> Dict.get folder share.partial), Search.isActive viewer.criteria ) of
            ( Just why, False ) ->
                p [ class "muted note partial", Attr.attribute "role" "status" ] [ text ("Some of it isn't shown. " ++ why) ]

            _ ->
                text ""
        , if viewer.source == FromHome && viewer.folder == Nothing && not (Search.isActive viewer.criteria) && not (List.isEmpty model.pending) then
            pendingShares model

          else
            text ""
        , if columnsShown model viewer then
            columnsView model viewer selected

          else
            div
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
        , case viewer.menu |> Maybe.andThen (\menu -> Tree.get menu.node share.tree |> Maybe.map (Tuple.pair menu)) of
            Just ( menu, node ) ->
                menuView model viewer menu node

            Nothing ->
                text ""
        , dropOverlay model viewer
        ]



-- UPLOADING


{-| Where files chosen or dropped here go: the folder shown (its ID; `""`, the top of the drive),
if it's one files can be added to (`Drive.Upload.target` decides for good, in the worker): a
folder of your own drive, or of a share of yours, but not someone else's share or the Spaces
folder.
-}
uploadTarget : Model -> Viewer -> Maybe String
uploadTarget model viewer =
    let
        share =
            viewer.share

        mine mount =
            case model.account of
                In account ->
                    Dict.get mount share.owners == Just account.did

                _ ->
                    False
    in
    if viewer.source /= FromHome || share.isFile then
        Nothing

    else
        case viewer.folder of
            Nothing ->
                Just ""

            Just id ->
                if Spaces.contains id || Dict.member id share.held then
                    Nothing

                else
                    case ( Tree.get id share.tree |> Maybe.map .kind, String.split "/" id ) of
                        ( Just Folder, [ _ ] ) ->
                            Just id

                        ( Just Folder, mount :: _ ) ->
                            if mine mount then
                                Just id

                            else
                                Nothing

                        ( Just Mount, [ mount ] ) ->
                            if mine mount then
                                Just id

                            else
                                Nothing

                        _ ->
                            Nothing


{-| The folder files go to, in words.
-}
uploadFolderName : Viewer -> String -> String
uploadFolderName viewer folder =
    Tree.get folder viewer.share.tree |> Maybe.map .name |> Maybe.withDefault viewer.share.name


{-| Upload, at the top right of a folder of yours: files or a folder, chosen in the browser's
own dialog (src/ts/main.ts takes them from the input, by its `data-upload-to`). A session from
before uploading was asked for is offered a new sign-in instead.
-}
uploadControl : Model -> Viewer -> Html Msg
uploadControl model viewer =
    case ( model.account, uploadTarget model viewer ) of
        ( In account, Just folder ) ->
            let
                picker label_ attributes =
                    label [ class "item", Attr.attribute "role" "menuitem" ]
                        [ text label_
                        , input
                            ([ Attr.type_ "file"
                             , class "visually-hidden"
                             , Attr.attribute "data-upload-to" folder
                             , Html.Events.on "change" (Decode.succeed (UploadMenu False))
                             ]
                                ++ attributes
                            )
                            []
                        ]
            in
            div [ class "upload" ]
                [ button
                    [ Attr.id "upload-button"
                    , class "primary"
                    , onClick (UploadMenu (not model.uploadMenu))
                    , Attr.attribute "aria-haspopup" "menu"
                    , Attr.attribute "aria-expanded" (boolText model.uploadMenu)
                    ]
                    [ text "Upload" ]
                , if model.uploadMenu then
                    div []
                        [ div [ class "menu-backdrop", onClick (UploadMenu False) ] []
                        , if account.canUpload then
                            div [ class "upload-menu", Attr.attribute "role" "menu", Attr.attribute "aria-label" ("Upload to " ++ uploadFolderName viewer folder) ]
                                [ picker "Files…" [ Attr.multiple True ]
                                , picker "A folder…" [ Attr.attribute "webkitdirectory" "" ]
                                , p [ class "muted hint" ] [ text "Or drop them here." ]
                                ]

                          else
                            div [ class "upload-menu", Attr.attribute "role" "dialog", Attr.attribute "aria-label" "Upload" ]
                                [ p [] [ text "Uploading needs you to sign in again: this browser signed in before it could upload." ]
                                , button [ class "primary", onClick SignInToUpload ] [ text "Sign in again" ]
                                ]
                        ]

                  else
                    text ""
                ]

        _ ->
            text ""


{-| Taking files dragged onto a folder of yours: while they're over the page, it says where
they'll go. Only files: a link or text dragged about is left alone.
-}
dropTarget : Model -> Viewer -> List (Html.Attribute Msg)
dropTarget model viewer =
    case ( model.account, uploadTarget model viewer ) of
        ( In account, Just _ ) ->
            if account.canUpload then
                [ Html.Events.preventDefaultOn "dragenter" (draggingFiles (Dropping True))
                , Html.Events.preventDefaultOn "dragover" (draggingFiles NoOp)
                ]

            else
                []

        _ ->
            []


draggingFiles : msg -> Decode.Decoder ( msg, Bool )
draggingFiles msg =
    Decode.at [ "dataTransfer", "types" ] (Decode.list Decode.string)
        |> Decode.andThen
            (\types ->
                if List.member "Files" types then
                    Decode.succeed ( msg, True )

                else
                    Decode.fail "not files"
            )


{-| Over the whole page while files are dragged onto it. src/ts/main.ts takes them when they're
dropped (by its `data-upload-to`: only it can read folders dropped), so here the drop just ends it.
-}
dropOverlay : Model -> Viewer -> Html Msg
dropOverlay model viewer =
    case ( model.dropping, uploadTarget model viewer ) of
        ( True, Just folder ) ->
            div
                [ class "drop-overlay"
                , Attr.attribute "data-upload-to" folder
                , Html.Events.on "dragleave" (Decode.succeed (Dropping False))
                , Html.Events.preventDefaultOn "dragover" (Decode.succeed ( NoOp, True ))
                , Html.Events.preventDefaultOn "drop" (Decode.succeed ( Dropping False, True ))
                ]
                [ div [ class "drop-card" ] [ text ("Drop to upload to " ++ uploadFolderName viewer folder) ] ]

        _ ->
            text ""


isUploading : UploadItem -> Bool
isUploading item =
    item.state == Queued || item.state == Sending || item.state == Committing


{-| What's being uploaded from this tab, and what was: at the bottom right, until cleared.
-}
uploadsPanel : Model -> Html Msg
uploadsPanel model =
    if List.isEmpty model.uploads then
        text ""

    else
        let
            items =
                model.uploads

            going =
                List.filter isUploading items

            failed =
                List.filter
                    (\i ->
                        case i.state of
                            UploadFailed _ ->
                                True

                            _ ->
                                False
                    )
                    items

            uploaded =
                List.filter (\i -> i.state == Uploaded) items

            count n one many =
                String.fromInt n
                    ++ " "
                    ++ (if n == 1 then
                            one

                        else
                            many
                       )

            title =
                if not (List.isEmpty going) then
                    "Uploading " ++ count (List.length going) "file" "files"

                else if List.isEmpty failed then
                    count (List.length uploaded) "file uploaded" "files uploaded"

                else
                    count (List.length uploaded) "uploaded" "uploaded" ++ ", " ++ count (List.length failed) "failed" "failed"

            percent i =
                if i.size <= 0 then
                    0

                else
                    min 100 (i.done * 100 // i.size)

            uploadRow i =
                li [ class "upload-item" ]
                    [ div [ class "upload-line" ]
                        [ span [ class "upload-name", Attr.title i.name ] [ text i.name ]
                        , case i.state of
                            Queued ->
                                span [ class "muted" ] [ text "Waiting" ]

                            Sending ->
                                span [ class "muted" ] [ text (String.fromInt (percent i) ++ "%") ]

                            Committing ->
                                span [ class "muted" ] [ text "Finalizing" ]

                            Uploaded ->
                                span [ class "done" ] [ text "Uploaded" ]

                            UploadFailed _ ->
                                span [ class "problem" ] [ text "Failed" ]

                            UploadCancelled ->
                                span [ class "muted" ] [ text "Cancelled" ]
                        , if i.state == Queued || i.state == Sending then
                            button [ class "link cancel", onClick (CancelUpload i.id), Attr.attribute "aria-label" ("Cancel " ++ i.name) ] [ text "Cancel" ]

                          else
                            text ""
                        ]
                    , case i.state of
                        Sending ->
                            Html.node "progress" [ Attr.attribute "max" (String.fromInt (max 1 i.size)), Attr.attribute "value" (String.fromInt i.done) ] []

                        UploadFailed why ->
                            p [ class "muted why" ] [ text why ]

                        _ ->
                            if i.folder == "" then
                                text ""

                            else
                                p [ class "muted where" ] [ text ("To " ++ i.folder) ]
                    ]
        in
        section [ class "uploads", Attr.attribute "aria-label" "Uploads" ]
            [ div [ class "uploads-head" ]
                [ h2 [ Attr.attribute "aria-live" "polite" ] [ text title ]
                , if List.isEmpty going then
                    button [ class "link", onClick ClearUploads ] [ text "Close" ]

                  else
                    text ""
                ]
            , ul [] (List.map uploadRow items)
            ]


{-| What can be done with a file or folder, in the order the menu has them.
-}
menuEntries : Model -> Viewer -> Node -> List Entry
menuEntries model viewer node =
    let
        opening =
            if node.kind == File then
                if viewer.selected == Just node.id then
                    []

                else
                    [ Go "Preview" (addressOf viewer (Just node.id)) ]

            else if viewer.folder == Just node.id then
                []

            else
                [ Go "Open" (addressOf viewer (Just node.id)) ]

        download =
            if node.kind == File then
                case Dict.get node.id viewer.files of
                    Just (Ready { downloadUrl }) ->
                        [ Save "Download" downloadUrl node.name ]

                    Just (Unavailable why) ->
                        [ Info ("Can't be downloaded: " ++ why) ]

                    _ ->
                        [ Info "Download (getting it ready…)" ]

            else
                []

        offline =
            if viewer.source /= FromHome || Dict.member node.id viewer.share.held || Spaces.contains node.id then
                []

            else
                case Offline.keptBy model.pins viewer.share.tree node.id of
                    Just by ->
                        if by == node.id then
                            [ Act "Stop keeping offline" (KeepOffline node.id False) ]

                        else
                            [ Info ("Kept offline with " ++ (Tree.get by viewer.share.tree |> Maybe.map .name |> Maybe.withDefault "a folder above")) ]

                    Nothing ->
                        [ Act "Keep offline" (KeepOffline node.id True) ]
    in
    opening ++ download ++ offline


{-| A file's or folder's menu, over everything (a click outside closes it). On a narrow
screen the style sheet makes it a sheet at the bottom.
-}
menuView : Model -> Viewer -> Menu -> Node -> Html Msg
menuView model viewer menu node =
    let
        item i attributes =
            [ Attr.id ("menu-item-" ++ String.fromInt i)
            , Attr.attribute "role" "menuitem"
            , Attr.tabindex -1
            , class "menu-item"
            ]
                ++ attributes

        entry i e =
            case e of
                Go label address ->
                    a (item i [ href address, onClick (CloseMenu False) ]) [ text label ]

                Save label address name ->
                    a (item i [ href address, Attr.download name, onClick (CloseMenu True) ]) [ text label ]

                Act label msg ->
                    button (item i [ onClick (Chosen msg) ]) [ text label ]

                Info note ->
                    span (item i [ class "note", Attr.attribute "aria-disabled" "true" ]) [ text note ]

        keys =
            Html.Events.custom "keydown"
                (Decode.field "key" Decode.string
                    |> Decode.andThen
                        (\key ->
                            if List.member key [ "ArrowDown", "ArrowUp", "Home", "End", "Escape", "Tab" ] then
                                Decode.succeed { message = MenuKey key, stopPropagation = True, preventDefault = True }

                            else
                                Decode.fail "not the menu's"
                        )
                )
    in
    div []
        [ div
            [ class "menu-backdrop"
            , onClick (CloseMenu False)
            , Html.Events.on "wheel" (Decode.succeed (CloseMenu False))
            , Html.Events.on "touchmove" (Decode.succeed (CloseMenu False))
            , Html.Events.preventDefaultOn "contextmenu" (Decode.succeed ( CloseMenu False, True ))
            ]
            []
        , div
            [ class "menu"
            , Attr.attribute "role" "menu"
            , Attr.attribute "aria-label" ("Actions for " ++ node.name)
            , Attr.style "left" (String.fromFloat menu.left ++ "px")
            , Attr.style "top" (String.fromFloat menu.top ++ "px")
            , keys
            ]
            (p [ class "menu-title" ] [ text node.name ] :: List.indexedMap entry (menuEntries model viewer node))
        ]


{-| The button that opens a node's menu.
-}
moreButton : String -> String -> Node -> Html Msg
moreButton element label node =
    button
        [ class "more"
        , Attr.id element
        , Attr.type_ "button"
        , Attr.attribute "aria-label" label
        , Attr.attribute "aria-haspopup" "menu"
        , Attr.title "More"
        , Attr.tabindex -1
        , onClick (OpenMenu node.id (AtElement element))
        ]
        [ span [ class "dots" ] [] ]


{-| Searching the folder you're in (and everything in it) by name, and filters. `/` comes here
(src/ts/main.ts); the down arrow goes on to what's found.
-}
searchBar : Model -> Viewer -> Html Msg
searchBar model viewer =
    let
        c =
            viewer.criteria

        choice : String -> String -> List a -> (a -> String) -> (a -> String) -> Maybe a -> (Maybe a -> Criteria -> Criteria) -> Html Msg
        choice name anyLabel all toName toLabel current set =
            Html.select
                [ class
                    ("filter "
                        ++ name
                        ++ (if current == Nothing then
                                ""

                            else
                                " on"
                           )
                    )
                , Attr.attribute "aria-label" anyLabel
                , onInput (\v -> SetCriteria (set (all |> List.filter (\x -> toName x == v) |> List.head)))
                ]
                (option [ Attr.value "", Attr.selected (current == Nothing) ] [ text anyLabel ]
                    :: List.map (\x -> option [ Attr.value (toName x), Attr.selected (current == Just x) ] [ text (toLabel x) ]) all
                )

        here =
            viewer.folder |> Maybe.andThen (\id -> Tree.get id viewer.share.tree) |> Maybe.map .name |> Maybe.withDefault viewer.share.name

        searching =
            Search.isActive c

        count =
            Array.length viewer.items
    in
    div [ class "search" ]
        [ form [ class "search-box", onSubmit FocusList, Attr.attribute "role" "search" ]
            [ label [ Attr.for "search", class "visually-hidden" ] [ text "Search" ]
            , input
                [ Attr.id "search"
                , Attr.type_ "search"
                , Attr.value c.text
                , onInput SearchTyped
                , Attr.placeholder ("Search " ++ here)
                , Attr.attribute "autocomplete" "off"
                , Attr.attribute "aria-keyshortcuts" "/"
                , Attr.spellcheck False
                , Html.Events.preventDefaultOn "keydown"
                    (Decode.field "key" Decode.string
                        |> Decode.andThen
                            (\key ->
                                if key == "ArrowDown" then
                                    Decode.succeed ( FocusList, True )

                                else
                                    Decode.fail "typed"
                            )
                    )
                ]
                []
            ]
        , div [ class "filters", Attr.attribute "role" "group", Attr.attribute "aria-label" "Filters" ]
            ([ choice "kind" "Any kind" Search.kinds Search.kindName Search.kindLabel c.kind (\v x -> { x | kind = v })
             , choice "modified" "Any time" Search.withins Search.withinName Search.withinLabel c.modified (\v x -> { x | modified = v })
             , choice "size" "Any size" Search.sizes Search.sizeName Search.sizeLabel c.size (\v x -> { x | size = v })
             ]
                ++ (if viewer.source == FromHome then
                        [ choice "shared" "Shared or not" Search.sharings Search.sharingName Search.sharingLabel c.shared (\v x -> { x | shared = v })
                        , label [ class "filter check" ]
                            [ input [ Attr.type_ "checkbox", Attr.checked c.offline, Html.Events.onCheck (\on -> SetCriteria (\x -> { x | offline = on })) ] []
                            , text "Available offline"
                            ]
                        ]

                    else
                        []
                   )
                ++ [ if searching then
                        button [ class "link clear", onClick ClearSearch ] [ text "Clear" ]

                     else
                        text ""
                   , div [ class "segmented layout", Attr.attribute "role" "group", Attr.attribute "aria-label" "View" ]
                        [ button [ onClick (SetColumns False), Attr.attribute "aria-pressed" (boolText (not model.columns)) ] [ text "List" ]
                        , button [ onClick (SetColumns True), Attr.attribute "aria-pressed" (boolText model.columns) ] [ text "Columns" ]
                        ]
                   ]
            )
        , if searching then
            p [ class "found muted", Attr.attribute "aria-live" "polite" ]
                [ text
                    ((if count == 1 then
                        "1 found"

                      else if Maybe.map .more viewer.found == Just True then
                        -- Only the best matches by name were asked for: there are more.
                        String.fromInt count ++ "+ found"

                      else
                        String.fromInt count ++ " found"
                     )
                        ++ (if viewer.folder == Nothing then
                                ""

                            else
                                " in " ++ here
                           )
                    )
                , if viewer.folder == Nothing then
                    text ""

                  else
                    a [ class "subtle", href (searchAddress viewer Nothing c) ] [ text ("Search all of " ++ viewer.share.name) ]
                ]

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
        , -- The folder you're in has a menu too (keeping it offline), in your own drive.
          case viewer.folder |> Maybe.andThen (\id -> Tree.get id viewer.share.tree) of
            Just folder ->
                if viewer.source == FromHome && not (Dict.member folder.id viewer.share.held) && not (Spaces.contains folder.id) then
                    moreButton "menu-for-folder" ("Actions for " ++ folder.name) folder

                else
                    text ""

            Nothing ->
                text ""
        ]


listing : Model -> Viewer -> Html Msg
listing model viewer =
    let
        searching =
            Search.isActive viewer.criteria

        held =
            viewer.folder |> Maybe.andThen (\folder -> Dict.get folder viewer.share.held)

        count =
            Array.length viewer.items

        sort =
            if searching then
                model.searchSort

            else
                Just model.sort
    in
    div [ class "listing", Attr.attribute "role" "region", Attr.attribute "aria-label" "Contents" ]
        [ div [ class "list-head" ]
            [ span [] []
            , column sort Sort.Name "Name"
            , column sort Sort.Size "Size"
            , column sort Sort.Created "Created"
            , column sort Sort.Modified "Modified"
            ]
        , case ( held, searching ) of
            ( Just why, False ) ->
                -- A mount that can't be read: held, never shown as empty.
                p [ class "empty problem", Attr.attribute "role" "alert" ] [ text why ]

            _ ->
                if count == 0 then
                    p [ class "empty muted" ]
                        [ text
                            (if not searching then
                                "Empty folder"

                             else if not (List.isEmpty (Search.words viewer.criteria.text)) && viewer.found == Nothing then
                                "Searching…"

                             else
                                "Nothing found"
                            )
                        ]

                else
                    rows model viewer
        ]


{-| The list's rows: only those in view are drawn (and a few around them), so a folder of tens
of thousands is as quick as a small one. Every row is the same height (`rowHeight`). The keyboard
works the list from here (and from the page, when nothing has the keyboard: `src/ts/main.ts`):
↓ ↑ or j k, Home, End, Page Up and Down move; Enter opens; → or l goes into a folder, and ← or
h back out (as in Finder's column view); Space previews a file, and while its preview is open,
moving previews where the cursor goes; Escape closes the preview, or the search; Backspace or
Alt+↑ goes up too.
-}
rows : Model -> Viewer -> Html Msg
rows model viewer =
    let
        h =
            rowHeight viewer

        count =
            Array.length viewer.items

        overscan =
            8

        first =
            max 0 (floor (viewer.scroll.top / h) - overscan)

        last =
            min (count - 1) (ceiling ((viewer.scroll.top + viewer.scroll.height) / h) + overscan)

        searching =
            Search.isActive viewer.criteria
    in
    div
        [ Attr.id "rows"
        , class
            (if searching then
                "rows results"

             else
                "rows"
            )
        , Attr.tabindex -1
        , Html.Events.on "focusin" (Decode.succeed (ListFocus True))
        , -- Focus going elsewhere on the page; not a row that went away (no `relatedTarget`).
          Html.Events.on "focusout"
            (Decode.field "relatedTarget" (Decode.nullable Decode.value)
                |> Decode.andThen
                    (\to ->
                        if to == Nothing then
                            Decode.fail "nowhere"

                        else
                            Decode.succeed (ListFocus False)
                    )
            )
        , Html.Events.on "scroll"
            (Decode.map2 (\top height -> Scrolled { top = top, height = height })
                (Decode.at [ "target", "scrollTop" ] Decode.float)
                (Decode.at [ "target", "clientHeight" ] Decode.float)
            )
        , Html.Events.preventDefaultOn "keydown" keyDecoder
        ]
        [ Html.Keyed.ul [ Attr.style "height" (String.fromFloat (toFloat count * h) ++ "px") ]
            (List.range first last
                |> List.filterMap (\i -> Array.get i viewer.items |> Maybe.map (\node -> ( node.id, row model viewer i node )))
            )
        ]


{-| The keys the list takes (and keeps from the page: no scrolling on Space or the arrows). As
in Finder's column view, with Vim's letters too: ↓ ↑ (j k) move, → (l) goes into a folder and ←
(h) back out of it.
-}
keyDecoder : Decode.Decoder ( Msg, Bool )
keyDecoder =
    Decode.map4
        (\key alt ctrl meta ->
            if ctrl || meta then
                Nothing

            else if alt then
                if key == "ArrowUp" then
                    Just "Alt+ArrowUp"

                else
                    Nothing

            else if key == "j" then
                Just "ArrowDown"

            else if key == "k" then
                Just "ArrowUp"

            else if key == "l" then
                Just "ArrowRight"

            else if key == "h" then
                Just "ArrowLeft"

            else if List.member key [ "ArrowDown", "ArrowUp", "ArrowRight", "ArrowLeft", "Home", "End", "PageDown", "PageUp", "Enter", " ", "Escape", "Backspace" ] then
                Just key

            else
                Nothing
        )
        (Decode.field "key" Decode.string)
        (Decode.field "altKey" Decode.bool)
        (Decode.field "ctrlKey" Decode.bool)
        (Decode.field "metaKey" Decode.bool)
        |> Decode.andThen
            (\key ->
                case key of
                    Just k ->
                        Decode.succeed ( ListKey k, True )

                    Nothing ->
                        Decode.fail "not a key the list takes"
            )


{-| A column heading, which sorts by it. (`Nothing`: best match first, among search results.)
-}
column : Maybe Sort -> Sort.Key -> String -> Html Msg
column sort key name =
    let
        current =
            Maybe.map .key sort == Just key

        ascending =
            Maybe.map .ascending sort == Just True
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

             else if ascending then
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

                 else if ascending then
                    "↑"

                 else
                    "↓"
                )
            ]
        ]


row : Model -> Viewer -> Int -> Node -> Html Msg
row model viewer index node =
    let
        searching =
            Search.isActive viewer.criteria
    in
    li
        [ Attr.style "transform" ("translateY(" ++ String.fromFloat (toFloat index * rowHeight viewer) ++ "px)")
        , class
            (String.join " "
                [ if viewer.selected == Just node.id then
                    "selected"

                  else
                    ""
                , if index == viewer.cursor then
                    "cursor"

                  else
                    ""
                , if Dict.member node.id viewer.share.held then
                    "held"

                  else
                    ""
                , if node.kind /= File then
                    "dir"

                  else
                    ""
                , if notHere model viewer node then
                    -- Offline, and not here: it won't open.
                    "unavailable"

                  else
                    ""
                ]
            )
        ]
        [ -- One row is in the page's tab order: the one the keyboard is on.
          a
            [ class "row"
            , Attr.id ("row-" ++ String.fromInt index)
            , href (addressOf viewer (Just node.id))
            , Attr.tabindex
                (if index == viewer.cursor then
                    0

                 else
                    -1
                )
            , Attr.attribute "aria-current"
                (if viewer.selected == Just node.id then
                    "true"

                 else
                    "false"
                )

            -- A right click (or the menu key) opens its menu.
            , Html.Events.preventDefaultOn "contextmenu"
                (Decode.map2 (\x y -> ( OpenMenu node.id (AtPoint ("row-" ++ String.fromInt index) x y), True ))
                    (Decode.field "clientX" Decode.float)
                    (Decode.field "clientY" Decode.float)
                )
            ]
            [ span [ class ("icon " ++ iconClass node) ] []
            , span [ class "name" ]
                (span [ class "title" ] (text node.name :: offlineMarks model viewer node)
                    :: (if searching then
                            [ span [ class "where muted" ] [ text (whereIs viewer node) ] ]

                        else
                            []
                       )
                )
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
        , moreButton ("menu-for-" ++ String.fromInt index) ("Actions for " ++ node.name) node
        ]


{-| Columns, as in Finder's column view: the folders this one is in, each to the left of the
next with it picked out; this one, the list the keyboard is in; and to its right, the file open
(its preview) or the folder the cursor is on. Narrower than two columns, it's the list (the style
sheet).
-}
columnsView : Model -> Viewer -> Maybe Node -> Html Msg
columnsView model viewer selected =
    Html.Keyed.node "div"
        [ Attr.id "cols", class "cols" ]
        (List.map (\c -> ( "in" ++ c.key, asideColumn viewer c )) viewer.trail
            ++ ( "here", listing model viewer )
            :: (case ( selected, viewer.peek ) of
                    ( Just node, _ ) ->
                        [ ( "file", fileView model viewer node ) ]

                    ( Nothing, Just c ) ->
                        [ ( "peek" ++ c.key, asideColumn viewer c ) ]

                    _ ->
                        []
               )
        )


{-| A folder's column beside the one the keyboard is in: its rows are links (a click goes
there), drawn only where it's scrolled to, as the list's are.
-}
asideColumn : Viewer -> Column -> Html Msg
asideColumn viewer c =
    let
        h =
            rowHeight viewer

        scroll =
            Dict.get c.key viewer.columnScroll |> Maybe.withDefault { top = 0, height = viewer.scroll.height }

        count =
            Array.length c.items

        first =
            max 0 (floor (scroll.top / h) - 8)

        last =
            min (count - 1) (ceiling ((scroll.top + scroll.height) / h) + 8)

        name =
            c.folder |> Maybe.andThen (\id -> Tree.get id viewer.share.tree) |> Maybe.map .name |> Maybe.withDefault viewer.share.name
    in
    div [ class "listing aside", Attr.attribute "role" "region", Attr.attribute "aria-label" name ]
        [ case c.folder |> Maybe.andThen (\folder -> Dict.get folder viewer.share.held) of
            Just why ->
                p [ class "empty problem" ] [ text why ]

            Nothing ->
                if count == 0 then
                    p [ class "empty muted" ] [ text "Empty folder" ]

                else
                    div
                        [ Attr.id ("col-" ++ c.key)
                        , class "rows"
                        , Attr.tabindex -1
                        , Html.Events.on "scroll"
                            (Decode.map2 (\top height -> ColumnScrolled c.key { top = top, height = height })
                                (Decode.at [ "target", "scrollTop" ] Decode.float)
                                (Decode.at [ "target", "clientHeight" ] Decode.float)
                            )
                        ]
                        [ Html.Keyed.ul [ Attr.style "height" (String.fromFloat (toFloat count * h) ++ "px") ]
                            (List.range first last
                                |> List.filterMap
                                    (\i ->
                                        Array.get i c.items
                                            |> Maybe.map
                                                (\node ->
                                                    ( node.id
                                                    , li
                                                        [ Attr.style "transform" ("translateY(" ++ String.fromFloat (toFloat i * h) ++ "px)")
                                                        , Attr.classList
                                                            [ ( "selected", c.on == Just node.id )
                                                            , ( "dir", node.kind /= File )
                                                            , ( "held", Dict.member node.id viewer.share.held )
                                                            ]
                                                        ]
                                                        [ a [ class "row", href (addressOf viewer (Just node.id)), Attr.tabindex -1 ]
                                                            [ span [ class ("icon " ++ iconClass node) ] []
                                                            , span [ class "name" ] [ span [ class "title" ] [ text node.name ] ]
                                                            ]
                                                        ]
                                                    )
                                                )
                                    )
                            )
                        ]
        ]


{-| The folder a search result is in, from the top.
-}
whereIs : Viewer -> Node -> String
whereIs viewer node =
    String.join " / " (viewer.share.name :: List.map .name (Tree.ancestors node.id viewer.share.tree))


day : Model -> Maybe String -> String
day model =
    Maybe.andThen Timestamp.parse >> Maybe.map (Timestamp.formatDay model.zone) >> Maybe.withDefault ""


iconClass : Node -> String
iconClass node =
    case node.kind of
        Folder ->
            if node.id == Spaces.folderId then
                "spaces"

            else
                "folder"

        Mount ->
            "shared"

        File ->
            let
                mimeType =
                    Mime.fromName node.name
            in
            case ( Mime.preview mimeType, Mime.category mimeType ) of
                ( _, Mime.ImageFile ) ->
                    "image"

                ( _, Mime.VideoFile ) ->
                    "video"

                ( _, Mime.AudioFile ) ->
                    "audio"

                ( Mime.Pdf, _ ) ->
                    "pdf"

                ( _, Mime.ArchiveFile ) ->
                    "archive"

                ( Mime.Text, _ ) ->
                    "text"

                ( _, Mime.DocumentFile ) ->
                    "text"

                _ ->
                    "file"


isMarkdown : Node -> Bool
isMarkdown node =
    Mime.fromName node.name == "text/markdown"


fileView : Model -> Viewer -> Node -> Html Msg
fileView model viewer node =
    let
        kind =
            Mime.preview (Mime.fromName node.name)

        unavailable =
            notHere model viewer node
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
            , div [ class "file-actions" ]
                [ moreButton "menu-for-file" ("Actions for " ++ node.name) node
                , if viewer.share.isFile then
                    text ""

                  else
                    a [ class "close", href (addressOf viewer viewer.folder), Attr.attribute "aria-label" "Close" ] [ text "×" ]
                ]
            ]
        , if unavailable then
            p [ class "problem" ] [ text "Not available offline" ]

          else
            text ""
        , case Dict.get node.id viewer.files of
            Just (Ready { url, downloadUrl }) ->
                div []
                    [ if unavailable then
                        text ""

                      else
                        preview model viewer node kind url
                    , -- The menu has it; a page that's one file, or one with nothing to show, has it here too.
                      if viewer.share.isFile || kind == Mime.NoPreview then
                        a [ class "button primary", href downloadUrl, Attr.download node.name ] [ text "Download" ]

                      else
                        text ""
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
                        state.syncedAt
                            |> Maybe.map
                                (\t ->
                                    ( Timestamp.ago model.now t
                                    , Timestamp.formatDateTime model.zone (Time.millisToPosix t)
                                    )
                                )
                in
                case ( state.unreachable, at ) of
                    ( Just why, Just ( ago, when ) ) ->
                        span [ class "sync offline", Attr.title (why ++ " (synced " ++ when ++ ")") ] [ text ("Offline · synced " ++ ago) ]

                    ( Just why, Nothing ) ->
                        span [ class "sync offline", Attr.title why ] [ text "Offline" ]

                    ( Nothing, _ ) ->
                        if state.syncing then
                            span [ class "sync" ] [ text "Syncing…" ]

                        else
                            case at of
                                Just ( ago, when ) ->
                                    span [ class "sync", Attr.title when ] [ text ("Synced " ++ ago) ]

                                Nothing ->
                                    text ""

            Nothing ->
                text ""
        , case viewer.folder of
            Just id ->
                case Offline.keptBy model.pins viewer.share.tree id of
                    Just _ ->
                        span [ class "kept-note" ] [ text "Kept offline" ]

                    Nothing ->
                        text ""

            Nothing ->
                text ""
        ]


{-| Marks on a row: kept offline, or available offline (every chunk here).
-}
offlineMarks : Model -> Viewer -> Node -> List (Html msg)
offlineMarks model viewer node =
    if viewer.source /= FromHome then
        []

    else if Set.member node.id model.pins then
        [ span [ class "mark kept", Attr.title "Kept offline", Attr.attribute "aria-label" "Kept offline" ] [] ]

    else if node.kind == File && Set.member node.id model.available then
        [ span [ class "mark available", Attr.title "Available offline", Attr.attribute "aria-label" "Available offline" ] [] ]

    else
        []


{-| What this browser is doing with what it keeps, when it's doing anything: fetching files to
keep offline, or a problem.
-}
storage : Model -> Html msg
storage model =
    case model.offline of
        Just state ->
            let
                parts =
                    List.filterMap identity
                        [ if state.fetching > 0 then
                            Just
                                (text
                                    ("Fetching "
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
                        , state.problem |> Maybe.map (\problem -> span [ class "problem" ] [ text (" " ++ problem) ])
                        ]
            in
            if List.isEmpty parts then
                text ""

            else
                p [ class "muted note storage" ] parts

        Nothing ->
            text ""


{-| The last sync couldn't reach the server: what's shown is what's kept here.
-}
isOffline : Model -> Bool
isOffline model =
    model.sync |> Maybe.andThen .unreachable |> (/=) Nothing


{-| A file in your drive that can't be shown: offline, and not kept in this browser.
-}
notHere : Model -> Viewer -> Node -> Bool
notHere model viewer node =
    viewer.source == FromHome && node.kind == File && isOffline model && not (Set.member node.id model.available)


{-| A text file: Markdown rendered (or as source), code highlighted, anything else as it is.
Only its start is fetched (`textLimit`).
-}
textPreview : Model -> Viewer -> Node -> Html Msg
textPreview model viewer node =
    let
        toggle =
            div [ class "segmented", Attr.attribute "role" "group", Attr.attribute "aria-label" "Show" ]
                [ button [ onClick (RenderMarkdown True), Attr.attribute "aria-pressed" (boolText model.renderMarkdown) ] [ text "Rendered" ]
                , button [ onClick (RenderMarkdown False), Attr.attribute "aria-pressed" (boolText (not model.renderMarkdown)) ] [ text "Source" ]
                ]

        cut =
            case node.size of
                Just size ->
                    if size > textLimit then
                        p [ class "muted note" ] [ text ("Showing the first " ++ formatSize textLimit ++ " of " ++ formatSize size) ]

                    else
                        text ""

                Nothing ->
                    text ""
    in
    case Dict.get node.id viewer.texts of
        Nothing ->
            div [ class "preview status" ] [ div [ class "spinner" ] [] ]

        Just (Err why) ->
            p [ class "problem" ] [ text ("Can't be shown: " ++ why) ]

        Just (Ok source) ->
            if isMarkdown node then
                div []
                    [ toggle
                    , if model.renderMarkdown then
                        Html.Lazy.lazy renderedMarkdown source

                      else
                        Html.Lazy.lazy2 codeView "" source
                    , cut
                    ]

            else
                div [] [ Html.Lazy.lazy2 codeView (Mime.extension node.name) source, cut ]


renderedMarkdown : String -> Html msg
renderedMarkdown source =
    case MarkdownView.view source of
        Ok rendered ->
            div [ class "preview tall document" ] [ rendered ]

        Err why ->
            div []
                [ p [ class "problem" ] [ text ("Can't be rendered: " ++ why) ]
                , codeView "" source
                ]


{-| Text, highlighted if it's code in a language `Highlight` knows (and not too long to).
-}
codeView : String -> String -> Html msg
codeView ext source =
    div [ class "preview tall document source" ]
        [ case Highlight.language ext of
            Just lang ->
                if String.length source <= 200000 then
                    Highlight.view (Highlight.tokens lang source)

                else
                    Html.pre [ class "code" ] [ Html.code [] [ text source ] ]

            Nothing ->
                Html.pre [ class "code" ] [ Html.code [] [ text source ] ]
        ]


boolText : Bool -> String
boolText b =
    if b then
        "true"

    else
        "false"


{-| A file's preview, from its `/file/…` URL (the service worker serves it, a range at a time:
video, audio and PDFs fetch only what's shown).
-}
preview : Model -> Viewer -> Node -> Mime.Preview -> String -> Html Msg
preview model viewer node kind url =
    case kind of
        Mime.Image ->
            let
                size =
                    Maybe.withDefault 0 node.size
            in
            if size > imageLimit && not (Set.member node.id viewer.large) && not (Set.member node.id model.available) then
                -- The whole image would be fetched (and cached): only if asked.
                div [ class "preview large" ]
                    [ button [ onClick (ShowLarge node.id) ] [ text ("Show preview (" ++ formatSize size ++ ")") ] ]

            else
                div [ class "preview" ] [ img [ Attr.src url, Attr.alt node.name ] [] ]

        Mime.Video ->
            div [ class "preview" ] [ Html.video [ Attr.src url, Attr.controls True, Attr.attribute "preload" "metadata" ] [] ]

        Mime.Audio ->
            div [ class "preview" ] [ Html.audio [ Attr.src url, Attr.controls True, Attr.attribute "preload" "metadata" ] [] ]

        Mime.Pdf ->
            -- pdf.js, drawing the pages in view (src/ts/elements/pdfView.ts). It reads the file
            -- a range at a time, so a page needs only its part of it.
            div [ class "preview tall pdf" ] [ Html.node "pdf-view" [ Attr.attribute "src" url, Attr.attribute "label" node.name ] [] ]

        Mime.Text ->
            textPreview model viewer node

        Mime.NoPreview ->
            -- What it is, by its icon and its kind; the Download button is under it.
            div [ class "preview none" ]
                [ span [ class ("icon " ++ iconClass node), Attr.attribute "aria-hidden" "true" ] []
                , span [ class "muted" ]
                    [ text (String.join " · " (List.filterMap identity [ Mime.describe node.name, Maybe.map formatSize node.size ])) ]
                ]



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
    -- Each unit up to what rounds to 1000 of it (999,999 bytes is 1 MB, not 1000 KB).
    if bytes < 1000 then
        String.fromInt bytes
            ++ (if bytes == 1 then
                    " byte"

                else
                    " bytes"
               )

    else if bytes < 999500 then
        f (toFloat bytes / 1000) "KB"

    else if bytes < 999500000 then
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
