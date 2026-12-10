port module Worker exposing (main)

{-| The headless half of the web client, in a Web Worker: it decides, and the TypeScript services
beside it (src/ts/worker.ts) do the network, crypto and storage. The page talks to it in
`Protocol` messages.
-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict
import Drive.Download as Download
import Drive.Home as Home exposing (Home)
import Drive.Inbox as Inbox
import Drive.Share as Share exposing (Share)
import Drive.Tree as Tree
import Json.Decode as Decode
import Link
import Protocol exposing (FromWorker(..), ToWorker(..))
import Service.Auth as Auth
import Service.Files as Files
import Service.Identity as Identity



-- PORTS


port fromPage : (Decode.Value -> msg) -> Sub msg


port toPage : Decode.Value -> Cmd msg


{-| elm-concurrent-task's two ports, to the services.
-}
port send : Decode.Value -> Cmd msg


port receive : (Decode.Value -> msg) -> Sub msg



-- MODEL


type alias Model =
    { tasks : ConcurrentTask.Pool Msg
    , opening : Maybe Int
    , share : Maybe Share
    , account : Maybe String
    , openingHome : Maybe Int
    , home : Maybe Home
    }


type Msg
    = FromPage Decode.Value
    | Opened Int (ConcurrentTask.Response Share.Problem Share)
    | HomeOpened Int (ConcurrentTask.Response Home.Problem Home)
    | Prepared { request : Int, file : String } (ConcurrentTask.Response Never Files.RegisterResult)
    | Account (ConcurrentTask.Response Auth.Error (Maybe Protocol.Account))
    | SignInStarted (ConcurrentTask.Response Auth.Error String)
    | SignInCompleted (ConcurrentTask.Response Auth.Error ( Maybe Protocol.Account, Maybe String ))
    | SignOutDone (ConcurrentTask.Response Never ())
    | PendingFound (ConcurrentTask.Response Never (List Inbox.Pending))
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
                  , openingHome = Nothing
                  , home = Nothing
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
        , ConcurrentTask.onProgress { send = send, receive = receive, onProgress = OnProgress } model.tasks
        ]


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        FromPage value ->
            case Decode.decodeValue Protocol.toWorkerDecoder value of
                Ok message ->
                    fromThePage message model

                Err _ ->
                    ( model, Cmd.none )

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

        HomeOpened request response ->
            if model.openingHome /= Just request then
                ( model, Cmd.none )

            else
                case response of
                    ConcurrentTask.Success home ->
                        let
                            ( afterPending, findPending ) =
                                attempt PendingFound
                                    (Inbox.pending { did = home.did, pds = home.pds, skip = Home.mountedSpaces home ++ home.declined })
                                    { model | openingHome = Nothing, home = Just home }
                        in
                        ( afterPending
                        , Cmd.batch
                            [ findPending
                            , reply
                                (ShareOpened
                                    { request = request
                                    , share =
                                        { ownerDid = home.did
                                        , ownerHandle = home.handle
                                        , name = "My drive"
                                        , encrypted = home.encrypted
                                        , isFile = False
                                        , tree = home.tree
                                        , held = home.held
                                        }
                                    }
                                )
                            ]
                        )

                    ConcurrentTask.Error (Home.Locked locked) ->
                        ( { model | openingHome = Nothing, home = Nothing }, reply (HomeLocked { request = request, locked = locked }) )

                    ConcurrentTask.Error problem ->
                        let
                            { title, detail } =
                                Home.describe problem
                        in
                        ( { model | openingHome = Nothing }, reply (ShareFailed { request = request, title = title, detail = detail }) )

                    ConcurrentTask.UnexpectedError error ->
                        ( { model | openingHome = Nothing }
                        , reply (ShareFailed { request = request, title = "Something went wrong opening your drive", detail = unexpected error })
                        )

        Account response ->
            case response of
                ConcurrentTask.Success (Just account) ->
                    ( { model | account = Just account.did }, reply (SignedIn { account = account, returnTo = Nothing }) )

                ConcurrentTask.Success Nothing ->
                    ( { model | account = Nothing, home = Nothing }, reply SignedOut )

                ConcurrentTask.Error error ->
                    ( model, reply (SignInFailed { message = authMessage error }) )

                ConcurrentTask.UnexpectedError error ->
                    ( model, reply (SignInFailed { message = unexpected error }) )

        SignInCompleted response ->
            case response of
                ConcurrentTask.Success ( Just account, returnTo ) ->
                    ( { model | account = Just account.did }, reply (SignedIn { account = account, returnTo = returnTo }) )

                ConcurrentTask.Success ( Nothing, _ ) ->
                    ( { model | account = Nothing, home = Nothing }, reply SignedOut )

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

        PendingFound (ConcurrentTask.Success shares) ->
            ( model, reply (PendingShares shares) )

        PendingFound _ ->
            ( model, Cmd.none )

        SignOutDone _ ->
            ( { model | account = Nothing, home = Nothing, openingHome = Nothing }, reply SignedOut )

        Prepared { request, file } response ->
            case response of
                ConcurrentTask.Success registered ->
                    ( model, reply (FileReady { request = request, file = file, url = registered.url, downloadUrl = registered.downloadUrl }) )

                ConcurrentTask.Error impossible ->
                    Basics.never impossible

                ConcurrentTask.UnexpectedError error ->
                    ( model, reply (FileFailed { request = request, file = file, message = unexpected error }) )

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
            case model.account of
                Just did ->
                    attempt (HomeOpened request) (Home.open did) { model | openingHome = Just request }

                Nothing ->
                    ( model, reply (ShareFailed { request = request, title = "Not signed in", detail = "Sign in to see your drive." }) )

        UnlockHome { request, how } ->
            case model.account of
                Just did ->
                    attempt (HomeOpened request)
                        (Home.act did
                            (case how of
                                Protocol.RequestApproval ->
                                    Home.RequestApproval

                                Protocol.ConfirmApproval sender ->
                                    Home.ConfirmApproval sender

                                Protocol.UseRecoveryKey key ->
                                    Home.UseRecoveryKey key
                            )
                        )
                        { model | openingHome = Just request }

                Nothing ->
                    ( model, reply (ShareFailed { request = request, title = "Not signed in", detail = "Sign in to see your drive." }) )

        Restore ->
            attempt Account (Auth.restore {} |> withHandle) model

        SignIn { input, returnTo } ->
            attempt SignInStarted (Auth.signIn { input = input, returnTo = returnTo } |> ConcurrentTask.map .url) model

        CompleteSignIn { params } ->
            attempt SignInCompleted
                (Auth.callback { params = params }
                    |> ConcurrentTask.andThen
                        (\done ->
                            ConcurrentTask.succeed (Just done.account)
                                |> withHandle
                                |> ConcurrentTask.map (\account -> ( account, done.returnTo ))
                        )
                )
                model

        SignOut ->
            attempt SignOutDone (Auth.signOut {}) model

        PrepareFile { request, file, from } ->
            let
                found =
                    case from of
                        Protocol.FromLink ->
                            model.share
                                |> Maybe.andThen
                                    (\share ->
                                        Tree.get file share.tree
                                            |> Maybe.map (Tuple.pair { session = share.session, repo = share.owner.did })
                                    )

                        Protocol.FromHome ->
                            model.home
                                |> Maybe.andThen
                                    (\home -> Tree.get file home.tree |> Maybe.map (Tuple.pair (Home.source home file)))
            in
            case found of
                Nothing ->
                    ( model, reply (FileFailed { request = request, file = file, message = "That file isn't here." }) )

                Just ( source, node ) ->
                    case Download.plan source node of
                        Err why ->
                            ( model, reply (FileFailed { request = request, file = file, message = why }) )

                        Ok plan ->
                            attempt (Prepared { request = request, file = file }) (Files.register plan) model


{-| The account, with its handle if that resolves back to it.
-}
withHandle : ConcurrentTask x (Maybe Auth.Account) -> ConcurrentTask x (Maybe Protocol.Account)
withHandle =
    ConcurrentTask.andThen
        (\account ->
            case account of
                Nothing ->
                    ConcurrentTask.succeed Nothing

                Just { did } ->
                    Identity.resolveDid { did = did }
                        |> ConcurrentTask.map
                            (\identity ->
                                if identity.handleVerified then
                                    identity.handle

                                else
                                    Nothing
                            )
                        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
                        |> ConcurrentTask.map (\handle -> Just { did = did, handle = handle })
        )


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
