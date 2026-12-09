module Drive.Inbox exposing (Pending, pending, inboxSpace)

{-| Shares waiting for you (#68, `Invites.swift` in the Swift client). Nobody is told when
they're added to a space, so ATDrive delivers invites itself: each account has an inbox
(`at://<did>/space/app.atdrive.inbox/self`, which anyone may write to and only its owner reads),
and sharing with someone writes an invite there, in the sharer's own repo.

Pending: the shares named by invites that aren't in your drive and weren't declined, each opened
as a member for its name. One that says you aren't a member (any more), or is gone, isn't
pending: the invite was left behind. An invite gives no access, and only a sender's own shares
count.

@docs Pending, pending, inboxSpace

-}

import ConcurrentTask exposing (ConcurrentTask)
import Drive.Share as Share
import Json.Decode as Decode
import Link
import Service.Identity as Identity
import Service.Space as Space


type alias Pending =
    { space : String
    , owner : String
    , ownerHandle : Maybe String
    , sentAt : Maybe String
    , name : Maybe String
    , isFile : Bool
    , problem : Maybe String
    }


inboxSpace : String -> String
inboxSpace did =
    "at://" ++ did ++ "/space/app.atdrive.inbox/self"


type alias Invite =
    { sender : String
    , space : String
    , createdAt : Maybe String
    }


{-| The shares waiting for `did` (whose PDS is `pds`), newest first. `skip`: shares already in
the drive, or declined. No inbox, or one that can't be read: nothing is pending.
-}
pending : { did : String, pds : String, skip : List String } -> ConcurrentTask x (List Pending)
pending { did, pds, skip } =
    Space.connect { space = inboxSpace did, pds = pds, delegated = Just True }
        |> ConcurrentTask.andThen
            (\inbox ->
                Space.listWriters { session = inbox.session }
                    |> ConcurrentTask.andThen
                        (\{ writers } ->
                            writers
                                |> List.filter (\w -> w.did /= did)
                                |> List.map (\w -> invitesFrom inbox.session w.did)
                                |> ConcurrentTask.batch
                                |> ConcurrentTask.map List.concat
                        )
            )
        |> ConcurrentTask.map (dedupe skip)
        |> ConcurrentTask.andThen (List.map open >> ConcurrentTask.batch)
        |> ConcurrentTask.map (List.filterMap identity >> List.sortBy (\p -> Maybe.withDefault "" p.sentAt) >> List.reverse)
        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed [])


{-| A sender's invites, from their own PDS (where their repo is). One that can't be read is
asked about again next time: here, it's just none.
-}
invitesFrom : String -> String -> ConcurrentTask Space.Error (List Invite)
invitesFrom session sender =
    Identity.resolveDid { did = sender }
        |> ConcurrentTask.mapError (\_ -> Space.NotShared)
        |> ConcurrentTask.andThen
            (\them ->
                Space.listRecords { session = session, repo = sender, collection = "app.atdrive.invite", pds = Just them.pds }
                    |> ConcurrentTask.map
                        (.records
                            >> List.filterMap
                                (\r ->
                                    Decode.decodeValue
                                        (Decode.map2 (\space created -> { sender = sender, space = space, createdAt = created })
                                            (Decode.field "space" Decode.string)
                                            (Decode.maybe (Decode.field "createdAt" Decode.string))
                                        )
                                        r.value
                                        |> Result.toMaybe
                                )
                        )
            )
        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed [])


{-| Only drive shares, only the sender's own, not skipped, each once.
-}
dedupe : List String -> List Invite -> List Invite
dedupe skip =
    List.foldl
        (\invite ( seen, kept ) ->
            case Link.parse invite.space of
                Just link ->
                    if
                        Link.isDrive link
                            && (link.space.authority == invite.sender)
                            && not (List.member invite.space seen)
                    then
                        ( invite.space :: seen, invite :: kept )

                    else
                        ( seen, kept )

                Nothing ->
                    ( seen, kept )
        )
        ( skip, [] )
        >> Tuple.second


{-| Opens an invited share, as a member, for its name; `Nothing` if it isn't pending after all.
-}
open : Invite -> ConcurrentTask x (Maybe Pending)
open invite =
    let
        base handle =
            { space = invite.space
            , owner = invite.sender
            , ownerHandle = handle
            , sentAt = invite.createdAt
            , name = Nothing
            , isFile = False
            , problem = Nothing
            }

        failed why =
            let
                unopened =
                    base Nothing
            in
            { unopened | problem = Just why }
    in
    case Link.parse invite.space of
        Nothing ->
            ConcurrentTask.succeed Nothing

        Just link ->
            Share.open True link
                |> ConcurrentTask.map
                    (\share ->
                        let
                            opened =
                                base share.owner.handle
                        in
                        Just { opened | name = Just share.name, isFile = share.isFile }
                    )
                |> ConcurrentTask.onError
                    (\problem ->
                        case problem of
                            Share.LinkKeyMissing ->
                                -- Encrypted: its keyring is wrapped for your sharing key, which a
                                -- browser doesn't hold yet (#102).
                                ConcurrentTask.succeed (Just (failed "Encrypted: it can't be opened in a browser yet"))

                            Share.SpaceProblem Space.NotShared ->
                                ConcurrentTask.succeed Nothing

                            Share.SpaceProblem Space.Deleted ->
                                ConcurrentTask.succeed Nothing

                            Share.NoSettings ->
                                ConcurrentTask.succeed Nothing

                            _ ->
                                -- Pending, but it can't be opened here (an encrypted share needs
                                -- this browser's sharing key, #102): shown, with why.
                                ConcurrentTask.succeed (Just (failed (Share.describe problem).title))
                    )
