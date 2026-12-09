module Protocol exposing
    ( ToWorker(..), FromWorker(..), ShareView, Source(..), Account, Pending
    , encodeToWorker, toWorkerDecoder, encodeFromWorker, fromWorkerDecoder
    )

{-| What the page and the worker say to each other. Both Elm programs import this module, so the
two sides can't disagree about it.

@docs ToWorker, FromWorker, ShareView, Source, Account, Pending
@docs encodeToWorker, toWorkerDecoder, encodeFromWorker, fromWorkerDecoder

-}

import Codec
import Dict
import Drive.Tree as Tree exposing (Tree)
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode


type ToWorker
    = OpenLink { request : Int, link : String }
    | OpenHome { request : Int }
    | PrepareFile { request : Int, file : String, from : Source }
    | Restore
    | SignIn { input : String }
    | CompleteSignIn { params : String }
    | SignOut


type FromWorker
    = ShareOpened { request : Int, share : ShareView }
    | ShareFailed { request : Int, title : String, detail : String }
    | FileReady { request : Int, file : String, url : String, downloadUrl : String }
    | FileFailed { request : Int, file : String, message : String }
    | SignedIn Account
    | SignedOut
    | GoSignIn { url : String }
    | SignInFailed { message : String }
    | PendingShares (List Pending)


{-| A share waiting for you (`Drive.Inbox.Pending`).
-}
type alias Pending =
    { space : String
    , owner : String
    , ownerHandle : Maybe String
    , sentAt : Maybe String
    , name : Maybe String
    , isFile : Bool
    , problem : Maybe String
    }


{-| Which tree a file is in: the link's share, or the signed-in account's drive.
-}
type Source
    = FromLink
    | FromHome


{-| The signed-in account (its handle if it's verified).
-}
type alias Account =
    { did : String
    , handle : Maybe String
    }


{-| A share (or the account's drive) as the page shows it: the tree without chunk lists, and
the mounts that can't be read, with why.
-}
type alias ShareView =
    { ownerDid : String
    , ownerHandle : Maybe String
    , name : String
    , encrypted : Bool
    , isFile : Bool
    , tree : Tree
    , held : Dict.Dict String String
    }



-- TO THE WORKER


encodeToWorker : ToWorker -> Encode.Value
encodeToWorker toWorker =
    case toWorker of
        OpenLink { request, link } ->
            Encode.object [ ( "type", Encode.string "openLink" ), ( "request", Encode.int request ), ( "link", Encode.string link ) ]

        PrepareFile { request, file, from } ->
            Encode.object
                [ ( "type", Encode.string "prepareFile" )
                , ( "request", Encode.int request )
                , ( "file", Encode.string file )
                , ( "from"
                  , Encode.string
                        (case from of
                            FromLink ->
                                "link"

                            FromHome ->
                                "home"
                        )
                  )
                ]

        OpenHome { request } ->
            Encode.object [ ( "type", Encode.string "openHome" ), ( "request", Encode.int request ) ]

        Restore ->
            Encode.object [ ( "type", Encode.string "restore" ) ]

        SignIn { input } ->
            Encode.object [ ( "type", Encode.string "signIn" ), ( "input", Encode.string input ) ]

        CompleteSignIn { params } ->
            Encode.object [ ( "type", Encode.string "completeSignIn" ), ( "params", Encode.string params ) ]

        SignOut ->
            Encode.object [ ( "type", Encode.string "signOut" ) ]


toWorkerDecoder : Decoder ToWorker
toWorkerDecoder =
    Decode.field "type" Decode.string
        |> Decode.andThen
            (\t ->
                case t of
                    "openLink" ->
                        Decode.map2 (\r l -> OpenLink { request = r, link = l })
                            (Decode.field "request" Decode.int)
                            (Decode.field "link" Decode.string)

                    "prepareFile" ->
                        Decode.map3 (\r f from -> PrepareFile { request = r, file = f, from = from })
                            (Decode.field "request" Decode.int)
                            (Decode.field "file" Decode.string)
                            (Decode.field "from" Decode.string
                                |> Decode.map
                                    (\from ->
                                        if from == "home" then
                                            FromHome

                                        else
                                            FromLink
                                    )
                            )

                    "openHome" ->
                        Decode.map (\r -> OpenHome { request = r }) (Decode.field "request" Decode.int)

                    "restore" ->
                        Decode.succeed Restore

                    "signIn" ->
                        Decode.map (\i -> SignIn { input = i }) (Decode.field "input" Decode.string)

                    "completeSignIn" ->
                        Decode.map (\pr -> CompleteSignIn { params = pr }) (Decode.field "params" Decode.string)

                    "signOut" ->
                        Decode.succeed SignOut

                    _ ->
                        Decode.fail ("unknown message " ++ t)
            )



-- FROM THE WORKER


encodeFromWorker : FromWorker -> Encode.Value
encodeFromWorker fromWorker =
    case fromWorker of
        ShareOpened { request, share } ->
            Encode.object
                [ ( "type", Encode.string "shareOpened" )
                , ( "request", Encode.int request )
                , ( "share", encodeShare share )
                ]

        ShareFailed { request, title, detail } ->
            Encode.object
                [ ( "type", Encode.string "shareFailed" )
                , ( "request", Encode.int request )
                , ( "title", Encode.string title )
                , ( "detail", Encode.string detail )
                ]

        FileReady { request, file, url, downloadUrl } ->
            Encode.object
                [ ( "type", Encode.string "fileReady" )
                , ( "request", Encode.int request )
                , ( "file", Encode.string file )
                , ( "url", Encode.string url )
                , ( "downloadUrl", Encode.string downloadUrl )
                ]

        FileFailed { request, file, message } ->
            Encode.object
                [ ( "type", Encode.string "fileFailed" )
                , ( "request", Encode.int request )
                , ( "file", Encode.string file )
                , ( "message", Encode.string message )
                ]

        SignedIn account ->
            Encode.object
                [ ( "type", Encode.string "signedIn" )
                , ( "did", Encode.string account.did )
                , ( "handle", Codec.encodeNullable Encode.string account.handle )
                ]

        SignedOut ->
            Encode.object [ ( "type", Encode.string "signedOut" ) ]

        GoSignIn { url } ->
            Encode.object [ ( "type", Encode.string "goSignIn" ), ( "url", Encode.string url ) ]

        SignInFailed { message } ->
            Encode.object [ ( "type", Encode.string "signInFailed" ), ( "message", Encode.string message ) ]

        PendingShares shares ->
            Encode.object
                [ ( "type", Encode.string "pendingShares" )
                , ( "shares"
                  , Encode.list
                        (\p ->
                            Encode.object
                                [ ( "space", Encode.string p.space )
                                , ( "owner", Encode.string p.owner )
                                , ( "ownerHandle", Codec.encodeNullable Encode.string p.ownerHandle )
                                , ( "sentAt", Codec.encodeNullable Encode.string p.sentAt )
                                , ( "name", Codec.encodeNullable Encode.string p.name )
                                , ( "isFile", Encode.bool p.isFile )
                                , ( "problem", Codec.encodeNullable Encode.string p.problem )
                                ]
                        )
                        shares
                  )
                ]


fromWorkerDecoder : Decoder FromWorker
fromWorkerDecoder =
    Decode.field "type" Decode.string
        |> Decode.andThen
            (\t ->
                case t of
                    "shareOpened" ->
                        Decode.map2 (\r s -> ShareOpened { request = r, share = s })
                            (Decode.field "request" Decode.int)
                            (Decode.field "share" shareDecoder)

                    "shareFailed" ->
                        Decode.map3 (\r ti d -> ShareFailed { request = r, title = ti, detail = d })
                            (Decode.field "request" Decode.int)
                            (Decode.field "title" Decode.string)
                            (Decode.field "detail" Decode.string)

                    "fileReady" ->
                        Decode.map4 (\r f u d -> FileReady { request = r, file = f, url = u, downloadUrl = d })
                            (Decode.field "request" Decode.int)
                            (Decode.field "file" Decode.string)
                            (Decode.field "url" Decode.string)
                            (Decode.field "downloadUrl" Decode.string)

                    "fileFailed" ->
                        Decode.map3 (\r f m -> FileFailed { request = r, file = f, message = m })
                            (Decode.field "request" Decode.int)
                            (Decode.field "file" Decode.string)
                            (Decode.field "message" Decode.string)

                    "signedIn" ->
                        Decode.map2 Account
                            (Decode.field "did" Decode.string)
                            (Codec.optionalField "handle" Decode.string)
                            |> Decode.map SignedIn

                    "signedOut" ->
                        Decode.succeed SignedOut

                    "goSignIn" ->
                        Decode.map (\u -> GoSignIn { url = u }) (Decode.field "url" Decode.string)

                    "signInFailed" ->
                        Decode.map (\m -> SignInFailed { message = m }) (Decode.field "message" Decode.string)

                    "pendingShares" ->
                        Decode.field "shares"
                            (Decode.list
                                (Decode.succeed Pending
                                    |> Codec.andMap (Decode.field "space" Decode.string)
                                    |> Codec.andMap (Decode.field "owner" Decode.string)
                                    |> Codec.andMap (Codec.optionalField "ownerHandle" Decode.string)
                                    |> Codec.andMap (Codec.optionalField "sentAt" Decode.string)
                                    |> Codec.andMap (Codec.optionalField "name" Decode.string)
                                    |> Codec.andMap (Decode.field "isFile" Decode.bool)
                                    |> Codec.andMap (Codec.optionalField "problem" Decode.string)
                                )
                            )
                            |> Decode.map PendingShares

                    _ ->
                        Decode.fail ("unknown message " ++ t)
            )


encodeShare : ShareView -> Encode.Value
encodeShare share =
    Encode.object
        [ ( "ownerDid", Encode.string share.ownerDid )
        , ( "ownerHandle", Codec.encodeNullable Encode.string share.ownerHandle )
        , ( "name", Encode.string share.name )
        , ( "encrypted", Encode.bool share.encrypted )
        , ( "isFile", Encode.bool share.isFile )
        , ( "nodes", Encode.list encodeNode (Dict.values share.tree.nodes) )
        , ( "unreadable"
          , Encode.list
                (\u -> Encode.object [ ( "id", Encode.string u.id ), ( "reason", Encode.string u.reason ) ])
                share.tree.unreadable
          )
        , ( "held", Encode.dict identity Encode.string share.held )
        ]


shareDecoder : Decoder ShareView
shareDecoder =
    Decode.succeed
        (\did handle name encrypted isFile nodes unreadable held ->
            { ownerDid = did
            , ownerHandle = handle
            , name = name
            , encrypted = encrypted
            , isFile = isFile
            , tree = Tree.fromNodes nodes unreadable
            , held = held
            }
        )
        |> Codec.andMap (Decode.field "ownerDid" Decode.string)
        |> Codec.andMap (Codec.optionalField "ownerHandle" Decode.string)
        |> Codec.andMap (Decode.field "name" Decode.string)
        |> Codec.andMap (Decode.field "encrypted" Decode.bool)
        |> Codec.andMap (Decode.field "isFile" Decode.bool)
        |> Codec.andMap (Decode.field "nodes" (Decode.list nodeDecoder))
        |> Codec.andMap
            (Decode.field "unreadable"
                (Decode.list
                    (Decode.map2 (\id reason -> { id = id, reason = reason })
                        (Decode.field "id" Decode.string)
                        (Decode.field "reason" Decode.string)
                    )
                )
            )
        |> Codec.andMap (Decode.field "held" (Decode.dict Decode.string))


{-| A node without its chunk list, which only the worker needs.
-}
encodeNode : Tree.Node -> Encode.Value
encodeNode node =
    Encode.object
        [ ( "id", Encode.string node.id )
        , ( "name", Encode.string node.name )
        , ( "parent", Codec.encodeNullable Encode.string node.parent )
        , ( "kind", Encode.string (Tree.kindToString node.kind) )
        , ( "size", Codec.encodeNullable Encode.int node.size )
        , ( "createdAt", Codec.encodeNullable Encode.string node.createdAt )
        , ( "modifiedAt", Codec.encodeNullable Encode.string node.modifiedAt )
        ]


nodeDecoder : Decoder Tree.Node
nodeDecoder =
    Decode.succeed
        (\id name parent kind size createdAt modifiedAt ->
            { id = id
            , name = name
            , parent = parent
            , kind = kind
            , size = size
            , sha256 = Nothing
            , createdAt = createdAt
            , modifiedAt = modifiedAt
            , chunks = []
            , mount = Nothing
            }
        )
        |> Codec.andMap (Decode.field "id" Decode.string)
        |> Codec.andMap (Decode.field "name" Decode.string)
        |> Codec.andMap (Codec.optionalField "parent" Decode.string)
        |> Codec.andMap
            (Decode.field "kind" Decode.string
                |> Decode.andThen
                    (Tree.kindFromString >> Maybe.map Decode.succeed >> Maybe.withDefault (Decode.fail "kind"))
            )
        |> Codec.andMap (Codec.optionalField "size" Decode.int)
        |> Codec.andMap (Codec.optionalField "createdAt" Decode.string)
        |> Codec.andMap (Codec.optionalField "modifiedAt" Decode.string)
