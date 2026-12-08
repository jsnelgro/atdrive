port module Worker exposing (main)

{-| The headless half of the web client, in a Web Worker: it decides, and the TypeScript services
beside it (src/ts/worker.ts) do the network, crypto and storage. The page talks to it in
`Protocol` messages.
-}

import ConcurrentTask exposing (ConcurrentTask)
import Drive.Download as Download
import Drive.Share as Share exposing (Share)
import Drive.Tree as Tree
import Json.Decode as Decode
import Link
import Protocol exposing (FromWorker(..), ToWorker(..))
import Service.Files as Files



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
    }


type Msg
    = FromPage Decode.Value
    | Opened Int (ConcurrentTask.Response Share.Problem Share)
    | Prepared { request : Int, file : String } (ConcurrentTask.Response Never Files.RegisterResult)
    | OnProgress ( ConcurrentTask.Pool Msg, Cmd Msg )


main : Program () Model Msg
main =
    Platform.worker
        { init = \_ -> ( { tasks = ConcurrentTask.pool, opening = Nothing, share = Nothing }, Cmd.none )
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
                    attempt (Opened request) (Share.open parsed) { model | opening = Just request }

        PrepareFile { request, file } ->
            case model.share |> Maybe.andThen (\share -> Tree.get file share.tree |> Maybe.map (Tuple.pair share)) of
                Nothing ->
                    ( model, reply (FileFailed { request = request, file = file, message = "That file isn't in this share." }) )

                Just ( share, node ) ->
                    case Download.plan { session = share.session, repo = share.owner.did } node of
                        Err why ->
                            ( model, reply (FileFailed { request = request, file = file, message = why }) )

                        Ok plan ->
                            attempt (Prepared { request = request, file = file }) (Files.register plan) model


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
