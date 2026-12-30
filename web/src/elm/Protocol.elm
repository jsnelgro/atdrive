module Protocol exposing
    ( ToWorker(..), FromWorker(..), ShareView, Source(..), Account, Profile, Pending, Unlocking(..), SyncState, Progress, OfflineState, UploadItem, UploadState(..)
    , encodeToWorker, toWorkerDecoder, encodeFromWorker, fromWorkerDecoder
    )

{-| What the page and the worker say to each other. Both Elm programs import this module, so the
two sides can't disagree about it.

@docs ToWorker, FromWorker, ShareView, Source, Account, Profile, Pending, Unlocking, SyncState, Progress, OfflineState, UploadItem, UploadState
@docs encodeToWorker, toWorkerDecoder, encodeFromWorker, fromWorkerDecoder

-}

import Codec
import Dict
import Drive.Device as Device exposing (Lock(..), Locked, Refusal(..))
import Drive.Tree as Tree exposing (Tree)
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode


type ToWorker
    = OpenLink { request : Int, link : String }
    | OpenHome { request : Int }
    | UnlockHome { request : Int, how : Unlocking }
    | ReleaseFile String
    | PrepareFile { request : Int, file : String, from : Source }
    | Restore
    | SignIn { input : String, returnTo : String, spaces : Bool }
    | CompleteSignIn { params : String }
    | SignOut
    | SyncNow { force : Bool }
    | KeepOffline { id : String, on : Bool }
    | Search { request : Int, query : String, limit : Int }
    | ShowSpaces { on : Bool }
    | CancelUpload { id : String }
    | ClearUploads


type FromWorker
    = ShareOpened { request : Int, share : ShareView }
    | ShareFailed { request : Int, title : String, detail : String }
    | FileReady { request : Int, file : String, url : String, downloadUrl : String }
    | FileFailed { request : Int, file : String, message : String }
    | SignedIn { account : Account, returnTo : Maybe String }
    | GotProfile Profile
    | SignedOut
    | SignOutFailed { message : String }
    | GoSignIn { url : String }
    | SignInFailed { message : String }
    | PendingShares (List Pending)
    | HomeLocked { request : Int, locked : Locked }
    | HomeChanged { share : ShareView }
    | Syncing SyncState
    | Reading Progress
    | Offline OfflineState
    | Found { request : Int, ids : List String, indexed : Bool }
    | SpacesShown { on : Bool }
    | Uploads (List UploadItem)


{-| A file being uploaded (or that was), in the tab it was chosen in: its ID, its name in the
drive (or as chosen), the folder it goes to (its name), its size, how much of it is stored, and
where it's got.
-}
type alias UploadItem =
    { id : String
    , name : String
    , folder : String
    , size : Int
    , done : Int
    , state : UploadState
    }


type UploadState
    = Queued
    | Sending
    | Committing
    | Uploaded
    | UploadFailed String
    | UploadCancelled


{-| How far reading the drive is, the first time (a whole repo, which for a large drive takes a
while on a slow network): records read so far, and bytes.
-}
type alias Progress =
    { items : Int
    , bytes : Int
    }


{-| How the drive's sync stands: whether one is under way, when the drive was last brought up
to date (ms since the epoch), and why the last one couldn't reach the server, if it couldn't
(offline, most likely: what's shown is what's kept here).
-}
type alias SyncState =
    { syncing : Bool
    , syncedAt : Maybe Int
    , unreachable : Maybe String
    }


{-| What's kept offline (node IDs, as chosen), which files open offline (every chunk cached),
what the cache holds (bytes: all of it, and what's kept offline), the browser's quota for this
site and whether its storage is persistent, how many kept files are still being fetched, and
why keeping them stopped, if it did.
-}
type alias OfflineState =
    { pinned : List String
    , available : List String
    , cached : Int
    , kept : Int
    , quota : Maybe Int
    , persisted : Bool
    , fetching : Int
    , problem : Maybe String
    }


{-| What the user does about their locked drive (`Drive.Home.Action`): ask to be approved,
take the keyring from the device whose approval code they compared, or use the recovery key.
-}
type Unlocking
    = RequestApproval
    | ConfirmApproval String
    | UseRecoveryKey String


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


{-| The signed-in account (its handle if it's verified), whether its session may read every
space it's in, as the Spaces folder needs (asked for only when that's switched on), and whether
it may upload (sessions from before uploading was asked for can't: `Drive.Upload.grantsUpload`).
-}
type alias Account =
    { did : String
    , handle : Maybe String
    , readsSpaces : Bool
    , canUpload : Bool
    }


{-| How the signed-in account shows itself (its `app.bsky.actor.profile`, if it has one): its
display name, and its avatar as a `data:` URL, checked against its CID.
-}
type alias Profile =
    { did : String
    , name : Maybe String
    , avatar : Maybe String
    }


{-| A share (or the account's drive) as the page shows it: the tree without chunk lists, the
mounts that can't be read, with why, folders only some of which can be (a space in the Spaces
folder that keeps others' records from this account), with why, and whose each mount is (mount
ID → its owner's DID).
-}
type alias ShareView =
    { ownerDid : String
    , ownerHandle : Maybe String
    , name : String
    , encrypted : Bool
    , isFile : Bool
    , tree : Tree
    , held : Dict.Dict String String
    , partial : Dict.Dict String String
    , owners : Dict.Dict String String
    }



-- TO THE WORKER


encodeToWorker : ToWorker -> Encode.Value
encodeToWorker toWorker =
    case toWorker of
        OpenLink { request, link } ->
            Encode.object [ ( "type", Encode.string "openLink" ), ( "request", Encode.int request ), ( "link", Encode.string link ) ]

        ReleaseFile url ->
            Encode.object [ ( "type", Encode.string "releaseFile" ), ( "url", Encode.string url ) ]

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

        UnlockHome { request, how } ->
            Encode.object
                ([ ( "type", Encode.string "unlockHome" ), ( "request", Encode.int request ) ]
                    ++ (case how of
                            RequestApproval ->
                                [ ( "how", Encode.string "request" ) ]

                            ConfirmApproval sender ->
                                [ ( "how", Encode.string "confirm" ), ( "sender", Encode.string sender ) ]

                            UseRecoveryKey key ->
                                [ ( "how", Encode.string "recovery" ), ( "key", Encode.string key ) ]
                       )
                )

        Restore ->
            Encode.object [ ( "type", Encode.string "restore" ) ]

        SignIn { input, returnTo, spaces } ->
            Encode.object [ ( "type", Encode.string "signIn" ), ( "input", Encode.string input ), ( "returnTo", Encode.string returnTo ), ( "spaces", Encode.bool spaces ) ]

        CompleteSignIn { params } ->
            Encode.object [ ( "type", Encode.string "completeSignIn" ), ( "params", Encode.string params ) ]

        SignOut ->
            Encode.object [ ( "type", Encode.string "signOut" ) ]

        SyncNow { force } ->
            Encode.object [ ( "type", Encode.string "syncNow" ), ( "force", Encode.bool force ) ]

        KeepOffline { id, on } ->
            Encode.object [ ( "type", Encode.string "keepOffline" ), ( "id", Encode.string id ), ( "on", Encode.bool on ) ]

        Search { request, query, limit } ->
            Encode.object [ ( "type", Encode.string "search" ), ( "request", Encode.int request ), ( "query", Encode.string query ), ( "limit", Encode.int limit ) ]

        ShowSpaces { on } ->
            Encode.object [ ( "type", Encode.string "showSpaces" ), ( "on", Encode.bool on ) ]

        CancelUpload { id } ->
            Encode.object [ ( "type", Encode.string "cancelUpload" ), ( "id", Encode.string id ) ]

        ClearUploads ->
            Encode.object [ ( "type", Encode.string "clearUploads" ) ]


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

                    "releaseFile" ->
                        Decode.map ReleaseFile (Decode.field "url" Decode.string)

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

                    "unlockHome" ->
                        Decode.map2 (\r h -> UnlockHome { request = r, how = h })
                            (Decode.field "request" Decode.int)
                            (Decode.field "how" Decode.string
                                |> Decode.andThen
                                    (\how ->
                                        case how of
                                            "request" ->
                                                Decode.succeed RequestApproval

                                            "confirm" ->
                                                Decode.map ConfirmApproval (Decode.field "sender" Decode.string)

                                            "recovery" ->
                                                Decode.map UseRecoveryKey (Decode.field "key" Decode.string)

                                            _ ->
                                                Decode.fail ("unknown way to unlock " ++ how)
                                    )
                            )

                    "restore" ->
                        Decode.succeed Restore

                    "signIn" ->
                        Decode.map3 (\i r sp -> SignIn { input = i, returnTo = r, spaces = sp })
                            (Decode.field "input" Decode.string)
                            (Decode.field "returnTo" Decode.string)
                            (Decode.field "spaces" Decode.bool)

                    "completeSignIn" ->
                        Decode.map (\pr -> CompleteSignIn { params = pr }) (Decode.field "params" Decode.string)

                    "signOut" ->
                        Decode.succeed SignOut

                    "syncNow" ->
                        Decode.map (\f -> SyncNow { force = f }) (Decode.field "force" Decode.bool)

                    "keepOffline" ->
                        Decode.map2 (\i o -> KeepOffline { id = i, on = o })
                            (Decode.field "id" Decode.string)
                            (Decode.field "on" Decode.bool)

                    "search" ->
                        Decode.map3 (\r q l -> Search { request = r, query = q, limit = l })
                            (Decode.field "request" Decode.int)
                            (Decode.field "query" Decode.string)
                            (Decode.field "limit" Decode.int)

                    "showSpaces" ->
                        Decode.map (\on -> ShowSpaces { on = on }) (Decode.field "on" Decode.bool)

                    "cancelUpload" ->
                        Decode.map (\id -> CancelUpload { id = id }) (Decode.field "id" Decode.string)

                    "clearUploads" ->
                        Decode.succeed ClearUploads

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

        SignedIn { account, returnTo } ->
            Encode.object
                [ ( "type", Encode.string "signedIn" )
                , ( "did", Encode.string account.did )
                , ( "handle", Codec.encodeNullable Encode.string account.handle )
                , ( "readsSpaces", Encode.bool account.readsSpaces )
                , ( "canUpload", Encode.bool account.canUpload )
                , ( "returnTo", Codec.encodeNullable Encode.string returnTo )
                ]

        GotProfile profile ->
            Encode.object
                [ ( "type", Encode.string "profile" )
                , ( "did", Encode.string profile.did )
                , ( "name", Codec.encodeNullable Encode.string profile.name )
                , ( "avatar", Codec.encodeNullable Encode.string profile.avatar )
                ]

        SignedOut ->
            Encode.object [ ( "type", Encode.string "signedOut" ) ]

        SignOutFailed { message } ->
            Encode.object [ ( "type", Encode.string "signOutFailed" ), ( "message", Encode.string message ) ]

        GoSignIn { url } ->
            Encode.object [ ( "type", Encode.string "goSignIn" ), ( "url", Encode.string url ) ]

        SignInFailed { message } ->
            Encode.object [ ( "type", Encode.string "signInFailed" ), ( "message", Encode.string message ) ]

        HomeLocked { request, locked } ->
            Encode.object
                [ ( "type", Encode.string "homeLocked" )
                , ( "request", Encode.int request )
                , ( "locked", encodeLocked locked )
                ]

        HomeChanged { share } ->
            Encode.object [ ( "type", Encode.string "homeChanged" ), ( "share", encodeShare share ) ]

        Syncing state ->
            Encode.object
                [ ( "type", Encode.string "syncing" )
                , ( "syncing", Encode.bool state.syncing )
                , ( "syncedAt", Codec.encodeNullable Encode.int state.syncedAt )
                , ( "unreachable", Codec.encodeNullable Encode.string state.unreachable )
                ]

        Reading reading ->
            Encode.object
                [ ( "type", Encode.string "reading" )
                , ( "items", Encode.int reading.items )
                , ( "bytes", Encode.int reading.bytes )
                ]

        Offline state ->
            Encode.object
                [ ( "type", Encode.string "offline" )
                , ( "pinned", Encode.list Encode.string state.pinned )
                , ( "available", Encode.list Encode.string state.available )
                , ( "cached", Encode.int state.cached )
                , ( "kept", Encode.int state.kept )
                , ( "quota", Codec.encodeNullable Encode.int state.quota )
                , ( "persisted", Encode.bool state.persisted )
                , ( "fetching", Encode.int state.fetching )
                , ( "problem", Codec.encodeNullable Encode.string state.problem )
                ]

        Found { request, ids, indexed } ->
            Encode.object
                [ ( "type", Encode.string "found" )
                , ( "request", Encode.int request )
                , ( "ids", Encode.list Encode.string ids )
                , ( "indexed", Encode.bool indexed )
                ]

        SpacesShown { on } ->
            Encode.object [ ( "type", Encode.string "spacesShown" ), ( "on", Encode.bool on ) ]

        Uploads items ->
            Encode.object [ ( "type", Encode.string "uploads" ), ( "items", Encode.list encodeUploadItem items ) ]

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
                        Decode.map2 (\account returnTo -> SignedIn { account = account, returnTo = returnTo })
                            (Decode.map4 Account
                                (Decode.field "did" Decode.string)
                                (Codec.optionalField "handle" Decode.string)
                                (Decode.field "readsSpaces" Decode.bool)
                                (Decode.field "canUpload" Decode.bool)
                            )
                            (Codec.optionalField "returnTo" Decode.string)

                    "profile" ->
                        Decode.map GotProfile
                            (Decode.map3 Profile
                                (Decode.field "did" Decode.string)
                                (Codec.optionalField "name" Decode.string)
                                (Codec.optionalField "avatar" Decode.string)
                            )

                    "signedOut" ->
                        Decode.succeed SignedOut

                    "signOutFailed" ->
                        Decode.map (\m -> SignOutFailed { message = m }) (Decode.field "message" Decode.string)

                    "goSignIn" ->
                        Decode.map (\u -> GoSignIn { url = u }) (Decode.field "url" Decode.string)

                    "signInFailed" ->
                        Decode.map (\m -> SignInFailed { message = m }) (Decode.field "message" Decode.string)

                    "homeLocked" ->
                        Decode.map2 (\r l -> HomeLocked { request = r, locked = l })
                            (Decode.field "request" Decode.int)
                            (Decode.field "locked" lockedDecoder)

                    "homeChanged" ->
                        Decode.map (\sh -> HomeChanged { share = sh }) (Decode.field "share" shareDecoder)

                    "syncing" ->
                        Decode.map3 SyncState
                            (Decode.field "syncing" Decode.bool)
                            (Codec.optionalField "syncedAt" Decode.int)
                            (Codec.optionalField "unreachable" Decode.string)
                            |> Decode.map Syncing

                    "reading" ->
                        Decode.map2 Progress
                            (Decode.field "items" Decode.int)
                            (Decode.field "bytes" Decode.int)
                            |> Decode.map Reading

                    "offline" ->
                        (Decode.succeed OfflineState
                            |> Codec.andMap (Decode.field "pinned" (Decode.list Decode.string))
                            |> Codec.andMap (Decode.field "available" (Decode.list Decode.string))
                            |> Codec.andMap (Decode.field "cached" Decode.int)
                            |> Codec.andMap (Decode.field "kept" Decode.int)
                            |> Codec.andMap (Codec.optionalField "quota" Decode.int)
                            |> Codec.andMap (Decode.field "persisted" Decode.bool)
                            |> Codec.andMap (Decode.field "fetching" Decode.int)
                            |> Codec.andMap (Codec.optionalField "problem" Decode.string)
                        )
                            |> Decode.map Offline

                    "found" ->
                        Decode.map3 (\r i x -> Found { request = r, ids = i, indexed = x })
                            (Decode.field "request" Decode.int)
                            (Decode.field "ids" (Decode.list Decode.string))
                            (Decode.field "indexed" Decode.bool)

                    "spacesShown" ->
                        Decode.map (\on -> SpacesShown { on = on }) (Decode.field "on" Decode.bool)

                    "uploads" ->
                        Decode.map Uploads (Decode.field "items" (Decode.list uploadItemDecoder))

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


encodeUploadItem : UploadItem -> Encode.Value
encodeUploadItem item =
    Encode.object
        [ ( "id", Encode.string item.id )
        , ( "name", Encode.string item.name )
        , ( "folder", Encode.string item.folder )
        , ( "size", Encode.int item.size )
        , ( "done", Encode.int item.done )
        , ( "state"
          , Encode.string
                (case item.state of
                    Queued ->
                        "queued"

                    Sending ->
                        "sending"

                    Committing ->
                        "committing"

                    Uploaded ->
                        "uploaded"

                    UploadFailed _ ->
                        "failed"

                    UploadCancelled ->
                        "cancelled"
                )
          )
        , ( "problem"
          , case item.state of
                UploadFailed why ->
                    Encode.string why

                _ ->
                    Encode.null
          )
        ]


uploadItemDecoder : Decoder UploadItem
uploadItemDecoder =
    Decode.succeed UploadItem
        |> Codec.andMap (Decode.field "id" Decode.string)
        |> Codec.andMap (Decode.field "name" Decode.string)
        |> Codec.andMap (Decode.field "folder" Decode.string)
        |> Codec.andMap (Decode.field "size" Decode.int)
        |> Codec.andMap (Decode.field "done" Decode.int)
        |> Codec.andMap
            (Decode.map2
                (\state problem ->
                    case state of
                        "queued" ->
                            Queued

                        "sending" ->
                            Sending

                        "committing" ->
                            Committing

                        "uploaded" ->
                            Uploaded

                        "cancelled" ->
                            UploadCancelled

                        _ ->
                            UploadFailed (Maybe.withDefault "It wasn't uploaded." problem)
                )
                (Decode.field "state" Decode.string)
                (Codec.optionalField "problem" Decode.string)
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
        , ( "partial", Encode.dict identity Encode.string share.partial )
        , ( "owners", Encode.dict identity Encode.string share.owners )
        ]


shareDecoder : Decoder ShareView
shareDecoder =
    Decode.succeed
        (\did handle name encrypted isFile nodes unreadable held partial owners ->
            { ownerDid = did
            , ownerHandle = handle
            , name = name
            , encrypted = encrypted
            , isFile = isFile
            , tree = Tree.fromNodes nodes unreadable
            , held = held
            , partial = partial
            , owners = owners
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
        |> Codec.andMap (Decode.field "partial" (Decode.dict Decode.string))
        |> Codec.andMap (Decode.field "owners" (Decode.dict Decode.string))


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


encodeLocked : Locked -> Encode.Value
encodeLocked locked =
    Encode.object
        [ ( "lock"
          , case locked.lock of
                NotADevice ->
                    Encode.object [ ( "kind", Encode.string "notADevice" ) ]

                Waiting { code } ->
                    Encode.object [ ( "kind", Encode.string "waiting" ), ( "code", Encode.string code ) ]

                Arrived { sender, senderName, code } ->
                    Encode.object
                        [ ( "kind", Encode.string "arrived" )
                        , ( "sender", Encode.string sender )
                        , ( "senderName", Encode.string senderName )
                        , ( "code", Encode.string code )
                        ]

                Refused (UntrustedSender name) ->
                    Encode.object [ ( "kind", Encode.string "untrusted" ), ( "name", Codec.encodeNullable Encode.string name ) ]

                Refused MissingKnownKeys ->
                    Encode.object [ ( "kind", Encode.string "missingKeys" ) ]

                Refused RolledBack ->
                    Encode.object [ ( "kind", Encode.string "rolledBack" ) ]
          )
        , ( "device", Encode.string locked.device )
        , ( "recovery", Encode.bool locked.recovery )
        , ( "problem", Codec.encodeNullable Encode.string locked.problem )
        ]


lockedDecoder : Decoder Locked
lockedDecoder =
    Decode.map4 Device.Locked
        (Decode.field "lock"
            (Decode.field "kind" Decode.string
                |> Decode.andThen
                    (\kind ->
                        case kind of
                            "notADevice" ->
                                Decode.succeed NotADevice

                            "waiting" ->
                                Decode.map (\c -> Waiting { code = c }) (Decode.field "code" Decode.string)

                            "arrived" ->
                                Decode.map3 (\s n c -> Arrived { sender = s, senderName = n, code = c })
                                    (Decode.field "sender" Decode.string)
                                    (Decode.field "senderName" Decode.string)
                                    (Decode.field "code" Decode.string)

                            "untrusted" ->
                                Decode.map (UntrustedSender >> Refused) (Codec.optionalField "name" Decode.string)

                            "missingKeys" ->
                                Decode.succeed (Refused MissingKnownKeys)

                            "rolledBack" ->
                                Decode.succeed (Refused RolledBack)

                            _ ->
                                Decode.fail ("unknown lock " ++ kind)
                    )
            )
        )
        (Decode.field "device" Decode.string)
        (Decode.field "recovery" Decode.bool)
        (Codec.optionalField "problem" Decode.string)
