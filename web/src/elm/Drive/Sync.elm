module Drive.Sync exposing
    ( Kept, Target, Decision(..), Synced(..)
    , decide, space, target, resolve
    )

{-| Keeping a space's records here up to date (`Drive.update` and `MountState` in the Swift
client), one space at a time: what's kept is the repo as last synced (records as fetched, its
revision, and the set hash of its records), and each sync asks the change feed for what's new
since.

  - The feed resumes from the kept revision; its writes must connect to what's kept (each
    write's `prev` is the CID kept for that record) and the result must be what the new commit
    hashes. If not (the feed was compacted, or the server refused the revision), the whole repo
    is read again.
  - With a credential, the host is asked again before anything new is taken in (a credential
    isn't revoked when its holder is removed).
  - A space that can't be seen is held: what's kept stays (shown as unreachable), never taken
    for empty. A deleted one is forgotten. Network trouble keeps what's kept as it is.

Nothing here touches the page: `Worker` decides when, and what to show.

@docs Kept, Target, Decision, Synced
@docs decide, space, target, resolve

-}

import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Json.Decode as Decode
import Service.Identity as Identity
import Service.Space as Space
import Service.Store as Store


{-| A space's repo as kept here.
-}
type alias Kept =
    Store.Space


{-| How a space is read: its session, whose repo, and for someone else's space (read with a
credential) the key its commits' MACs are checked with.
-}
type alias Target =
    { space : String
    , repo : String
    , session : String
    , kemKey : Maybe String
    , credential : Bool
    }


{-| What the change feed means for what's kept.

  - `Unchanged`: nothing new.
  - `Take`: these writes, which connect and make the new commit.
  - `Relist`: read the whole repo again, and why.
  - `Gone`: the repo isn't there.
  - `RolledBack`: the server is at an older revision than what was kept: an old copy played
    back would undo what changed since (`DriveRolledBack`).

-}
type Decision
    = Unchanged
    | Take { put : List Store.Record, delete : List Store.Key, rev : String, state : String }
    | Relist String
    | Gone
    | RolledBack { seen : String, served : String }


{-| What a sync came to.

  - `Fresh`: what's kept now, and whether that changed. Your own space with no repo (a drive
    never written to) is kept as empty, with no revision.
  - `Held`: the space can't be seen (why, in words). `forget`: it's gone for good (deleted).
  - `Unreachable`: the network or the server failed: what's kept is all there is for now.

-}
type Synced
    = Fresh Kept Bool
    | Held { why : String, forget : Bool }
    | Unreachable String


key : String -> String -> String
key collection rkey =
    collection ++ "/" ++ rkey


{-| Decides what to do with the change feed since what's kept (`Space.changes`, with the kept
set hash, so `matches` says whether the writes make the new commit).
-}
decide : Kept -> Space.ChangesResult -> Decision
decide kept result =
    case result.commit of
        Nothing ->
            Gone

        Just commit ->
            if commit.rev < kept.rev then
                RolledBack { seen = kept.rev, served = commit.rev }

            else if List.isEmpty result.ops then
                if commit.rev == kept.rev then
                    Unchanged

                else if result.matches then
                    Take { put = [], delete = [], rev = commit.rev, state = result.state }

                else
                    Relist "its change feed and its commit disagree"

            else
                let
                    before =
                        kept.records
                            |> List.map (\r -> ( key r.collection r.rkey, { cid = r.cid, value = Just r.value, collection = r.collection, rkey = r.rkey } ))
                            |> Dict.fromList

                    applied =
                        List.foldl
                            (\op state ->
                                case state of
                                    Err why ->
                                        Err why

                                    Ok records ->
                                        let
                                            k =
                                                key op.collection op.rkey
                                        in
                                        if Maybe.map .cid (Dict.get k records) /= op.prev then
                                            -- The write doesn't follow what's kept: something in
                                            -- between was left out.
                                            Err "its change feed skipped a write"

                                        else
                                            case op.cid of
                                                Just cid ->
                                                    Ok (Dict.insert k { cid = cid, value = op.value, collection = op.collection, rkey = op.rkey } records)

                                                Nothing ->
                                                    Ok (Dict.remove k records)
                            )
                            (Ok before)
                            result.ops
                in
                case applied of
                    Err why ->
                        Relist why

                    Ok after ->
                        let
                            changed =
                                Dict.values after
                                    |> List.filter (\r -> Maybe.map .cid (Dict.get (key r.collection r.rkey) before) /= Just r.cid)

                            put =
                                List.filterMap
                                    (\r -> Maybe.map (\value -> { collection = r.collection, rkey = r.rkey, cid = r.cid, value = value }) r.value)
                                    changed

                            deleted =
                                Dict.diff before after
                                    |> Dict.values
                                    |> List.map (\r -> { collection = r.collection, rkey = r.rkey })
                        in
                        if List.length put /= List.length changed then
                            -- A record's latest write came without its value.
                            Relist "a change came without its record"

                        else if not result.matches then
                            Relist "its records don't match its commit"

                        else
                            Take { put = put, delete = deleted, rev = commit.rev, state = result.state }


{-| Brings a space up to date: from the change feed when something's kept, otherwise (and when
the feed won't do) by reading the whole repo. Saves what it took in. Saving is best effort: a
browser that can't keep a database still syncs, into memory.
-}
space : Target -> Maybe Kept -> ConcurrentTask x Synced
space t kept =
    (case kept of
        Nothing ->
            relist t Nothing

        Just k ->
            if k.rev == "" then
                -- Kept as empty (no repo then): read again.
                relist t kept

            else
                Space.changes { session = t.session, repo = t.repo, since = k.rev, state = k.state, kemKey = t.kemKey }
                    |> ConcurrentTask.andThen
                        (\result ->
                            case decide k result of
                                Unchanged ->
                                    save t k { put = [], delete = [], rev = k.rev, state = k.state, replace = False }
                                        |> ConcurrentTask.map (\saved -> Fresh saved False)

                                Take writes ->
                                    confirm t
                                        |> ConcurrentTask.andThen
                                            (\_ ->
                                                save t
                                                    k
                                                    { put = writes.put, delete = writes.delete, rev = writes.rev, state = writes.state, replace = False }
                                            )
                                        |> ConcurrentTask.map (\saved -> Fresh saved True)

                                Relist _ ->
                                    relist t kept

                                Gone ->
                                    -- Not there, or (with a credential) not saying: asked again
                                    -- first, so a refusal says which.
                                    confirm t
                                        |> ConcurrentTask.map (\_ -> Held { why = "It isn't there any more.", forget = False })

                                RolledBack _ ->
                                    ConcurrentTask.succeed
                                        (Held
                                            { why = "Its server sent an older copy than this browser has seen, which would undo what changed since, so it isn't taken."
                                            , forget = False
                                            }
                                        )
                        )
                    |> ConcurrentTask.onError
                        (\error ->
                            case error of
                                Space.Failed _ ->
                                    -- The server didn't take the revision (or something like it):
                                    -- the whole repo instead.
                                    relist t kept

                                _ ->
                                    ConcurrentTask.fail error
                        )
    )
        |> ConcurrentTask.onError (\error -> ConcurrentTask.succeed (failed t kept error))


{-| Reads the whole repo, and keeps it in place of what was kept.
-}
relist : Target -> Maybe Kept -> ConcurrentTask Space.Error Synced
relist t kept =
    Space.readRepo { session = t.session, repo = t.repo, kemKey = t.kemKey }
        |> ConcurrentTask.andThen
            (\repo ->
                confirm t
                    |> ConcurrentTask.andThen
                        (\_ ->
                            save t
                                (Maybe.withDefault { space = t.space, repo = t.repo, rev = "", state = "", syncedAt = 0, records = [] } kept)
                                { put = repo.records, delete = [], rev = repo.rev, state = repo.state, replace = True }
                        )
            )
        |> ConcurrentTask.map (\saved -> Fresh saved True)
        |> ConcurrentTask.onError
            (\error ->
                case ( error, Maybe.map .rev kept, t.credential ) of
                    ( Space.NotShared, Nothing, False ) ->
                        empty t

                    ( Space.NotShared, Just "", False ) ->
                        empty t
                            |> ConcurrentTask.map
                                (\synced ->
                                    case synced of
                                        Fresh k _ ->
                                            Fresh k False

                                        _ ->
                                            synced
                                )

                    _ ->
                        ConcurrentTask.fail error
            )


{-| Your own space with no repo (never written to): kept as empty, so that's known offline and
in the other tabs.
-}
empty : Target -> ConcurrentTask x Synced
empty t =
    save t { emptyKept | space = t.space, repo = t.repo } { put = [], delete = [], rev = "", state = "", replace = True }
        |> ConcurrentTask.map (\saved -> Fresh saved True)


emptyKept : Kept
emptyKept =
    { space = "", repo = "", rev = "", state = "", syncedAt = 0, records = [] }


{-| With a credential, asks the host again before taking anything in.
-}
confirm : Target -> ConcurrentTask Space.Error ()
confirm t =
    if t.credential then
        Space.confirm { session = t.session }

    else
        ConcurrentTask.succeed ()


type alias Writes =
    { put : List Store.Record, delete : List Store.Key, rev : String, state : String, replace : Bool }


{-| Saves writes, and returns what's kept now.
-}
save : Target -> Kept -> Writes -> ConcurrentTask x Kept
save t kept writes =
    let
        records =
            if writes.replace then
                writes.put

            else
                let
                    gone =
                        List.map (\k -> key k.collection k.rkey) (writes.delete ++ List.map (\r -> { collection = r.collection, rkey = r.rkey }) writes.put)
                in
                List.filter (\r -> not (List.member (key r.collection r.rkey) gone)) kept.records ++ writes.put

        withTime syncedAt =
            { space = t.space, repo = t.repo, rev = writes.rev, state = writes.state, syncedAt = syncedAt, records = records }
    in
    Store.saveSpace
        { space = t.space
        , repo = t.repo
        , rev = writes.rev
        , state = writes.state
        , replace = writes.replace
        , put = writes.put
        , delete = writes.delete
        }
        |> ConcurrentTask.map (\saved -> withTime saved.syncedAt)
        |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed (withTime kept.syncedAt))


failed : Target -> Maybe Kept -> Space.Error -> Synced
failed t kept error =
    case error of
        Space.Network { message } ->
            Unreachable message

        Space.Failed { message } ->
            Unreachable message

        Space.NotShared ->
            Held { why = "It isn't shared with you any more, or it no longer exists.", forget = False }

        Space.Deleted ->
            Held { why = "Its owner deleted it.", forget = True }

        Space.Suspended _ ->
            Held { why = "Its owner's account is suspended or deactivated for now.", forget = False }

        Space.AppNotAllowed ->
            Held { why = "Its owner allows only other apps to read it.", forget = False }

        Space.Unverified { message } ->
            Held { why = "Its server sent something that doesn't check out (" ++ message ++ ").", forget = False }


{-| How to read `spaceUri`, a space of `owner`, as `did`: your own through your PDS; someone
else's with a credential from its owner's PDS (found by `resolve`, so offline it's what's
known). Nothing goes over the network for the session itself: it's asked for when it's used.
-}
target : String -> String -> String -> ConcurrentTask x (Maybe Target)
target did spaceUri owner =
    if owner == did then
        Space.openOwn { space = spaceUri }
            |> ConcurrentTask.map (\own -> Just { space = spaceUri, repo = owner, session = own.session, kemKey = Nothing, credential = False })
            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)

    else
        resolve owner
            |> ConcurrentTask.andThen
                (\them ->
                    case them.kemKey of
                        Just kemKey ->
                            Space.prepare { space = spaceUri, pds = them.pds, delegated = True }
                                |> ConcurrentTask.map (\prepared -> Just { space = spaceUri, repo = owner, session = prepared.session, kemKey = Just kemKey, credential = True })

                        Nothing ->
                            ConcurrentTask.succeed Nothing
                )
            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)


{-| Who a DID is, from its DID document, kept so it's known offline: when it can't be resolved
for want of a network, what was kept.
-}
resolve : String -> ConcurrentTask Identity.Error Identity.ResolveDidResult
resolve did =
    let
        storeKey =
            "identity:" ++ did
    in
    Identity.resolveDid { did = did }
        |> ConcurrentTask.andThen
            (\identity ->
                Store.put { key = storeKey, value = Identity.encodeResolveDidResult identity }
                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed ())
                    |> ConcurrentTask.map (\_ -> identity)
            )
        |> ConcurrentTask.onError
            (\error ->
                case error of
                    Identity.Network _ ->
                        Store.get { key = storeKey }
                            |> ConcurrentTask.map (Maybe.andThen (Decode.decodeValue Identity.resolveDidResultDecoder >> Result.toMaybe))
                            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
                            |> ConcurrentTask.andThen
                                (\known ->
                                    case known of
                                        Just identity ->
                                            ConcurrentTask.succeed identity

                                        Nothing ->
                                            ConcurrentTask.fail error
                                )

                    _ ->
                        ConcurrentTask.fail error
            )
