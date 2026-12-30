port module Worker exposing (main)

{-| The headless half of the web client, in a Web Worker: it decides, and the TypeScript services
beside it (src/ts/worker.ts) do the network, crypto and storage. The page talks to it in
`Protocol` messages.

Signed in, it keeps the account's drive here (PLAN.md, "Web client → Offline"): every space of
it (the home drive and what's mounted in it) as last synced, in the local database, so the drive
opens from there, offline too, and is brought up to date from each space's change feed
(`Drive.Sync`). Only metadata is synced ahead of time: file contents are fetched when they're
read, or when they're kept offline.

One tab's worker owns the database. One worker for this login syncs. The others read what
it kept and hear when it changed. Without a database (a browser that can't keep one), each tab
syncs on its own, into memory.

-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Device as Device
import Drive.Download as Download
import Drive.Home as Home exposing (Home)
import Drive.Inbox as Inbox
import Drive.Offline as Offline
import Drive.Search as Search
import Drive.Share as Share exposing (Share)
import Drive.Spaces as Spaces
import Drive.Sync as Sync
import Drive.Tree as Tree
import Drive.Upload as Upload
import Drive.UploadQueue as Queue exposing (Batch)
import Json.Decode as Decode
import Json.Encode as Encode
import Link
import Mime
import Protocol exposing (FromWorker(..), ToWorker(..))
import Service.Auth as Auth
import Service.Cache as Cache
import Service.Files as Files
import Service.Identity as Identity
import Service.Space as Space
import Service.Store as Store
import Service.Upload
import Set exposing (Set)
import Task
import Time



-- PORTS


port fromPage : (Decode.Value -> msg) -> Sub msg


port toPage : Decode.Value -> Cmd msg


{-| elm-concurrent-task's two ports, to the services.
-}
port send : Decode.Value -> Cmd msg


port receive : (Decode.Value -> msg) -> Sub msg


{-| What happens without being asked (src/ts/worker.ts): this worker now owns the database, news
from the one that does, a sync asked for, chunks cached, the network back, how far reading a
whole repo has got.
-}
port fromServices : (Decode.Value -> msg) -> Sub msg



-- MODEL


type alias Model =
    { tasks : ConcurrentTask.Pool Msg
    , opening : Maybe Int
    , share : Maybe Share
    , account : Maybe String
    , readsSpaces : Bool
    , canUpload : Bool
    , drive : Maybe Drive
    , leader : Bool
    , generation : Int
    , uploads : Uploads
    }


{-| Uploads chosen in this tab (`Drive.Upload`): each file, by its ID in the upload service, as
the page lists them (in the order they were chosen), and the batches still going: one per
choice, into one folder. A few files are stored at once (`filesAtOnce`); the rest wait their
turn.
-}
type alias Uploads =
    { items : Dict String Protocol.UploadItem
    , order : List String
    , batches : Dict Int Batch
    , next : Int
    }


noUploads : Uploads
noUploads =
    { items = Dict.empty, order = [], batches = Dict.empty, next = 0 }


{-| How many files are stored at once (each with a few chunks in flight: `upload.ts`).
-}
filesAtOnce : Int
filesAtOnce =
    2


{-| The signed-in account's drive.

  - `stored`: the database opened (what's kept is there, and shared with the other tabs).
  - `kept`, `held`: each space as last synced, and those that can't be seen (why).
  - `targets`: how each space is read (its session), made as they're needed.
  - `waiting`: the page's requests for the drive, answered once it's built.
  - `unsaved`: what syncs took in, saved once the drive they built is shown (`saveSynced`);
    `unannounced`: the other tabs are told it changed once it's saved.
  - `spacesOn`: the Spaces folder is shown (a setting of this browser's, kept with the drive);
    `spaces`: what's in it, as last read (`Drive.Spaces`), kept too; `spaceSessions`: how its
    spaces are read, made as they're needed.

-}
type alias Drive =
    { did : String
    , loaded : Bool
    , stored : Bool
    , me : Maybe Identity.ResolveDidResult
    , kept : Dict String Sync.Kept
    , held : Dict String String
    , targets : Dict String Sync.Target
    , home : HomeState
    , building : Bool
    , rebuild : Bool
    , waiting : List Int
    , unlockProblem : Maybe String
    , sync : SyncState
    , pins : Set String
    , offline : Maybe Protocol.OfflineState
    , offlineWork : OfflineWork
    , failedFetches : Set String
    , fetchProblem : Maybe String
    , askedPending : Bool
    , unsaved : List Sync.Save
    , unannounced : Bool
    , spacesOn : Bool
    , spaces : Maybe Spaces.Snapshot
    , spaceSessions : Spaces.Sessions
    , readingSpaces : Bool
    }


{-| A scan owns its snapshot. A pin or tree change invalidates it, or discards the
rest of a download queue. Only the current file may finish before we scan again.
-}
type OfflineWork
    = Idle
    | Checking
    | CheckAgain
    | Fetching (List String) AfterBatch


type AfterBatch
    = Stop
    | Recheck


type alias Login =
    { did : String, generation : Int }


type HomeState
    = NotBuilt
    | Built Home
    | LockedOut Device.Locked
    | Broken { title : String, detail : String }


type alias SyncState =
    { running : Bool
    , again : Bool
    , startedAt : Int
    , syncedAt : Maybe Int
    , unreachable : Maybe String
    , synced : Set String
    }


newDrive : String -> Drive
newDrive did =
    { did = did
    , loaded = False
    , stored = False
    , me = Nothing
    , kept = Dict.empty
    , held = Dict.empty
    , targets = Dict.empty
    , home = NotBuilt
    , building = False
    , rebuild = False
    , waiting = []
    , unlockProblem = Nothing
    , sync = { running = False, again = False, startedAt = 0, syncedAt = Nothing, unreachable = Nothing, synced = Set.empty }
    , pins = Set.empty
    , offline = Nothing
    , offlineWork = Idle
    , failedFetches = Set.empty
    , fetchProblem = Nothing
    , askedPending = False
    , unsaved = []
    , unannounced = False
    , spacesOn = False
    , spaces = Nothing
    , spaceSessions = Dict.empty
    , readingSpaces = False
    }


type alias Loaded =
    { stored : Bool
    , leader : Bool
    , kept : List Sync.Kept
    , pins : List String
    , me : Maybe Identity.ResolveDidResult
    , spaces : KeptSpaces
    }


{-| The Spaces folder's setting, and what's in it, as kept.
-}
type alias KeptSpaces =
    { on : Bool
    , snapshot : Maybe Spaces.Snapshot
    }


type alias SpaceSynced =
    { space : String
    , target : Maybe Sync.Target
    , synced : Sync.Synced
    }


type alias Refreshed =
    { usage : Cache.Usage
    , available : List String
    , missing : List String
    }


type Msg
    = FromPage Decode.Value
    | FromServices Decode.Value
    | Opened Int (ConcurrentTask.Response Share.Problem Share)
    | Prepared { generation : Int, request : Int, file : String } (ConcurrentTask.Response Never ( Maybe Sync.Target, Result String Files.RegisterResult ))
    | Account Int (ConcurrentTask.Response Auth.Error (Maybe Protocol.Account))
    | SignInDone Int (ConcurrentTask.Response Auth.Error { account : Protocol.Account, returnTo : Maybe String })
    | SignInStarted (ConcurrentTask.Response Auth.Error String)
    | ProfileLoaded String (ConcurrentTask.Response Identity.Error Identity.ProfileResult)
    | SignOutDone (ConcurrentTask.Response Never ())
    | PendingFound Int (ConcurrentTask.Response Never (List Inbox.Pending))
    | DriveLoaded String (ConcurrentTask.Response Never Loaded)
    | Reloaded String (ConcurrentTask.Response Never { kept : List Sync.Kept, pins : List String, spaces : KeptSpaces })
    | HomeBuilt String (ConcurrentTask.Response Home.Problem Home)
    | SyncAt Bool Time.Posix
    | Synced String (ConcurrentTask.Response Never (List SpaceSynced))
    | Acted String (ConcurrentTask.Response Never (Maybe String))
    | Pinned Login (ConcurrentTask.Response Never ())
    | OfflineRefreshed Login (ConcurrentTask.Response Never Refreshed)
    | Fetched Login String (ConcurrentTask.Response Never ( Maybe Sync.Target, Result Cache.Error () ))
    | Searched Int Int String (ConcurrentTask.Response Store.Error (List String))
    | Saved String Bool (ConcurrentTask.Response Never ())
    | SpacesRead String (ConcurrentTask.Response Never ( Spaces.Snapshot, Spaces.Sessions ))
    | PreparedSpaceFile { generation : Int, request : Int, file : String } (ConcurrentTask.Response Never ( List ( String, String ), Result String Files.RegisterResult ))
    | UploadReady Int (ConcurrentTask.Response Upload.Problem ( String, Dict String String ))
    | FileUploaded Int String (ConcurrentTask.Response Upload.Problem String)
    | Done (ConcurrentTask.Response Never ())
    | OnProgress ( ConcurrentTask.Pool Msg, Cmd Msg )


main : Program () Model Msg
main =
    Platform.worker
        { init =
            \_ ->
                ( { tasks = ConcurrentTask.pool
                  , opening = Nothing
                  , share = Nothing
                  , account = Nothing
                  , readsSpaces = False
                  , canUpload = False
                  , drive = Nothing
                  , leader = False
                  , generation = 0
                  , uploads = noUploads
                  }
                , Cmd.none
                )
        , update = update
        , subscriptions = subscriptions
        }


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.batch
        [ fromPage FromPage
        , fromServices FromServices
        , ConcurrentTask.onProgress { send = send, receive = receive, onProgress = OnProgress } model.tasks
        ]



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        FromPage value ->
            case Decode.decodeValue Protocol.toWorkerDecoder value of
                Ok message ->
                    fromThePage message model

                Err _ ->
                    ( model, Cmd.none )

        FromServices value ->
            fromTheServices value model

        Opened request response ->
            if model.opening /= Just request then
                -- Superseded by a newer link.
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success share ->
                        ( { model | opening = Nothing, share = Just share }
                        , reply
                            (ShareOpened
                                { request = request
                                , share =
                                    { ownerDid = share.owner.did
                                    , ownerHandle = share.owner.handle
                                    , name = share.name
                                    , encrypted = share.encrypted
                                    , isFile = share.isFile
                                    , tree = share.tree
                                    , held = Dict.empty
                                    , partial = Dict.empty
                                    , owners = Dict.empty
                                    }
                                }
                            )
                        )

                    ConcurrentTask.Error problem ->
                        let
                            { title, detail } =
                                Share.describe problem
                        in
                        ( { model | opening = Nothing }, reply (ShareFailed { request = request, title = title, detail = detail }) )

                    ConcurrentTask.UnexpectedError error ->
                        ( { model | opening = Nothing }
                        , reply
                            (ShareFailed
                                { request = request
                                , title = "Something went wrong opening this link"
                                , detail = unexpected error
                                }
                            )
                        )

        Account generation response ->
            if generation /= model.generation then
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success (Just account) ->
                        signedIn account Nothing model

                    ConcurrentTask.Success Nothing ->
                        ( { model | account = Nothing, drive = Nothing }, reply SignedOut )

                    ConcurrentTask.Error error ->
                        ( model, reply (SignInFailed { message = authMessage error }) )

                    ConcurrentTask.UnexpectedError error ->
                        ( model, reply (SignInFailed { message = unexpected error }) )

        SignInDone generation response ->
            if generation /= model.generation then
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success { account, returnTo } ->
                        signedIn account returnTo model

                    ConcurrentTask.Error error ->
                        ( model, reply (SignInFailed { message = authMessage error }) )

                    ConcurrentTask.UnexpectedError error ->
                        ( model, reply (SignInFailed { message = unexpected error }) )

        SignInStarted response ->
            case response of
                ConcurrentTask.Success url ->
                    ( model, reply (GoSignIn { url = url }) )

                ConcurrentTask.Error error ->
                    ( model, reply (SignInFailed { message = authMessage error }) )

                ConcurrentTask.UnexpectedError error ->
                    ( model, reply (SignInFailed { message = unexpected error }) )

        ProfileLoaded did (ConcurrentTask.Success shown) ->
            if model.account == Just did then
                ( model, reply (GotProfile { did = did, name = shown.displayName, avatar = shown.avatar }) )

            else
                ( model, Cmd.none )

        ProfileLoaded _ _ ->
            -- Offline, say: the page shows the account without it.
            ( model, Cmd.none )

        PendingFound generation (ConcurrentTask.Success shares) ->
            if generation == model.generation then
                ( model, reply (PendingShares shares) )

            else
                ( model, Cmd.none )

        PendingFound _ _ ->
            ( model, Cmd.none )

        SignOutDone response ->
            let
                result =
                    case response of
                        ConcurrentTask.Success () ->
                            SignedOut

                        ConcurrentTask.Error impossible ->
                            Basics.never impossible

                        ConcurrentTask.UnexpectedError error ->
                            SignOutFailed { message = unexpected error }
            in
            ( model, reply result )

        Prepared { generation, request, file } response ->
            if generation /= model.generation then
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success ( target, result ) ->
                        let
                            withTarget =
                                case target of
                                    Just t ->
                                        mapDrive (\d -> ( { d | targets = Dict.insert t.space t d.targets }, Cmd.none )) model

                                    Nothing ->
                                        ( model, Cmd.none )
                        in
                        case result of
                            Ok registered ->
                                withTarget |> andAlso (reply (FileReady { request = request, file = file, url = registered.url, downloadUrl = registered.downloadUrl }))

                            Err why ->
                                withTarget |> andAlso (reply (FileFailed { request = request, file = file, message = why }))

                    ConcurrentTask.Error impossible ->
                        Basics.never impossible

                    ConcurrentTask.UnexpectedError error ->
                        ( model, reply (FileFailed { request = request, file = file, message = unexpected error }) )

        DriveLoaded did (ConcurrentTask.Success loaded) ->
            forDrive did model <|
                \drive ->
                    let
                        loadedDrive =
                            { drive
                                | loaded = True
                                , stored = loaded.stored
                                , me = loaded.me
                                , kept = loaded.kept |> List.map (\k -> ( k.space, k )) |> Dict.fromList
                                , pins = Set.fromList loaded.pins
                                , spacesOn = spacesOn
                                , spaces = loaded.spaces.snapshot
                            }

                        -- Without the grant it isn't read, whatever this browser kept (a
                        -- sign-in since that didn't ask for it).
                        spacesOn =
                            loaded.spaces.on && model.readsSpaces

                        withLeader =
                            { model | leader = model.leader || loaded.leader }
                    in
                    (if Dict.member (Home.homeSpace did) loadedDrive.kept then
                        -- What's kept opens at once; then it's brought up to date.
                        build loadedDrive withLeader |> andThen (askSync False)

                     else
                        -- Nothing kept yet: the first sync brings it.
                        requestSync True ( loadedDrive, withLeader )
                    )
                        |> andAlso (reply (SpacesShown { on = spacesOn }))

        DriveLoaded _ _ ->
            ( model, Cmd.none )

        Reloaded did (ConcurrentTask.Success reloaded) ->
            forDrive did model <|
                \drive ->
                    let
                        spacesOn =
                            reloaded.spaces.on && model.readsSpaces

                        turnedOn =
                            spacesOn && not drive.spacesOn
                    in
                    build
                        { drive
                            | kept = reloaded.kept |> List.map (\k -> ( k.space, k )) |> Dict.fromList
                            , pins = Set.fromList reloaded.pins
                            , spacesOn = spacesOn
                            , spaces =
                                -- What this tab read itself, if it reads them.
                                if syncs model drive && spacesOn then
                                    orElse reloaded.spaces.snapshot drive.spaces

                                else
                                    reloaded.spaces.snapshot
                        }
                        model
                        |> andAlso
                            (if spacesOn /= drive.spacesOn then
                                reply (SpacesShown { on = spacesOn })

                             else
                                Cmd.none
                            )
                        |> andThen
                            (if turnedOn then
                                askSync True

                             else
                                \m -> ( m, Cmd.none )
                            )

        Reloaded _ _ ->
            ( model, Cmd.none )

        HomeBuilt did response ->
            forDrive did model <| \drive -> built response { drive | building = False } model

        SyncAt force now ->
            case model.drive of
                Just drive ->
                    if syncs model drive then
                        startSync force (Time.posixToMillis now) drive model
                            |> andThen (readSpaces force (Time.posixToMillis now))

                    else
                        ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        Synced did (ConcurrentTask.Success results) ->
            forDrive did model <| \drive -> synced results drive model

        Synced did _ ->
            forDrive did model <| \drive -> ( { drive | sync = (\s -> { s | running = False }) drive.sync }, model ) |> reportSync

        Acted did (ConcurrentTask.Success problem) ->
            forDrive did model <|
                \drive ->
                    -- Built again from what's synced now (the keyring wrapped for this browser,
                    -- its device record), with what went wrong, if anything did.
                    requestSync True ( { drive | unlockProblem = problem }, model )

        Acted _ _ ->
            ( model, Cmd.none )

        Pinned owner _ ->
            forLogin owner model <|
                \drive ->
                    refreshOffline ( drive, model )
                        |> settle
                        |> andThen (announce (Encode.object [ ( "type", Encode.string "pins" ) ]))

        OfflineRefreshed owner response ->
            forLogin owner model <|
                \drive ->
                    case drive.offlineWork of
                        CheckAgain ->
                            -- Even a failed scan must pass on the outstanding request.
                            refreshOffline ( { drive | offlineWork = Idle }, model ) |> settle

                        Checking ->
                            case response of
                                ConcurrentTask.Success refreshed ->
                                    offlineRefreshed refreshed { drive | offlineWork = Idle } model

                                _ ->
                                    ( { drive | offlineWork = Idle }, model ) |> noCmd

                        _ ->
                            ( model, Cmd.none )

        Fetched owner file response ->
            forLogin owner model <|
                \drive ->
                    case drive.offlineWork of
                        Fetching rest after ->
                            fetched file response rest after { drive | offlineWork = Idle } model

                        _ ->
                            ( model, Cmd.none )

        Searched request limit query response ->
            case response of
                ConcurrentTask.Success ((_ :: _) as ids) ->
                    ( model, reply (Found { request = request, ids = ids, indexed = True }) )

                _ ->
                    ( model, searchHere request limit query model )

        Saved did changed _ ->
            if changed && Maybe.map .did model.drive == Just did then
                announce (Encode.object [ ( "type", Encode.string "changed" ) ]) model

            else
                ( model, Cmd.none )

        SpacesRead did (ConcurrentTask.Success ( snapshot, sessions )) ->
            forDrive did model <|
                \drive ->
                    if not drive.spacesOn then
                        -- Turned off meanwhile.
                        ( { model | drive = Just { drive | readingSpaces = False } }, Cmd.none )

                    else
                        let
                            changed =
                                Maybe.map spacesFingerprint drive.spaces /= Just (spacesFingerprint snapshot)

                            updated =
                                { drive | spaces = Just snapshot, spaceSessions = sessions, readingSpaces = False }
                        in
                        (if changed then
                            build updated model

                         else
                            ( { model | drive = Just updated }, Cmd.none )
                        )
                            |> andThen (keepSpaces updated changed)

        SpacesRead did _ ->
            forDrive did model <| \drive -> ( { model | drive = Just { drive | readingSpaces = False } }, Cmd.none )

        PreparedSpaceFile { generation, request, file } response ->
            if generation /= model.generation then
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success ( sessions, result ) ->
                        mapDrive (\d -> ( { d | spaceSessions = Dict.union (Dict.fromList sessions) d.spaceSessions }, Cmd.none )) model
                            |> andAlso
                                (case result of
                                    Ok registered ->
                                        reply (FileReady { request = request, file = file, url = registered.url, downloadUrl = registered.downloadUrl })

                                    Err why ->
                                        reply (FileFailed { request = request, file = file, message = why })
                                )

                    ConcurrentTask.Error impossible ->
                        Basics.never impossible

                    ConcurrentTask.UnexpectedError error ->
                        ( model, reply (FileFailed { request = request, file = file, message = unexpected error }) )

        UploadReady batch response ->
            uploadReady batch response model

        FileUploaded batch file response ->
            fileUploaded batch file response model

        Done _ ->
            ( model, Cmd.none )

        OnProgress ( tasks, cmd ) ->
            ( { model | tasks = tasks }, cmd )


fromThePage : ToWorker -> Model -> ( Model, Cmd Msg )
fromThePage toWorker model =
    case toWorker of
        OpenLink { request, link } ->
            case Link.parse link of
                Nothing ->
                    ( model
                    , reply
                        (ShareFailed
                            { request = request
                            , title = "That isn't a link to a share"
                            , detail = "Links to shares start with https://…/open#at=, atdrive://open, or at://."
                            }
                        )
                    )

                Just parsed ->
                    attempt (Opened request) (Share.open (model.account /= Nothing) parsed) { model | opening = Just request }

        OpenHome { request } ->
            case model.drive of
                Just drive ->
                    case drive.home of
                        Built home ->
                            ( model, reply (ShareOpened { request = request, share = homeView home }) )
                                |> andThen (\m -> askSync False m)

                        LockedOut _ ->
                            -- Checking for an approval: synced again, then built.
                            ( { drive | waiting = request :: drive.waiting }, model ) |> requestSync True

                        Broken _ ->
                            ( { drive | waiting = request :: drive.waiting }, model ) |> requestSync True

                        NotBuilt ->
                            ( { drive | waiting = request :: drive.waiting }, model ) |> noCmd

                Nothing ->
                    case model.account of
                        Just _ ->
                            ( model, reply (ShareFailed { request = request, title = "Still opening your drive", detail = "Try again in a moment." }) )

                        Nothing ->
                            ( model, reply (ShareFailed { request = request, title = "Not signed in", detail = "Sign in to see your drive." }) )

        UnlockHome { request, how } ->
            case model.drive of
                Just drive ->
                    let
                        records =
                            Dict.get (Home.homeSpace drive.did) drive.kept |> Maybe.map .records |> Maybe.withDefault []

                        action =
                            case how of
                                Protocol.RequestApproval ->
                                    Home.RequestApproval

                                Protocol.ConfirmApproval sender ->
                                    Home.ConfirmApproval sender

                                Protocol.UseRecoveryKey key ->
                                    Home.UseRecoveryKey key
                    in
                    attempt (Acted drive.did)
                        (Home.act drive.did records action)
                        { model | drive = Just { drive | waiting = request :: drive.waiting } }

                Nothing ->
                    ( model, reply (ShareFailed { request = request, title = "Not signed in", detail = "Sign in to see your drive." }) )

        Restore ->
            attempt (Account model.generation) (Auth.restore {} |> withHandle) model

        SignIn { input, returnTo, spaces } ->
            let
                -- Signing in again for the Spaces folder: it's switched on first, so it's on
                -- once back, if the session then reads every space (`readsSpaces`).
                switchedOn =
                    case model.drive of
                        Just drive ->
                            if spaces && drive.stored then
                                Store.put { key = spacesOnKey, value = Encode.bool True }
                                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())

                            else
                                ConcurrentTask.succeed ()

                        Nothing ->
                            ConcurrentTask.succeed ()
            in
            attempt SignInStarted
                (switchedOn
                    |> ConcurrentTask.andThen (\_ -> Auth.signIn { input = input, returnTo = returnTo, spaces = spaces })
                    |> ConcurrentTask.map .url
                )
                model

        CompleteSignIn { params } ->
            attempt (SignInDone model.generation)
                (Auth.callback { params = params }
                    |> ConcurrentTask.andThen
                        (\result ->
                            withHandle (ConcurrentTask.succeed (Just result.account))
                                |> ConcurrentTask.map
                                    (\account ->
                                        { account =
                                            Maybe.withDefault
                                                { did = result.account.did
                                                , handle = Nothing
                                                , readsSpaces = readsSpaces result.account.scope
                                                , canUpload = Upload.grantsUpload result.account.scope
                                                }
                                                account
                                        , returnTo = result.returnTo
                                        }
                                    )
                        )
                )
                model

        SignOut ->
            attempt SignOutDone
                (resetTransfers model |> ConcurrentTask.andThen (\_ -> Auth.signOut {}))
                (forgetAccount model)

        SyncNow { force } ->
            askSync force model

        CancelUpload { id } ->
            cancelUpload id model

        ClearUploads ->
            let
                u =
                    model.uploads

                finished item =
                    item.state /= Protocol.Queued && item.state /= Protocol.Sending && item.state /= Protocol.Committing

                items =
                    Dict.filter (\_ item -> not (finished item)) u.items
            in
            reportUploads { model | uploads = { u | items = items, order = List.filter (\id -> Dict.member id items) u.order } }

        ShowSpaces request ->
            let
                on =
                    request.on && model.readsSpaces
            in
            case model.drive of
                Just drive ->
                    let
                        updated =
                            { drive
                                | spacesOn = on
                                , spaces =
                                    if on then
                                        drive.spaces

                                    else
                                        Nothing
                                , spaceSessions = Dict.empty
                            }
                    in
                    build updated model
                        |> andAlso (reply (SpacesShown { on = on }))
                        |> andThen
                            (attempt Done
                                ((if drive.stored then
                                    Store.put { key = spacesOnKey, value = Encode.bool on }
                                        |> ConcurrentTask.andThen
                                            (\_ ->
                                                if on then
                                                    ConcurrentTask.succeed ()

                                                else
                                                    Store.put { key = spacesKey, value = Encode.null }
                                            )
                                        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())
                                        |> ConcurrentTask.andThen (\_ -> Store.announce { event = Encode.object [ ( "type", Encode.string "changed" ) ] })

                                  else
                                    ConcurrentTask.succeed ()
                                 )
                                    -- Read now: here, or by the tab that syncs (once it's heard).
                                    |> ConcurrentTask.andThen
                                        (\_ ->
                                            if on && not (syncs model drive) then
                                                Store.wantSync { account = drive.did }

                                            else
                                                ConcurrentTask.succeed ()
                                        )
                                )
                            )
                        |> andThen
                            (if on && syncs model drive then
                                \m -> ( m, Task.perform (SyncAt True) Time.now )

                             else
                                \m -> ( m, Cmd.none )
                            )

                Nothing ->
                    ( model, Cmd.none )

        KeepOffline { id, on } ->
            case model.drive of
                Just drive ->
                    attempt (Pinned (login drive model))
                        (Store.setPin { id = id, on = on } |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ()))
                        { model
                            | drive =
                                Just
                                    { drive
                                        | pins =
                                            if on then
                                                Set.insert id drive.pins

                                            else
                                                Set.remove id drive.pins
                                        , offlineWork = invalidate drive.offlineWork
                                        , fetchProblem = Nothing
                                        , failedFetches = Set.empty
                                    }
                        }

                Nothing ->
                    ( model, Cmd.none )

        Search { request, query, limit } ->
            -- From the full-text index where there is one (the drive's names, kept by the tab
            -- that syncs); otherwise, or if it has nothing (not indexed yet), from the tree here.
            case model.drive |> Maybe.andThen (\d -> homeOf d |> Maybe.map (Tuple.pair d)) of
                Just ( drive, _ ) ->
                    if drive.stored then
                        attempt (Searched request limit query) (Store.search { query = query, limit = limit }) model

                    else
                        ( model, searchHere request limit query model )

                Nothing ->
                    ( model, reply (Found { request = request, ids = [], indexed = False }) )

        ReleaseFile url ->
            attempt Done (Files.release { url = url }) model

        PrepareFile { request, file, from } ->
            let
                prepare target repo node =
                    target
                        |> ConcurrentTask.andThen
                            (\t ->
                                case Maybe.map (\session -> Download.plan model.generation { session = session, repo = repo } node) t of
                                    Nothing ->
                                        ConcurrentTask.succeed ( Nothing, Err "Its owner's server isn't known here yet: open it once you're online." )

                                    Just (Err why) ->
                                        ConcurrentTask.succeed ( Nothing, Err why )

                                    Just (Ok plan) ->
                                        Files.register plan |> ConcurrentTask.map (\r -> ( Nothing, Ok r ))
                            )
            in
            case from of
                Protocol.FromLink ->
                    case model.share |> Maybe.andThen (\share -> Tree.get file share.tree |> Maybe.map (Tuple.pair share)) of
                        Just ( share, node ) ->
                            attempt (Prepared { generation = model.generation, request = request, file = file })
                                (prepare (ConcurrentTask.succeed (Just share.session)) share.owner.did node)
                                model

                        Nothing ->
                            ( model, reply (FileFailed { request = request, file = file, message = "That file isn't here." }) )

                Protocol.FromHome ->
                    case model.drive |> Maybe.andThen (\d -> homeOf d |> Maybe.map (Tuple.pair d)) of
                        Just ( drive, home ) ->
                            case ( Tree.get file home.tree, Dict.get file home.spaceFiles ) of
                                ( Just node, Just (Spaces.Record json) ) ->
                                    attempt (PreparedSpaceFile { generation = model.generation, request = request, file = file })
                                        (Files.register
                                            { generation = model.generation
                                            , session = ""
                                            , repo = ""
                                            , name = node.name
                                            , mimeType = Mime.fromName node.name
                                            , size = Maybe.withDefault 0 node.size
                                            , chunks = []
                                            , sha256 = Nothing
                                            , text = Just json
                                            }
                                            |> ConcurrentTask.map (\r -> ( [], Ok r ))
                                        )
                                        model

                                ( Just node, Just (Spaces.Blob { space, repo }) ) ->
                                    attempt (PreparedSpaceFile { generation = model.generation, request = request, file = file })
                                        (spaceReader drive space repo
                                            |> ConcurrentTask.andThen
                                                (\reader ->
                                                    case reader of
                                                        Nothing ->
                                                            ConcurrentTask.succeed ( [], Err "Its owner's server isn't known here yet: open it once you're online." )

                                                        Just ( session, sessions ) ->
                                                            case Download.plan model.generation { session = session, repo = repo } node of
                                                                Ok plan ->
                                                                    Files.register plan |> ConcurrentTask.map (\r -> ( sessions, Ok r ))

                                                                Err why ->
                                                                    ConcurrentTask.succeed ( sessions, Err why )
                                                )
                                        )
                                        model

                                ( Just node, Nothing ) ->
                                    let
                                        source =
                                            Home.source home file
                                    in
                                    attempt (Prepared { generation = model.generation, request = request, file = file })
                                        (targetFor drive source.space
                                            |> ConcurrentTask.andThen
                                                (\t ->
                                                    prepare (ConcurrentTask.succeed (Maybe.map .session t)) source.repo node
                                                        |> ConcurrentTask.map (Tuple.mapFirst (\_ -> t))
                                                )
                                        )
                                        model

                                ( Nothing, _ ) ->
                                    ( model, reply (FileFailed { request = request, file = file, message = "That file isn't here." }) )

                        Nothing ->
                            ( model, reply (FileFailed { request = request, file = file, message = "That file isn't here." }) )


{-| What the services say on their own (`fromServices`).
-}
fromTheServices : Decode.Value -> Model -> ( Model, Cmd Msg )
fromTheServices value model =
    case Decode.decodeValue (Decode.field "type" Decode.string) value of
        Ok "leader" ->
            -- Another tab closed (or this is the first): this one syncs now.
            { model | leader = True, drive = Maybe.map (takeOverSync model) model.drive } |> askSync True

        Ok "syncWanted" ->
            -- Only a tab already using this login may sync on a peer's behalf.
            case Decode.decodeValue (Decode.field "account" Decode.string) value of
                Ok did ->
                    if model.account == Just did && Maybe.map .did model.drive == Just did then
                        askSync True model

                    else
                        ( model, Cmd.none )

                Err _ ->
                    ( model, Cmd.none )

        Ok "online" ->
            askSync True model

        Ok "chosen" ->
            case Decode.decodeValue chosenDecoder value of
                Ok ( folder, files ) ->
                    uploadChosen folder files model

                Err _ ->
                    ( model, Cmd.none )

        Ok "uploading" ->
            case Decode.decodeValue uploadProgress value of
                Ok ( file, done, state ) ->
                    let
                        u =
                            model.uploads
                    in
                    case Dict.get file u.items of
                        Just item ->
                            if item.state == Protocol.Sending || item.state == Protocol.Committing then
                                reportUploads { model | uploads = { u | items = Dict.insert file { item | done = done, state = state } u.items } }

                            else
                                ( model, Cmd.none )

                        Nothing ->
                            ( model, Cmd.none )

                Err _ ->
                    ( model, Cmd.none )

        Ok "reading" ->
            -- How far reading a whole repo has got: told the page while it waits for your drive
            -- the first time.
            case ( model.drive, Decode.decodeValue readingDecoder value ) of
                ( Just drive, Ok ( space, progress ) ) ->
                    if drive.home == NotBuilt && space == Home.homeSpace drive.did then
                        ( model, reply (Protocol.Reading progress) )

                    else
                        ( model, Cmd.none )

                _ ->
                    ( model, Cmd.none )

        Ok "cacheChanged" ->
            case model.drive of
                Just drive ->
                    case drive.offlineWork of
                        Fetching rest _ ->
                            -- Newly cached chunks change availability, but the remaining
                            -- files are still wanted. Check once after the batch.
                            ( { drive | offlineWork = Fetching rest Recheck }, model ) |> noCmd

                        _ ->
                            refreshOffline ( drive, model ) |> settle

                Nothing ->
                    ( model, Cmd.none )

        Ok "event" ->
            case Decode.decodeValue (Decode.at [ "event", "type" ] Decode.string) value of
                Ok "changed" ->
                    reload model

                Ok "pins" ->
                    reload model

                Ok "signedOut" ->
                    -- In another tab: so here too.
                    attempt SignOutDone (resetTransfers model) (forgetAccount model)

                Ok "status" ->
                    case ( model.drive, Decode.decodeValue (Decode.field "event" statusDecoder) value ) of
                        ( Just drive, Ok status ) ->
                            let
                                s =
                                    drive.sync

                                withStatus =
                                    { drive | sync = { s | running = status.syncing, syncedAt = status.syncedAt, unreachable = status.unreachable } }
                            in
                            if not status.syncing && not (List.isEmpty drive.waiting) then
                                -- The page is waiting on a sync this tab asked for.
                                reload { model | drive = Just withStatus }
                                    |> andAlso (reply (Syncing status))

                            else
                                ( { model | drive = Just withStatus }, reply (Syncing status) )

                        _ ->
                            ( model, Cmd.none )

                _ ->
                    ( model, Cmd.none )

        _ ->
            ( model, Cmd.none )



-- UPLOADS


{-| Files the person chose, from the page (src/ts/main.ts, through the upload service, which
holds them): the folder they were dropped on or chosen for (its ID in the drive; `""`, the top),
and each file.
-}
chosenDecoder : Decode.Decoder ( Maybe String, List Upload.Chosen )
chosenDecoder =
    Decode.map2 Tuple.pair
        (Decode.field "folder" Decode.string
            |> Decode.map
                (\f ->
                    if f == "" then
                        Nothing

                    else
                        Just f
                )
        )
        (Decode.field "files"
            (Decode.list
                (Decode.map4 Upload.Chosen
                    (Decode.field "id" Decode.string)
                    (Decode.field "path" Decode.string)
                    (Decode.field "size" Decode.int)
                    (Decode.field "modified" Decode.float |> Decode.map round)
                )
            )
        )


{-| Starts uploading what was chosen: where it goes, and what's written there (`Drive.Upload`),
or why it can't be.
-}
uploadChosen : Maybe String -> List Upload.Chosen -> Model -> ( Model, Cmd Msg )
uploadChosen folder files model =
    let
        nameOf path =
            String.split "/" path |> List.reverse |> List.head |> Maybe.withDefault path

        item state name where_ chosen =
            { id = chosen.id, name = name, folder = where_, size = chosen.size, done = 0, state = state }

        reject why =
            addItems (List.map (\c -> item (Protocol.UploadFailed why) (nameOf c.path) "" c) files) model
                |> releaseFiles (List.map .id files)
                |> andThen reportUploads
    in
    case ( model.canUpload, model.drive |> Maybe.andThen (\d -> homeOf d |> Maybe.map (Tuple.pair d)) ) of
        ( False, _ ) ->
            reject "This browser wasn't allowed to upload when you signed in. Sign in again to upload."

        ( True, Nothing ) ->
            reject "Your drive isn't open."

        ( True, Just ( drive, home ) ) ->
            case Upload.target home folder of
                Err why ->
                    reject why

                Ok into ->
                    let
                        planned =
                            Upload.plan home.tree into files

                        folderName parent =
                            case parent of
                                Upload.Existing Nothing ->
                                    "My drive"

                                Upload.Existing (Just id) ->
                                    Tree.get id home.tree |> Maybe.map .name |> Maybe.withDefault ""

                                Upload.Planned path ->
                                    planned.folders |> List.filter (\f -> f.path == path) |> List.head |> Maybe.map .name |> Maybe.withDefault (nameOf path)

                        u =
                            model.uploads

                        batch =
                            u.next

                        records =
                            Dict.get into.space drive.kept |> Maybe.map .records |> Maybe.withDefault []

                        ready =
                            Upload.prepare into records
                                |> ConcurrentTask.andThen
                                    (\handle ->
                                        Upload.makeFolders into handle planned.folders
                                            |> ConcurrentTask.map (Tuple.pair handle)
                                            |> ConcurrentTask.onError (\problem -> Service.Upload.finish { upload = handle } |> ConcurrentTask.andThen (\_ -> ConcurrentTask.fail problem))
                                    )

                        withBatch =
                            { model
                                | uploads =
                                    { u
                                        | next = batch + 1
                                        , batches =
                                            if List.isEmpty planned.files then
                                                u.batches

                                            else
                                                Dict.insert batch (Queue.start into planned.files) u.batches
                                    }
                            }
                    in
                    addItems
                        (List.map (\f -> item Protocol.Queued f.name (folderName f.parent) f.chosen) planned.files
                            ++ List.map (\( c, why ) -> item (Protocol.UploadFailed why) (nameOf c.path) (folderName (Upload.Existing folder)) c) planned.refused
                        )
                        withBatch
                        |> releaseFiles (List.map Tuple.first planned.refused ++ planned.skipped |> List.map .id)
                        |> andThen
                            (if List.isEmpty planned.files then
                                \m -> ( m, Cmd.none )

                             else
                                attempt (UploadReady batch) ready
                            )
                        |> andThen reportUploads


addItems : List Protocol.UploadItem -> Model -> Model
addItems items model =
    let
        u =
            model.uploads
    in
    { model
        | uploads =
            { u
                | items = List.foldl (\i acc -> Dict.insert i.id i acc) u.items items
                , order = u.order ++ List.map .id items
            }
    }


{-| A batch's folders are made, and the upload service is ready: its files start.
-}
uploadReady : Int -> ConcurrentTask.Response Upload.Problem ( String, Dict String String ) -> Model -> ( Model, Cmd Msg )
uploadReady batch response model =
    let
        u =
            model.uploads
    in
    case ( Queue.fail batch u.batches, response ) of
        ( _, ConcurrentTask.Success ( handle, made ) ) ->
            applyQueue (Queue.ready batch handle made u.batches) model
                |> andThen pump

        ( Just b, ConcurrentTask.Error problem ) ->
            failBatch b (Upload.problemText problem) model

        ( Just b, ConcurrentTask.UnexpectedError error ) ->
            failBatch b (unexpected error) model

        ( Nothing, _ ) ->
            ( model, Cmd.none )


failBatch : ( List String, Dict Int Batch ) -> String -> Model -> ( Model, Cmd Msg )
failBatch ( ids, remaining ) why model =
    let
        u =
            model.uploads
    in
    ( { model
        | uploads =
            { u
                | batches = remaining
                , items = List.foldl (\id -> Dict.update id (Maybe.map (\i -> { i | state = Protocol.UploadFailed why }))) u.items ids
            }
      }
    , Cmd.none
    )
        |> andThen (releaseFiles ids)
        |> andThen reportUploads


{-| Starts files waiting, oldest batch first, while fewer than `filesAtOnce` are being stored.
-}
pump : Model -> ( Model, Cmd Msg )
pump model =
    let
        u =
            model.uploads
    in
    case Queue.take filesAtOnce u.batches of
        Just job ->
            attempt (FileUploaded job.batch job.file.chosen.id)
                (Upload.storeFile job.target job.handle job.made job.file)
                { model
                    | uploads =
                        { u
                            | batches = job.remaining
                            , items = Dict.update job.file.chosen.id (Maybe.map (\i -> { i | state = Protocol.Sending })) u.items
                        }
                }
                |> andThen pump

        Nothing ->
            reportUploads model


{-| A file stored and written, or why not. Written, the drive is synced to show it.
-}
fileUploaded : Int -> String -> ConcurrentTask.Response Upload.Problem String -> Model -> ( Model, Cmd Msg )
fileUploaded batch file response model =
    let
        u =
            model.uploads

        state =
            case response of
                ConcurrentTask.Success _ ->
                    Protocol.Uploaded

                ConcurrentTask.Error (Upload.NotStored Service.Upload.Cancelled) ->
                    Protocol.UploadCancelled

                ConcurrentTask.Error problem ->
                    Protocol.UploadFailed (Upload.problemText problem)

                ConcurrentTask.UnexpectedError error ->
                    Protocol.UploadFailed (unexpected error)

        items =
            Dict.update file
                (Maybe.map
                    (\i ->
                        { i
                            | state = state
                            , done =
                                if state == Protocol.Uploaded then
                                    i.size

                                else
                                    i.done
                        }
                    )
                )
                u.items
    in
    case Queue.complete batch file u.batches of
        Just transition ->
            applyQueue transition { model | uploads = { u | items = items } }
                |> andThen (releaseFiles [ file ])
                |> andThen
                    (if state == Protocol.Uploaded then
                        askSync True

                     else
                        \m -> ( m, Cmd.none )
                    )
                |> andThen pump

        Nothing ->
            ( model, Cmd.none )


{-| Stops a file: one waiting is taken off its batch; one being stored, stopped (its batch hears
when it has).
-}
cancelUpload : String -> Model -> ( Model, Cmd Msg )
cancelUpload id model =
    let
        u =
            model.uploads
    in
    case Dict.get id u.items |> Maybe.map .state of
        Just Protocol.Queued ->
            let
                items =
                    Dict.update id (Maybe.map (\i -> { i | state = Protocol.UploadCancelled })) u.items
            in
            applyQueue (Queue.cancel id u.batches) { model | uploads = { u | items = items } }
                |> andThen (releaseFiles [ id ])
                |> andThen reportUploads

        Just Protocol.Sending ->
            attempt Done (Service.Upload.cancel { file = id }) model

        _ ->
            ( model, Cmd.none )


{-| The upload service lets go of files done with.
-}
releaseFiles : List String -> Model -> ( Model, Cmd Msg )
releaseFiles ids model =
    if List.isEmpty ids then
        ( model, Cmd.none )

    else
        attempt Done (Service.Upload.release { files = ids }) model


applyQueue : ( Dict Int Batch, List String ) -> Model -> ( Model, Cmd Msg )
applyQueue ( active, handles ) model =
    let
        u =
            model.uploads
    in
    handles
        |> List.foldl
            (\handle -> andThen (attempt Done (Service.Upload.finish { upload = handle })))
            ( { model | uploads = { u | batches = active } }, Cmd.none )


resetTransfers : Model -> ConcurrentTask Never ()
resetTransfers model =
    Files.reset { generation = model.generation + 1 }
        |> ConcurrentTask.andThen (\_ -> Service.Upload.reset {})


forgetAccount : Model -> Model
forgetAccount model =
    -- Drop unfinished continuations before starting the sign-out tasks. For
    -- example, an old quota lookup must not configure a later login's cache.
    -- The generation also guards completions already on their way to update.
    { model
        | generation = model.generation + 1
        , tasks = ConcurrentTask.cancelAll model.tasks
        , account = Nothing
        , drive = Nothing
        , share = Nothing
        , opening = Nothing
        , leader = False
        , readsSpaces = False
        , canUpload = False
        , uploads = { noUploads | next = model.uploads.next }
    }


uploadProgress : Decode.Decoder ( String, Int, Protocol.UploadState )
uploadProgress =
    Decode.map3
        (\file done committing ->
            ( file
            , done
            , if committing then
                Protocol.Committing

              else
                Protocol.Sending
            )
        )
        (Decode.field "file" Decode.string)
        (Decode.field "done" Decode.int)
        (Decode.oneOf [ Decode.field "committing" Decode.bool, Decode.succeed False ])


reportUploads : Model -> ( Model, Cmd Msg )
reportUploads model =
    ( model, reply (Protocol.Uploads (List.filterMap (\id -> Dict.get id model.uploads.items) model.uploads.order)) )



-- THE DRIVE


signedIn : Protocol.Account -> Maybe String -> Model -> ( Model, Cmd Msg )
signedIn account returnTo model =
    let
        replied =
            reply (SignedIn { account = account, returnTo = returnTo })
    in
    (case model.drive of
        Just drive ->
            if drive.did == account.did then
                ( { model | account = Just account.did, readsSpaces = account.readsSpaces, canUpload = account.canUpload }, replied )

            else
                load account.did { model | account = Just account.did, readsSpaces = account.readsSpaces, canUpload = account.canUpload } |> andAlso replied

        Nothing ->
            load account.did { model | account = Just account.did, readsSpaces = account.readsSpaces, canUpload = account.canUpload } |> andAlso replied
    )
        |> andThen (attempt (ProfileLoaded account.did) (profileOf account.did))


{-| How the account shows itself: its profile, from its PDS.
-}
profileOf : String -> ConcurrentTask Identity.Error Identity.ProfileResult
profileOf did =
    Sync.resolve did
        |> ConcurrentTask.andThen (\identity -> Identity.profile { did = did, pds = identity.pds })


{-| Opens what's kept of `did`'s drive: the database (made the account's), every space in it,
what's kept offline, and who `did` is.
-}
load : String -> Model -> ( Model, Cmd Msg )
load did model =
    attempt (DriveLoaded did)
        (Store.open { account = did }
            |> ConcurrentTask.map (\_ -> True)
            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed False)
            |> ConcurrentTask.andThen
                (\stored ->
                    ConcurrentTask.map4 (Loaded stored)
                        (Store.role {} |> ConcurrentTask.map .leader)
                        (if stored then
                            Store.spaces {} |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed [])

                         else
                            ConcurrentTask.succeed []
                        )
                        (if stored then
                            Store.pins {} |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed [])

                         else
                            ConcurrentTask.succeed []
                        )
                        (Sync.resolve did |> ConcurrentTask.map Just |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing))
                        |> ConcurrentTask.andThen (\loaded -> keptSpaces stored |> ConcurrentTask.map loaded)
                )
        )
        { model | drive = Just (newDrive did) }


{-| The Spaces folder's setting and what's in it, as kept (off, without a database).
-}
keptSpaces : Bool -> ConcurrentTask x KeptSpaces
keptSpaces stored =
    if stored then
        ConcurrentTask.map2 KeptSpaces
            (Store.get { key = spacesOnKey }
                |> ConcurrentTask.map (Maybe.andThen (Decode.decodeValue Decode.bool >> Result.toMaybe) >> Maybe.withDefault False)
                |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed False)
            )
            (Store.get { key = spacesKey }
                |> ConcurrentTask.map (Maybe.andThen (Decode.decodeValue Spaces.decoder >> Result.toMaybe))
                |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
            )

    else
        ConcurrentTask.succeed { on = False, snapshot = Nothing }


spacesOnKey : String
spacesOnKey =
    "spaces:on"


spacesKey : String
spacesKey =
    "spaces:snapshot"


{-| Reads the Spaces folder again (in the tab that syncs, while it's on): at most every minute,
unless `force`d, or it was never read.
-}
readSpaces : Bool -> Int -> Model -> ( Model, Cmd Msg )
readSpaces force now model =
    case model.drive of
        Just drive ->
            let
                due =
                    case drive.spaces of
                        Just snapshot ->
                            force || now - snapshot.readAt >= 60000

                        Nothing ->
                            True
            in
            if drive.spacesOn && not drive.readingSpaces && due && syncs model drive then
                attempt (SpacesRead drive.did)
                    (Spaces.update { did = drive.did } drive.spaceSessions drive.spaces)
                    { model | drive = Just { drive | readingSpaces = True } }

            else
                ( model, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


{-| Keeps what the Spaces folder holds, and tells the other tabs if it changed.
-}
keepSpaces : Drive -> Bool -> Model -> ( Model, Cmd Msg )
keepSpaces drive changed model =
    case ( drive.stored, drive.spaces ) of
        ( True, Just snapshot ) ->
            attempt Done
                (Store.put { key = spacesKey, value = Spaces.encode snapshot }
                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())
                    |> ConcurrentTask.andThen
                        (\_ ->
                            if changed then
                                Store.announce { event = Encode.object [ ( "type", Encode.string "changed" ) ] }

                            else
                                ConcurrentTask.succeed ()
                        )
                )
                model

        _ ->
            ( model, Cmd.none )


{-| What the Spaces folder shows changes when this does: each repo's revision, and each space's
problem, the handles and titles.
-}
spacesFingerprint : Spaces.Snapshot -> List String
spacesFingerprint snapshot =
    Maybe.withDefault "" snapshot.problem
        :: (Dict.toList snapshot.handles |> List.map (\( k, v ) -> k ++ "=" ++ v))
        ++ (Dict.toList snapshot.titles |> List.map (\( k, v ) -> k ++ ":" ++ v))
        ++ (Dict.values snapshot.spaces
                |> List.concatMap
                    (\space ->
                        (space.uri ++ "!" ++ Maybe.withDefault "" space.problem)
                            :: (Dict.values space.repos |> List.map (\k -> space.uri ++ " " ++ k.repo ++ " " ++ k.rev))
                    )
           )


{-| A session reading `repo`'s blobs in a space of the Spaces folder, and the sessions made for it
(to keep): your own through your PDS; anyone else's at their own PDS, with a credential from the
space's host.
-}
spaceReader : Drive -> String -> String -> ConcurrentTask x (Maybe ( String, List ( String, String ) ))
spaceReader drive space repo =
    let
        key =
            space ++ " " ++ repo
    in
    case Dict.get key drive.spaceSessions of
        Just session ->
            ConcurrentTask.succeed (Just ( session, [] ))

        Nothing ->
            (if repo == drive.did then
                Space.openOwn { space = space }
                    |> ConcurrentTask.map (\own -> ( own.session, [ ( key, own.session ) ] ))
                    |> ConcurrentTask.mapError (\_ -> ())

             else
                (case Dict.get space drive.spaceSessions of
                    Just base ->
                        ConcurrentTask.succeed ( base, [] )

                    Nothing ->
                        Sync.resolve (Home.ownerOf space)
                            |> ConcurrentTask.mapError (\_ -> ())
                            |> ConcurrentTask.andThen (\them -> Space.prepare { space = space, pds = them.pds, delegated = True })
                            |> ConcurrentTask.map (\prepared -> ( prepared.session, [ ( space, prepared.session ) ] ))
                )
                    |> ConcurrentTask.andThen
                        (\( base, made ) ->
                            Sync.resolve repo
                                |> ConcurrentTask.mapError (\_ -> ())
                                |> ConcurrentTask.andThen (\them -> Space.via { session = base, pds = them.pds })
                                |> ConcurrentTask.map (\via -> ( via.session, ( key, via.session ) :: made ))
                        )
            )
                |> ConcurrentTask.map Just
                |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)


{-| Reads again what the tab that syncs kept (it said something changed).
-}
reload : Model -> ( Model, Cmd Msg )
reload model =
    case model.drive of
        Just drive ->
            if drive.stored then
                attempt (Reloaded drive.did)
                    (ConcurrentTask.map3 (\kept pins spaces -> { kept = kept, pins = pins, spaces = spaces })
                        (Store.spaces {} |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed (Dict.values drive.kept)))
                        (Store.pins {} |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed (Set.toList drive.pins)))
                        (keptSpaces True)
                    )
                    model

            else
                ( model, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


{-| Builds the drive from what's kept (once at a time: a change meanwhile builds it again after).
-}
build : Drive -> Model -> ( Model, Cmd Msg )
build drive model =
    if not (Dict.member (Home.homeSpace drive.did) drive.kept) then
        -- Nothing kept yet: built once the first sync brings it, unless that couldn't reach the
        -- server.
        case ( drive.sync.unreachable, drive.waiting ) of
            ( Just why, _ :: _ ) ->
                broken { title = "Couldn't reach your drive", detail = why } drive model

            _ ->
                ( { model | drive = Just drive }, Cmd.none )

    else if drive.building then
        ( { model | drive = Just { drive | rebuild = True } }, Cmd.none )

    else
        attempt (HomeBuilt drive.did)
            (Home.build
                { did = drive.did
                , me = drive.me
                , kept = drive.kept
                , held = drive.held
                , spaces =
                    if drive.spacesOn then
                        drive.spaces

                    else
                        Nothing
                }
            )
            { model | drive = Just { drive | building = True, rebuild = False } }


built : ConcurrentTask.Response Home.Problem Home -> Drive -> Model -> ( Model, Cmd Msg )
built response drive model =
    if drive.rebuild then
        build drive model

    else
        case response of
            ConcurrentTask.Success home ->
                let
                    view =
                        homeView home

                    answers =
                        if List.isEmpty drive.waiting then
                            [ reply (HomeChanged { share = view }) ]

                        else
                            List.map (\request -> reply (ShareOpened { request = request, share = view })) drive.waiting

                    -- Shares waiting for you: asked for once, online.
                    ( withPending, pendingCmd ) =
                        if drive.askedPending || drive.sync.unreachable /= Nothing then
                            ( model, Cmd.none )

                        else
                            attempt (PendingFound model.generation)
                                (Inbox.pending
                                    { did = drive.did
                                    , pds = home.pds
                                    , skip = Home.mountedSpaces home ++ home.declined
                                    }
                                )
                                model
                in
                ( ( { drive
                        | home = Built home
                        , waiting = []
                        , unlockProblem = Nothing
                        , askedPending = drive.askedPending || drive.sync.unreachable == Nothing
                    }
                  , withPending
                  )
                , Cmd.batch (pendingCmd :: answers)
                )
                    |> step forgetUnmounted
                    |> step refreshOffline
                    |> settle
                    -- Shown: now what was synced is saved, and its names indexed.
                    |> andThen saveSynced
                    |> andThen (indexNames home)
                    -- Mounts it shows now that weren't synced yet (it was locked, say).
                    |> andThen syncAgain

            ConcurrentTask.Error (Home.Locked locked) ->
                let
                    shown =
                        { locked | problem = orElse locked.problem drive.unlockProblem }
                in
                ( { model | drive = Just { drive | home = LockedOut shown, waiting = [], unlockProblem = Nothing } }
                , Cmd.batch (List.map (\request -> reply (HomeLocked { request = request, locked = shown })) drive.waiting)
                )
                    |> andThen saveSynced

            ConcurrentTask.Error problem ->
                broken (Home.describe problem) drive model

            ConcurrentTask.UnexpectedError error ->
                broken { title = "Something went wrong opening your drive", detail = unexpected error } drive model


broken : { title : String, detail : String } -> Drive -> Model -> ( Model, Cmd Msg )
broken { title, detail } drive model =
    ( { model | drive = Just { drive | home = Broken { title = title, detail = detail }, waiting = [] } }
    , Cmd.batch (List.map (\request -> reply (ShareFailed { request = request, title = title, detail = detail })) drive.waiting)
    )
        |> andThen saveSynced


{-| Saves what syncs took in (`Drive.Sync.save`), unless a build is under way: then once it's
done, so the page isn't kept waiting (saving a whole repo of 50,000 records takes seconds, and
holds this worker while it does). A space forgotten meanwhile isn't saved again. The other tabs
hear that it changed once it's saved, so what they read again is new.
-}
saveSynced : Model -> ( Model, Cmd Msg )
saveSynced model =
    case model.drive of
        Just drive ->
            if drive.building || (List.isEmpty drive.unsaved && not drive.unannounced) then
                ( model, Cmd.none )

            else
                attempt (Saved drive.did drive.unannounced)
                    (drive.unsaved
                        |> List.filter (\w -> Dict.member w.space drive.kept)
                        |> List.map Sync.save
                        |> ConcurrentTask.sequence
                        |> ConcurrentTask.map (\_ -> ())
                    )
                    { model | drive = Just { drive | unsaved = [], unannounced = False } }

        Nothing ->
            ( model, Cmd.none )


homeOf : Drive -> Maybe Home
homeOf drive =
    case drive.home of
        Built home ->
            Just home

        _ ->
            Nothing


homeView : Home -> Protocol.ShareView
homeView home =
    { ownerDid = home.did
    , ownerHandle = home.handle
    , name = "My drive"
    , encrypted = home.encrypted
    , isFile = False
    , tree = home.tree
    , held = home.held
    , partial = home.partial
    , owners = Dict.map (\_ source -> source.repo) home.mounts
    }


{-| Spaces kept that the drive no longer mounts (unmounted, or a share left) are forgotten.
-}
forgetUnmounted : ( Drive, Model ) -> ( ( Drive, Model ), Cmd Msg )
forgetUnmounted ( drive, model ) =
    case ( homeOf drive, syncs model drive ) of
        ( Just home, True ) ->
            let
                wanted =
                    Set.fromList (Home.homeSpace drive.did :: Home.mountedSpaces home)

                gone =
                    Dict.keys drive.kept |> List.filter (\s -> not (Set.member s wanted))
            in
            if List.isEmpty gone then
                ( ( drive, model ), Cmd.none )

            else
                let
                    ( afterModel, cmd ) =
                        attempt Done
                            (gone
                                |> List.map (\s -> Store.forgetSpace { space = s } |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ()))
                                |> ConcurrentTask.batch
                                |> ConcurrentTask.map (\_ -> ())
                            )
                            model
                in
                ( ( { drive | kept = Dict.filter (\s _ -> Set.member s wanted) drive.kept, held = Dict.filter (\s _ -> Set.member s wanted) drive.held }, afterModel ), cmd )

        _ ->
            ( ( drive, model ), Cmd.none )


{-| The names of everything in the drive, for search (only the tab that owns the database).
-}
indexNames : Home -> Model -> ( Model, Cmd Msg )
indexNames home model =
    case model.drive of
        Just drive ->
            if model.leader && drive.stored then
                attempt Done
                    (Store.indexNames
                        { space = Home.homeSpace drive.did
                        , names = Dict.values home.tree.nodes |> List.map (\n -> { id = n.id, name = n.name })
                        }
                        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())
                    )
                    model

            else
                ( model, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


{-| Searches the drive's tree here, as the index would (`Drive.Search.byName`).
-}
searchHere : Int -> Int -> String -> Model -> Cmd Msg
searchHere request limit query model =
    let
        ids =
            case model.drive |> Maybe.andThen homeOf of
                Just home ->
                    Search.byName query (Dict.values home.tree.nodes) |> List.take limit

                Nothing ->
                    []
    in
    reply (Found { request = request, ids = ids, indexed = False })



-- SYNCING


{-| Whether this tab syncs: it was elected for this login, or there's none to share.
-}
syncs : Model -> Drive -> Bool
syncs model drive =
    model.leader || (drive.loaded && not drive.stored)


{-| Syncing, taken over from a tab that closed: a sync it said it was running ended with it, and
would otherwise be waited on forever, every sync here held behind it. One this tab runs itself
(with no database to share) is still its own.
-}
takeOverSync : Model -> Drive -> Drive
takeOverSync model drive =
    if syncs model drive then
        drive

    else
        let
            s =
                drive.sync
        in
        { drive | sync = { s | running = False } }


{-| Asks for a sync: this tab's, if it syncs (`force`: even if one just ran); otherwise the tab
that does.
-}
askSync : Bool -> Model -> ( Model, Cmd Msg )
askSync force model =
    case model.drive of
        Just drive ->
            if not drive.loaded then
                ( model, Cmd.none )

            else if syncs model drive then
                ( model, Task.perform (SyncAt force) Time.now )

            else
                attempt Done (Store.wantSync { account = drive.did }) model

        Nothing ->
            ( model, Cmd.none )


requestSync : Bool -> ( Drive, Model ) -> ( Model, Cmd Msg )
requestSync force ( drive, model ) =
    askSync force { model | drive = Just drive }


{-| Polls at most every 15 seconds, unless forced (asked for: the page opened the drive, the
network came back, another tab asked).
-}
startSync : Bool -> Int -> Drive -> Model -> ( Model, Cmd Msg )
startSync force now drive model =
    let
        s =
            drive.sync
    in
    if s.running then
        ( { model | drive = Just { drive | sync = { s | again = True } } }, Cmd.none )

    else if not force && now - s.startedAt < 15000 then
        ( model, Cmd.none )

    else
        let
            spaces =
                Home.homeSpace drive.did
                    :: (case drive.home of
                            Built home ->
                                Home.mountedSpaces home

                            _ ->
                                []
                       )

            running =
                { drive | sync = { s | running = True, again = False, startedAt = now } }
        in
        attempt (Synced drive.did)
            (spaces
                |> List.map
                    (\space ->
                        targetFor drive space
                            |> ConcurrentTask.andThen
                                (\target ->
                                    case target of
                                        Just t ->
                                            Sync.space t (Dict.get space drive.kept)
                                                |> ConcurrentTask.map (SpaceSynced space target)

                                        Nothing ->
                                            ConcurrentTask.succeed
                                                (SpaceSynced space Nothing (Sync.Unreachable "its owner's server isn't known: their account couldn't be looked up"))
                                )
                    )
                |> ConcurrentTask.batch
            )
            { model | drive = Just running }
            |> andAlso (reply (Syncing (syncState running.sync)))
            |> andThen (announce (statusEvent running.sync))


{-| How a space is read: as before, or made now.
-}
targetFor : Drive -> String -> ConcurrentTask x (Maybe Sync.Target)
targetFor drive space =
    case Dict.get space drive.targets of
        Just t ->
            ConcurrentTask.succeed (Just t)

        Nothing ->
            Sync.target drive.did space (Home.ownerOf space)


synced : List SpaceSynced -> Drive -> Model -> ( Model, Cmd Msg )
synced results drive model =
    let
        apply r d =
            let
                targets =
                    case r.target of
                        Just t ->
                            Dict.insert r.space t d.targets

                        Nothing ->
                            d.targets

                isHome =
                    r.space == Home.homeSpace drive.did
            in
            case r.synced of
                Sync.Fresh kept changed writes ->
                    { d
                        | targets = targets
                        , unsaved = writes :: d.unsaved
                        , kept = Dict.insert r.space kept d.kept
                        , held = Dict.remove r.space d.held
                        , changed = d.changed || changed || Dict.member r.space d.held
                        , syncedAt = Just (max kept.syncedAt (Maybe.withDefault 0 d.syncedAt))
                    }

                Sync.Held { why, forget } ->
                    { d
                        | targets = targets
                        , held = Dict.insert r.space why d.held
                        , kept =
                            if forget then
                                Dict.remove r.space d.kept

                            else
                                d.kept
                        , changed = d.changed || Dict.get r.space d.held /= Just why
                        , forgotten =
                            if forget then
                                r.space :: d.forgotten

                            else
                                d.forgotten
                    }

                Sync.Unreachable why ->
                    { d
                        | targets = targets
                        , unreachable =
                            if isHome || d.unreachable /= Nothing then
                                Just (Maybe.withDefault why d.unreachable)

                            else
                                d.unreachable
                    }

        after =
            List.foldl apply
                { targets = drive.targets
                , kept = drive.kept
                , held = drive.held
                , changed = False
                , syncedAt = Nothing
                , unreachable = Nothing
                , forgotten = []
                , unsaved = []
                }
                results

        s =
            drive.sync

        syncedNow =
            { s
                | running = False
                , syncedAt =
                    case after.syncedAt of
                        Just at ->
                            Just at

                        Nothing ->
                            s.syncedAt
                , unreachable = after.unreachable
                , synced = Set.union s.synced (Set.fromList (List.map .space results))
            }

        updated =
            { drive
                | targets = after.targets
                , kept = after.kept
                , held = after.held
                , sync = syncedNow
                , failedFetches = Set.empty
                , unsaved = drive.unsaved ++ List.reverse after.unsaved
                , unannounced = drive.unannounced || after.changed
            }

        ( afterBuild, buildCmd ) =
            if after.changed || not (List.isEmpty updated.waiting) || updated.home == NotBuilt then
                build updated model

            else
                ( { model | drive = Just updated }, Cmd.none )
    in
    ( afterBuild, Cmd.batch [ buildCmd, reply (Syncing (syncState syncedNow)) ] )
        -- Saved now, unless a build started: then once the drive is shown.
        |> andThen saveSynced
        |> andThen (announce (statusEvent syncedNow))
        |> andThen (forgottenSpaces after.forgotten)
        |> andThen syncAgain


forgottenSpaces : List String -> Model -> ( Model, Cmd Msg )
forgottenSpaces spaces model =
    if List.isEmpty spaces then
        ( model, Cmd.none )

    else
        attempt Done
            (spaces
                |> List.map (\s -> Store.forgetSpace { space = s } |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ()))
                |> ConcurrentTask.batch
                |> ConcurrentTask.map (\_ -> ())
            )
            model


{-| Syncs again if it was asked to meanwhile, or if the drive now mounts spaces that weren't
synced (a mount added, or the first sync, which only knew of the home drive).
-}
syncAgain : Model -> ( Model, Cmd Msg )
syncAgain model =
    case model.drive of
        Just drive ->
            let
                unsynced =
                    case drive.home of
                        Built home ->
                            Home.mountedSpaces home |> List.any (\s -> not (Set.member s drive.sync.synced))

                        _ ->
                            False
            in
            if syncs model drive && (drive.sync.again || (unsynced && not drive.building)) then
                ( model, Task.perform (SyncAt True) Time.now )

            else
                ( model, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


syncState : SyncState -> Protocol.SyncState
syncState s =
    { syncing = s.running, syncedAt = s.syncedAt, unreachable = s.unreachable }


statusEvent : SyncState -> Encode.Value
statusEvent s =
    Encode.object
        [ ( "type", Encode.string "status" )
        , ( "syncing", Encode.bool s.running )
        , ( "syncedAt", Maybe.map Encode.int s.syncedAt |> Maybe.withDefault Encode.null )
        , ( "unreachable", Maybe.map Encode.string s.unreachable |> Maybe.withDefault Encode.null )
        ]


readingDecoder : Decode.Decoder ( String, Protocol.Progress )
readingDecoder =
    Decode.map3 (\space items bytes -> ( space, { items = items, bytes = bytes } ))
        (Decode.field "space" Decode.string)
        (Decode.field "items" Decode.int)
        (Decode.field "bytes" Decode.int)


statusDecoder : Decode.Decoder Protocol.SyncState
statusDecoder =
    Decode.map3 Protocol.SyncState
        (Decode.field "syncing" Decode.bool)
        (Decode.field "syncedAt" (Decode.nullable Decode.int))
        (Decode.field "unreachable" (Decode.nullable Decode.string))


reportSync : ( Drive, Model ) -> ( Model, Cmd Msg )
reportSync ( drive, model ) =
    ( { model | drive = Just drive }, reply (Syncing (syncState drive.sync)) )
        |> andThen (announce (statusEvent drive.sync))


{-| Tells the other tabs' workers (fire and forget: the store service only posts it).
-}
announce : Encode.Value -> Model -> ( Model, Cmd Msg )
announce event =
    attempt Done (Store.announce { event = event })



-- OFFLINE


login : Drive -> Model -> Login
login drive model =
    { did = drive.did, generation = model.generation }


forLogin : Login -> Model -> (Drive -> ( Model, Cmd Msg )) -> ( Model, Cmd Msg )
forLogin owner model f =
    if owner.generation == model.generation then
        forDrive owner.did model f

    else
        ( model, Cmd.none )


invalidate : OfflineWork -> OfflineWork
invalidate work =
    case work of
        Idle ->
            Idle

        Checking ->
            CheckAgain

        CheckAgain ->
            CheckAgain

        Fetching _ _ ->
            Fetching [] Recheck


{-| Works out what's available offline, and (in the tab that syncs) keeps the cache to its
limits and what's kept offline, and fetches what of that is missing.
-}
refreshOffline : ( Drive, Model ) -> ( ( Drive, Model ), Cmd Msg )
refreshOffline ( drive, model ) =
    case homeOf drive of
        Just home ->
            if drive.offlineWork /= Idle then
                ( ( { drive | offlineWork = invalidate drive.offlineWork }, model ), Cmd.none )

            else
                let
                    leading =
                        syncs model drive

                    keptFiles =
                        Offline.keptFiles drive.pins home.tree

                    allCids =
                        Dict.values home.tree.nodes |> List.concatMap (.chunks >> List.map .cid) |> unique

                    task =
                        Cache.usage {}
                            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed { cached = 0, kept = 0, persisted = False, quota = Nothing, usage = Nothing })
                            |> ConcurrentTask.andThen
                                (\usage ->
                                    (if leading && drive.stored then
                                        let
                                            limits =
                                                Offline.limits usage
                                        in
                                        Cache.configure
                                            { keep = keptFiles |> List.concatMap (.chunks >> List.map .cid) |> unique
                                            , total = limits.total
                                            , recent = limits.recent
                                            }
                                            |> ConcurrentTask.map (\_ -> ())
                                            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())

                                     else
                                        ConcurrentTask.succeed ()
                                    )
                                        |> ConcurrentTask.andThen (\_ -> Cache.has { cids = allCids } |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed []))
                                        |> ConcurrentTask.andThen
                                            (\cached ->
                                                -- The totals again, after evicting.
                                                Cache.usage {}
                                                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed usage)
                                                    |> ConcurrentTask.map
                                                        (\after ->
                                                            let
                                                                cachedSet =
                                                                    Set.fromList cached
                                                            in
                                                            { usage = after
                                                            , available = Offline.available cachedSet home.tree
                                                            , missing =
                                                                keptFiles
                                                                    |> List.filter (\n -> not (List.all (\c -> Set.member c.cid cachedSet) n.chunks))
                                                                    |> List.map .id
                                                            }
                                                        )
                                            )
                                )

                    checking =
                        { drive | offlineWork = Checking }

                    ( m, cmd ) =
                        attempt (OfflineRefreshed (login drive model)) task { model | drive = Just checking }
                in
                ( ( checking, m ), cmd )

        Nothing ->
            ( ( drive, model ), Cmd.none )


offlineRefreshed : Refreshed -> Drive -> Model -> ( Model, Cmd Msg )
offlineRefreshed refreshed drive model =
    let
        withState =
            { drive
                | offline =
                    Just
                        { pinned = Set.toList drive.pins
                        , available = refreshed.available
                        , cached = refreshed.usage.cached
                        , kept = refreshed.usage.kept
                        , quota = refreshed.usage.quota
                        , persisted = refreshed.usage.persisted
                        , fetching = 0
                        , problem = drive.fetchProblem
                        }
            }

        missing =
            if syncs model drive && drive.stored then
                List.filter (\id -> not (Set.member id drive.failedFetches)) refreshed.missing

            else
                []
    in
    fetchNext missing Stop ( withState, model )


fetched : String -> ConcurrentTask.Response Never ( Maybe Sync.Target, Result Cache.Error () ) -> List String -> AfterBatch -> Drive -> Model -> ( Model, Cmd Msg )
fetched file response rest after drive model =
    case response of
        ConcurrentTask.Success ( target, result ) ->
            let
                withTarget =
                    case target of
                        Just t ->
                            { drive | targets = Dict.insert t.space t drive.targets }

                        Nothing ->
                            drive

                -- Stop this batch. A newer request must still run, without
                -- immediately retrying this file on the same failing store.
                stop problem =
                    case after of
                        Stop ->
                            reportOffline ( { withTarget | fetchProblem = problem }, model )

                        Recheck ->
                            refreshOffline
                                ( { withTarget | failedFetches = Set.insert file withTarget.failedFetches, fetchProblem = problem }, model )
                                |> settle
            in
            case result of
                Ok () ->
                    fetchNext rest after ( withTarget, model )

                Err (Cache.Network _) ->
                    stop withTarget.fetchProblem

                Err (Cache.Full _) ->
                    stop (Just "There's no more room in this browser to keep files offline. Keep less offline, or free up space on this computer.")

                Err (Cache.Failed { message }) ->
                    fetchNext rest after ( { withTarget | failedFetches = Set.insert file withTarget.failedFetches, fetchProblem = Just message }, model )

        _ ->
            fetchNext rest after ( drive, model )


{-| Fetches the next file kept offline whose chunks aren't all cached, one at a time.
-}
fetchNext : List String -> AfterBatch -> ( Drive, Model ) -> ( Model, Cmd Msg )
fetchNext queue after ( drive, model ) =
    case ( queue, homeOf drive ) of
        ( id :: rest, Just home ) ->
            case Tree.get id home.tree of
                Just node ->
                    let
                        source =
                            Home.source home id

                        fetching =
                            { drive | offlineWork = Fetching rest after }
                    in
                    attempt (Fetched (login drive model) id)
                        (targetFor drive source.space
                            |> ConcurrentTask.andThen
                                (\t ->
                                    case t of
                                        Just target ->
                                            Cache.download
                                                { session = target.session
                                                , repo = source.repo
                                                , chunks = List.map (\c -> { cid = c.cid, size = c.size, id = c.id }) node.chunks
                                                }
                                                |> ConcurrentTask.map (\_ -> ( Just target, Ok () ))
                                                |> ConcurrentTask.onError (\e -> ConcurrentTask.succeed ( Just target, Err e ))

                                        Nothing ->
                                            ConcurrentTask.succeed ( Nothing, Err (Cache.Network { message = "its owner's server isn't known" }) )
                                )
                        )
                        { model | drive = Just fetching }
                        |> andAlso (reportOfflineCmd fetching)

                Nothing ->
                    fetchNext rest after ( drive, model )

        _ ->
            case after of
                Recheck ->
                    refreshOffline ( drive, model ) |> settle

                Stop ->
                    reportOffline ( drive, model )


reportOffline : ( Drive, Model ) -> ( Model, Cmd Msg )
reportOffline ( drive, model ) =
    ( { model | drive = Just drive }, reportOfflineCmd drive )


reportOfflineCmd : Drive -> Cmd Msg
reportOfflineCmd drive =
    case drive.offline of
        Just state ->
            reply
                (Offline
                    { state
                        | pinned = Set.toList drive.pins
                        , fetching =
                            case drive.offlineWork of
                                Fetching rest _ ->
                                    1 + List.length rest

                                _ ->
                                    0
                        , problem = drive.fetchProblem
                    }
                )

        Nothing ->
            Cmd.none



-- HELPERS


{-| Runs `f` on the drive of `did`, if that's still the account's (a result for an account
signed out of since is dropped).
-}
forDrive : String -> Model -> (Drive -> ( Model, Cmd Msg )) -> ( Model, Cmd Msg )
forDrive did model f =
    case model.drive of
        Just drive ->
            if drive.did == did then
                f drive

            else
                ( model, Cmd.none )

        Nothing ->
            ( model, Cmd.none )


mapDrive : (Drive -> ( Drive, Cmd Msg )) -> Model -> ( Model, Cmd Msg )
mapDrive f model =
    case model.drive of
        Just drive ->
            Tuple.mapFirst (\d -> { model | drive = Just d }) (f drive)

        Nothing ->
            ( model, Cmd.none )


{-| A step on the drive and the model together (before the drive goes back in the model).
-}
step : (( Drive, Model ) -> ( ( Drive, Model ), Cmd Msg )) -> ( ( Drive, Model ), Cmd Msg ) -> ( ( Drive, Model ), Cmd Msg )
step f ( pair, cmd ) =
    let
        ( next, more ) =
            f pair
    in
    ( next, Cmd.batch [ cmd, more ] )


settle : ( ( Drive, Model ), Cmd Msg ) -> ( Model, Cmd Msg )
settle ( ( drive, model ), cmd ) =
    ( { model | drive = Just drive }, cmd )


noCmd : ( Drive, Model ) -> ( Model, Cmd Msg )
noCmd ( drive, model ) =
    ( { model | drive = Just drive }, Cmd.none )


andThen : (Model -> ( Model, Cmd Msg )) -> ( Model, Cmd Msg ) -> ( Model, Cmd Msg )
andThen f ( model, cmd ) =
    let
        ( next, more ) =
            f model
    in
    ( next, Cmd.batch [ cmd, more ] )


andAlso : Cmd Msg -> ( Model, Cmd Msg ) -> ( Model, Cmd Msg )
andAlso more ( model, cmd ) =
    ( model, Cmd.batch [ cmd, more ] )


unique : List comparable -> List comparable
unique =
    Set.fromList >> Set.toList


orElse : Maybe a -> Maybe a -> Maybe a
orElse second first =
    case first of
        Just _ ->
            first

        Nothing ->
            second


{-| The account, with its handle if that resolves back to it.
-}
withHandle : ConcurrentTask x (Maybe Auth.Account) -> ConcurrentTask x (Maybe Protocol.Account)
withHandle =
    ConcurrentTask.andThen
        (\account ->
            case account of
                Nothing ->
                    ConcurrentTask.succeed Nothing

                Just { did, scope } ->
                    Sync.resolve did
                        |> ConcurrentTask.map
                            (\identity ->
                                if identity.handleVerified then
                                    identity.handle

                                else
                                    Nothing
                            )
                        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
                        |> ConcurrentTask.map (\handle -> Just { did = did, handle = handle, readsSpaces = readsSpaces scope, canUpload = Upload.grantsUpload scope })
        )


{-| Whether a session's scope reads every space it's in, as the Spaces folder needs. The same
string as `spacesScope` in `oauthMetadata.ts`: change the two together.
-}
readsSpaces : String -> Bool
readsSpaces scope =
    List.member spacesScope (String.words scope)


spacesScope : String
spacesScope =
    "space:*?authority=*&action=read"


authMessage : Auth.Error -> String
authMessage error =
    case error of
        Auth.NotFound { message } ->
            "That account wasn't found (" ++ message ++ ")."

        Auth.Refused _ ->
            "Signing in was cancelled."

        Auth.Unavailable { message } ->
            "Couldn't reach the account's server (" ++ message ++ ")."

        Auth.Failed { message } ->
            message


attempt : (ConcurrentTask.Response x a -> Msg) -> ConcurrentTask x a -> Model -> ( Model, Cmd Msg )
attempt onComplete task model =
    let
        ( tasks, cmd ) =
            ConcurrentTask.attempt { pool = model.tasks, send = send, onComplete = onComplete } task
    in
    ( { model | tasks = tasks }, cmd )


reply : FromWorker -> Cmd msg
reply =
    Protocol.encodeFromWorker >> toPage


unexpected : ConcurrentTask.UnexpectedError -> String
unexpected problem =
    case problem of
        ConcurrentTask.UnhandledJsException { function, message } ->
            function ++ " failed: " ++ message

        ConcurrentTask.ResponseDecoderFailure { function, error } ->
            function ++ " answered something unexpected: " ++ Decode.errorToString error

        ConcurrentTask.ErrorsDecoderFailure { function, error } ->
            function ++ " failed in an unexpected way: " ++ Decode.errorToString error

        ConcurrentTask.MissingFunction function ->
            function ++ " isn't there"

        ConcurrentTask.InternalError message ->
            message
