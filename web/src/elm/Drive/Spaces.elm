module Drive.Spaces exposing
    ( Snapshot, Space, Sessions, View, File(..)
    , update, view, isShown, folderId, contains
    , encode, decoder
    , appNames, shortName, blobsIn, tidMillis, utf8Width
    )

{-| The Spaces folder (#28, #125; `SpaceData` and `SpacesFolder` in the Swift client): everything
in the spaces the account is in, not just ATDrive's files, as a read-only folder at the top of the
drive. Other atproto apps keep data in spaces (a Bulletin board's notes, say), and people share
spaces with you.

Where it comes from:

1.  `listSpaces` on the account's own PDS: the spaces it owns or has written to, with its repo's
    revision in each. Its own repos are read with its session.
2.  Everyone else's repos in those spaces: a credential from the space's host, `listWriters`
    there, then each writer's repo at their own PDS (`Space.via`).

Each repo is kept as `Drive.Sync` keeps a drive's (verified, and followed by its change feed);
one whose revision hasn't moved isn't asked about again. ATDrive's own spaces aren't shown: they're
the drive. A space that won't let this account in is shown with why, not hidden; one that can't be
reached keeps what was read before.

Laid out by app (space type), then space, then record type:

    Bulletin/home/note/3l2kabc.json                 your record in your space
    Bulletin/home/note/@bob.test 3l2mxyz.json       someone else's, in it too
    Bulletin/home/note/@bob.test 3l2mxyz.blobs/bafkrei….png
    Bulletin/@carol.test kitchen/note/…             a space someone else owns

@docs Snapshot, Space, Sessions, View, File
@docs update, view, isShown, folderId, contains
@docs encode, decoder
@docs appNames, shortName, blobsIn, tidMillis, utf8Width

-}

import ConcurrentTask exposing (ConcurrentTask)
import ConcurrentTask.Time
import Dict exposing (Dict)
import Drive.Sync as Sync exposing (Kept)
import Drive.Tree exposing (Kind(..), Node)
import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode
import Service.Space as Space
import Service.Store as Store
import Set exposing (Set)
import Time
import Timestamp


{-| Everything in the Spaces folder as last read: each space (by address), the handles of the
accounts in them (by DID), space types' titles (`""`: none), why the spaces couldn't be listed
the last time, if they couldn't, and when they were read (ms since the epoch).
-}
type alias Snapshot =
    { spaces : Dict String Space
    , handles : Dict String String
    , titles : Dict String String
    , problem : Maybe String
    , readAt : Int
    }


{-| A space, with every repo in it that could be read (by DID), and why some of it couldn't be.
-}
type alias Space =
    { uri : String
    , repos : Dict String Kept
    , problem : Maybe String
    }


{-| The sessions spaces are read with, kept between reads (never saved): a space's own (its
credential from the space's host), by address; and the one each repo is read with, by
`<address> <DID>`.
-}
type alias Sessions =
    Dict String String


{-| What a file in the folder holds: a record, as pretty-printed JSON; or a blob of one, read
from a repo in a space (its chunk is the node's).
-}
type File
    = Record String
    | Blob { space : String, repo : String }


{-| The folder's nodes, the ones that can't be read (why), those some of which can't be (why),
and what each file holds.
-}
type alias View =
    { nodes : List Node
    , held : Dict String String
    , partial : Dict String String
    , files : Dict String File
    }


{-| The folder's node ID. `#` is never in a record key, so it's no record's.
-}
folderId : String
folderId =
    "#spaces"


{-| Whether a node is the Spaces folder, or in it.
-}
contains : String -> Bool
contains id =
    id == folderId || String.startsWith (folderId ++ "/") id


{-| Whether a space belongs in the folder: not ATDrive's own (its drives, which are the drive,
and inboxes, whose invites are pending shares).
-}
isShown : String -> Bool
isShown uri =
    case parts uri of
        Just p ->
            not (String.startsWith "app.atdrive." p.type_)

        Nothing ->
            False


parts : String -> Maybe { authority : String, type_ : String, key : String }
parts uri =
    if String.startsWith "at://" uri then
        case String.split "/" (String.dropLeft 5 uri) of
            [ authority, "space", type_, key ] ->
                if authority == "" || type_ == "" || key == "" then
                    Nothing

                else
                    Just { authority = authority, type_ = type_, key = key }

            _ ->
                Nothing

    else
        Nothing



-- READING


{-| The spaces now: those the account's PDS lists. A repo whose revision hasn't moved since
`previous` is taken from it; the others follow their change feed (or are read again in full).
If the spaces can't be listed, what was read before stays, with why.
-}
update : { did : String } -> Sessions -> Maybe Snapshot -> ConcurrentTask x ( Snapshot, Sessions )
update { did } sessions previous =
    let
        before =
            Maybe.withDefault { spaces = Dict.empty, handles = Dict.empty, titles = Dict.empty, problem = Nothing, readAt = 0 } previous
    in
    Space.listSpaces {}
        |> ConcurrentTask.andThen
            (\listed ->
                listed.spaces
                    |> List.filter (.space >> isShown)
                    |> List.map (readSpace did sessions before)
                    |> ConcurrentTask.batch
                    |> ConcurrentTask.andThen
                        (\read ->
                            let
                                spaces =
                                    Dict.fromList (List.map (\r -> ( r.space.uri, r.space )) read)
                            in
                            ConcurrentTask.map3
                                (\handles titles now ->
                                    ( { spaces = spaces, handles = handles, titles = titles, problem = Nothing, readAt = Time.posixToMillis now }
                                    , List.foldl (\r acc -> Dict.union r.sessions acc) Dict.empty read
                                    )
                                )
                                (handlesOf spaces before.handles)
                                (titlesOf spaces before.titles)
                                ConcurrentTask.Time.now
                        )
            )
        |> ConcurrentTask.onError
            (\error ->
                ConcurrentTask.Time.now
                    |> ConcurrentTask.map (\now -> ( { before | problem = Just (listProblem error), readAt = Time.posixToMillis now }, sessions ))
            )


listProblem : Space.Error -> String
listProblem error =
    case error of
        Space.Network _ ->
            "Your server couldn't be reached just now."

        _ ->
            Sync.describe error


type alias Read =
    { repos : Dict String Kept
    , problem : Maybe String
    , sessions : Sessions
    }


readSpace : String -> Sessions -> Snapshot -> Space.Listed -> ConcurrentTask Space.Error { space : Space, sessions : Sessions }
readSpace did sessions before listed =
    let
        uri =
            listed.space

        previous =
            Dict.get uri before.spaces |> Maybe.map .repos |> Maybe.withDefault Dict.empty
    in
    ConcurrentTask.map2
        (\own others ->
            { space =
                { uri = uri
                , repos = Dict.union own.repos others.repos
                , problem = orElse own.problem others.problem
                }
            , sessions = Dict.union own.sessions others.sessions
            }
        )
        (readOwn did sessions uri listed.repoRev (Dict.get did previous))
        (readOthers did sessions uri (Dict.remove did previous))


{-| The account's own repo in the space, through its own PDS.
-}
readOwn : String -> Sessions -> String -> Maybe String -> Maybe Kept -> ConcurrentTask x Read
readOwn did sessions uri repoRev kept =
    let
        key =
            uri ++ " " ++ did
    in
    case repoRev of
        Nothing ->
            ConcurrentTask.succeed { repos = Dict.empty, problem = Nothing, sessions = Dict.empty }

        Just rev ->
            if Maybe.map .rev kept == Just rev then
                ConcurrentTask.succeed { repos = keep did kept, problem = Nothing, sessions = only key (Dict.get key sessions) }

            else
                (case Dict.get key sessions of
                    Just session ->
                        ConcurrentTask.succeed session

                    Nothing ->
                        Space.openOwn { space = uri } |> ConcurrentTask.map .session
                )
                    |> ConcurrentTask.andThen
                        (\session ->
                            Sync.space { space = uri, repo = did, session = session, kemKey = Nothing, credential = False } kept
                                |> ConcurrentTask.map
                                    (\synced ->
                                        case synced of
                                            Sync.Fresh fresh _ _ ->
                                                { repos = Dict.singleton did fresh, problem = Nothing, sessions = Dict.singleton key session }

                                            Sync.Held held ->
                                                { repos =
                                                    if held.forget then
                                                        Dict.empty

                                                    else
                                                        keep did kept
                                                , problem = Just held.why
                                                , sessions = Dict.singleton key session
                                                }

                                            Sync.Unreachable _ ->
                                                { repos = keep did kept, problem = Nothing, sessions = Dict.singleton key session }
                                    )
                        )
                    |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed { repos = keep did kept, problem = Nothing, sessions = Dict.empty })


{-| Everyone else's repos in the space: who wrote there, from its host with a credential, then
each one's repo at their own PDS. Refused by the host: they go (losing access only removes a
read-only copy), and the space says why. Out of reach: they stay as they were.
-}
readOthers : String -> Sessions -> String -> Dict String Kept -> ConcurrentTask x Read
readOthers did sessions uri previous =
    let
        authority =
            Maybe.map .authority (parts uri) |> Maybe.withDefault ""

        base =
            case Dict.get uri sessions of
                Just session ->
                    ConcurrentTask.succeed session

                Nothing ->
                    Sync.resolve authority
                        |> ConcurrentTask.mapError (\_ -> Space.Network { message = "its owner's server isn't known" })
                        |> ConcurrentTask.andThen (\them -> Space.connect { space = uri, pds = them.pds, delegated = Just True })
                        |> ConcurrentTask.map .session
    in
    base
        |> ConcurrentTask.andThen
            (\session ->
                Space.listWriters { session = session }
                    |> ConcurrentTask.andThen
                        (\{ writers } ->
                            writers
                                |> List.filter (\w -> w.did /= did)
                                |> List.map (readWriter sessions uri session previous)
                                |> ConcurrentTask.batch
                        )
                    |> ConcurrentTask.map
                        (\read ->
                            { repos = read |> List.filterMap (\r -> Maybe.map (Tuple.pair r.did) r.kept) |> Dict.fromList
                            , problem = Nothing
                            , sessions =
                                read
                                    |> List.filterMap (\r -> Maybe.map (Tuple.pair (uri ++ " " ++ r.did)) r.session)
                                    |> Dict.fromList
                                    |> Dict.insert uri session
                            }
                        )
            )
        |> ConcurrentTask.onError
            (\error ->
                ConcurrentTask.succeed
                    (case error of
                        Space.Network _ ->
                            { repos = previous, problem = Nothing, sessions = only uri (Dict.get uri sessions) }

                        Space.Failed _ ->
                            { repos = previous, problem = Nothing, sessions = only uri (Dict.get uri sessions) }

                        _ ->
                            { repos = Dict.empty, problem = Just (Sync.describe error), sessions = Dict.empty }
                    )
            )


{-| One writer's repo, at their own PDS: as before if its revision hasn't moved.
-}
readWriter : Sessions -> String -> String -> Dict String Kept -> Space.Writer -> ConcurrentTask x { did : String, kept : Maybe Kept, session : Maybe String }
readWriter sessions uri base previous writer =
    let
        kept =
            Dict.get writer.did previous

        key =
            uri ++ " " ++ writer.did
    in
    if Maybe.map .rev kept == Just writer.rev then
        ConcurrentTask.succeed { did = writer.did, kept = kept, session = Dict.get key sessions }

    else
        Sync.resolve writer.did
            |> ConcurrentTask.andThen
                (\them ->
                    (case Dict.get key sessions of
                        Just session ->
                            ConcurrentTask.succeed session

                        Nothing ->
                            Space.via { session = base, pds = them.pds } |> ConcurrentTask.map .session
                    )
                        |> ConcurrentTask.andThen
                            (\session ->
                                Sync.space { space = uri, repo = writer.did, session = session, kemKey = them.kemKey, credential = True } kept
                                    |> ConcurrentTask.map
                                        (\synced ->
                                            { did = writer.did
                                            , kept =
                                                case synced of
                                                    Sync.Fresh fresh _ _ ->
                                                        Just fresh

                                                    Sync.Held _ ->
                                                        -- Gone, or not for this account.
                                                        Nothing

                                                    Sync.Unreachable _ ->
                                                        kept
                                            , session = Just session
                                            }
                                        )
                            )
                )
            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed { did = writer.did, kept = kept, session = Nothing })


{-| The handles of everyone in the spaces (where they're verified): those known kept, the rest
looked up.
-}
handlesOf : Dict String Space -> Dict String String -> ConcurrentTask x (Dict String String)
handlesOf spaces known =
    let
        dids =
            Dict.values spaces
                |> List.concatMap (\s -> (Maybe.map .authority (parts s.uri) |> Maybe.withDefault "") :: Dict.keys s.repos)
                |> List.filter ((/=) "")
                |> Set.fromList
                |> Set.toList
    in
    dids
        |> List.map
            (\did ->
                case Dict.get did known of
                    Just handle ->
                        ConcurrentTask.succeed (Just ( did, handle ))

                    Nothing ->
                        Sync.resolve did
                            |> ConcurrentTask.map
                                (\them ->
                                    if them.handleVerified then
                                        Maybe.map (Tuple.pair did) them.handle

                                    else
                                        Nothing
                                )
                            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map (List.filterMap identity >> Dict.fromList)


{-| Space types' titles, from their declarations: each looked up once (`""`: it has none).
-}
titlesOf : Dict String Space -> Dict String String -> ConcurrentTask x (Dict String String)
titlesOf spaces known =
    Dict.values spaces
        |> List.filterMap (.uri >> parts >> Maybe.map .type_)
        |> Set.fromList
        |> Set.toList
        |> List.map
            (\type_ ->
                case Dict.get type_ known of
                    Just title ->
                        ConcurrentTask.succeed (Just ( type_, title ))

                    Nothing ->
                        Space.typeTitle { nsid = type_ }
                            |> ConcurrentTask.map (\r -> Just ( type_, Maybe.withDefault "" r.title ))
                            |> ConcurrentTask.onError (\_ -> ConcurrentTask.succeed Nothing)
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map (List.filterMap identity >> Dict.fromList)


keep : String -> Maybe Kept -> Dict String Kept
keep did kept =
    Maybe.map (Dict.singleton did) kept |> Maybe.withDefault Dict.empty


only : String -> Maybe String -> Sessions
only key session =
    Maybe.map (Dict.singleton key) session |> Maybe.withDefault Dict.empty


orElse : Maybe a -> Maybe a -> Maybe a
orElse fallback first =
    case first of
        Just _ ->
            first

        Nothing ->
            fallback



-- AS FILES


{-| The folder, named `name`, for the account `did`: its nodes (IDs under `folderId`), what
can't be read, and what each file holds.

  - An app's folder is its space type's title, else the last part of its domain, capitalized
    (`Bulletin` for `my.bulletin.board`).
  - A space is its key, after its owner's handle if it's someone else's.
  - A record type is named without the space type's domain (`note` for `my.bulletin.note`), or
    in full if it's from another domain.
  - Records are pretty-printed JSON as stored; the blobs a record references are beside it, in
    `<record>.blobs`. Other people's start with their handle (DID if it isn't known), so they
    sort together.
  - A space that can't be read says why: held, if nothing of it could be; otherwise what could
    be is shown, and the space is `partial`.
  - A record's date is its `createdAt`, else its key's time if that's a TID; a folder's, the
    newest of what's in it.

-}
view : { did : String, name : String } -> Snapshot -> View
view { did, name } snapshot =
    let
        person repo =
            "@" ++ (Dict.get repo snapshot.handles |> Maybe.withDefault repo)

        spaces =
            Dict.values snapshot.spaces
                |> List.filterMap (\s -> Maybe.map (Tuple.pair s) (parts s.uri))

        apps =
            appNames (spaces |> List.map (Tuple.second >> .type_) |> Set.fromList) snapshot.titles

        id local =
            folderId ++ "/" ++ local

        folder nodeId parent nodeName =
            { id = nodeId, name = nodeName, parent = Just parent, kind = Folder, size = Nothing, sha256 = Nothing, createdAt = Nothing, modifiedAt = Nothing, chunks = [], mount = Nothing }

        spaceItems ( space, p ) =
            let
                app =
                    id ("t|" ++ p.type_)

                spaceId =
                    id ("s|" ++ space.uri)

                spaceName =
                    if p.authority == did then
                        p.key

                    else
                        person p.authority ++ " " ++ p.key

                records =
                    Dict.values space.repos
                        |> List.concatMap (\repo -> List.map (Tuple.pair repo.repo) repo.records)
            in
            { nodes =
                ( folder app folderId (Dict.get p.type_ apps |> Maybe.withDefault p.type_), Nothing )
                    :: ( folder spaceId app spaceName, Nothing )
                    :: List.concatMap (recordItems space.uri p.type_ spaceId) records
            , held =
                case space.problem of
                    Just why ->
                        if List.isEmpty records then
                            [ ( spaceId, why ) ]

                        else
                            []

                    Nothing ->
                        []
            , partial =
                case space.problem of
                    Just why ->
                        if List.isEmpty records then
                            []

                        else
                            [ ( spaceId, why ) ]

                    Nothing ->
                        []
            }

        recordItems uri type_ spaceId ( repo, record ) =
            let
                collection =
                    id ("c|" ++ uri ++ "|" ++ record.collection)

                base =
                    uri ++ "|" ++ repo ++ "|" ++ record.collection ++ "|" ++ record.rkey

                prefix =
                    if repo == did then
                        ""

                    else
                        person repo ++ " "

                date =
                    dateOf record

                json =
                    Encode.encode 2 record.value

                blobs =
                    blobsIn record.value

                file nodeId nodeName size chunks content =
                    ( { id = nodeId, name = nodeName, parent = Nothing, kind = File, size = Just size, sha256 = Nothing, createdAt = date, modifiedAt = date, chunks = chunks, mount = Nothing }
                    , content
                    )

                blobFolder =
                    id ("b|" ++ base)
            in
            ( folder collection spaceId (shortName record.collection type_), Nothing )
                :: Tuple.mapFirst (\n -> { n | parent = Just collection }) (file (id ("r|" ++ base)) (prefix ++ record.rkey ++ ".json") (utf8Width json) [] (Just (Record json)))
                :: (if List.isEmpty blobs then
                        []

                    else
                        ( folder blobFolder collection (prefix ++ record.rkey ++ ".blobs"), Nothing )
                            :: List.map
                                (\b ->
                                    file (id ("f|" ++ base ++ "|" ++ b.cid))
                                        (b.cid ++ "." ++ fileExtension b.mimeType)
                                        b.size
                                        [ { cid = b.cid, size = b.size, id = Nothing } ]
                                        (Just (Blob { space = uri, repo = repo }))
                                        |> Tuple.mapFirst (\n -> { n | parent = Just blobFolder })
                                )
                                blobs
                   )

        items =
            List.map spaceItems spaces

        -- A node of each ID (a record type's folder comes once for each of its records).
        entries =
            items
                |> List.concatMap .nodes
                |> List.map
                    (\entry ->
                        case entry of
                            ( n, content ) ->
                                ( n.id, ( n, content ) )
                    )
                |> Dict.fromList

        plain =
            Dict.values entries |> List.map Tuple.first

        newest =
            newestDates plain

        dated n =
            if n.kind == Folder then
                let
                    at =
                        Dict.get n.id newest
                in
                { n | createdAt = at }

            else
                n

        root =
            { id = folderId, name = name, parent = Nothing, kind = Folder, size = Nothing, sha256 = Nothing, createdAt = Dict.get folderId newest, modifiedAt = Nothing, chunks = [], mount = Nothing }
    in
    { nodes = root :: List.map dated plain
    , held =
        Dict.fromList
            ((case ( snapshot.problem, Dict.isEmpty snapshot.spaces ) of
                ( Just why, True ) ->
                    [ ( folderId, why ) ]

                _ ->
                    []
             )
                ++ List.concatMap .held items
            )
    , partial = Dict.fromList (List.concatMap .partial items)
    , files =
        Dict.values entries
            |> List.filterMap (\( n, content ) -> Maybe.map (Tuple.pair n.id) content)
            |> Dict.fromList
    }


{-| Each folder's newest date, from the files inside it at any depth.
-}
newestDates : List Node -> Dict String String
newestDates nodes =
    let
        byId =
            Dict.fromList (List.map (\n -> ( n.id, n )) nodes)

        up date parent acc =
            case parent of
                Just p ->
                    let
                        later =
                            case Dict.get p acc of
                                Just known ->
                                    known < date

                                Nothing ->
                                    True
                    in
                    up date
                        (Dict.get p byId |> Maybe.andThen .parent)
                        (if later then
                            Dict.insert p date acc

                         else
                            acc
                        )

                Nothing ->
                    acc
    in
    -- ISO dates in UTC (`Timestamp.toIso`) sort as they read.
    List.foldl
        (\n acc ->
            case ( n.kind, n.createdAt ) of
                ( File, Just date ) ->
                    up date n.parent acc

                _ ->
                    acc
        )
        Dict.empty
        nodes


{-| When a record was made: its `createdAt`, else its key's time if that's a TID.
-}
dateOf : Store.Record -> Maybe String
dateOf record =
    case Decode.decodeValue (Decode.field "createdAt" Decode.string) record.value |> Result.toMaybe |> Maybe.andThen Timestamp.parse of
        Just time ->
            Just (Timestamp.toIso time)

        Nothing ->
            tidMillis record.rkey |> Maybe.map (Time.millisToPosix >> Timestamp.toIso)


{-| A TID's time (ms since the epoch): 13 characters of base32-sortable, the top bit zero, then
53 bits of microseconds and 10 of clock ID.
-}
tidMillis : String -> Maybe Int
tidMillis rkey =
    let
        alphabet =
            "234567abcdefghijklmnopqrstuvwxyz"

        digit c =
            String.indexes (String.fromChar c) alphabet |> List.head
    in
    if String.length rkey /= 13 || not (String.contains (String.left 1 rkey) "234567abcdefghij") then
        Nothing

    else
        String.left 11 rkey
            |> String.toList
            |> List.foldl (\c acc -> Maybe.map2 (\d a -> a * 32 + d) (digit c) acc) (Just 0)
            |> Maybe.andThen
                (\micros ->
                    if String.all (\c -> digit c /= Nothing) rkey then
                        -- Not `//`, which works in 32 bits.
                        Just (floor (toFloat micros / 1000))

                    else
                        Nothing
                )


{-| How many bytes a string is in UTF-8.
-}
utf8Width : String -> Int
utf8Width =
    String.foldl
        (\c n ->
            let
                code =
                    Char.toCode c
            in
            n
                + (if code < 0x80 then
                    1

                   else if code < 0x0800 then
                    2

                   else if code < 0x00010000 then
                    3

                   else
                    4
                  )
        )
        0



-- NAMES


{-| Each space type's folder: its title, else the app's name from its NSID
(`my.bulletin.board` → `Bulletin`). Types that would share a name get their last segment too
(`Bulletin (board)`), or failing that their whole NSID, dots as spaces.
-}
appNames : Set String -> Dict String String -> Dict String String
appNames types titles =
    let
        base =
            Set.toList types
                |> List.map
                    (\type_ ->
                        ( type_
                        , case Dict.get type_ titles |> Maybe.map (String.trim >> String.replace "/" "∕") of
                            Just title ->
                                if title == "" then
                                    appName type_

                                else
                                    title

                            Nothing ->
                                appName type_
                        )
                    )
                |> Dict.fromList

        baseOf type_ =
            Dict.get type_ base |> Maybe.withDefault type_

        clashing names =
            let
                counts =
                    Dict.values names |> List.foldl (\n acc -> Dict.update n (Maybe.withDefault 0 >> (+) 1 >> Just) acc) Dict.empty
            in
            Dict.toList names
                |> List.filter (\( _, n ) -> (Dict.get n counts |> Maybe.withDefault 0) > 1)
                |> List.map Tuple.first

        rename f names =
            List.foldl (\type_ acc -> Dict.insert type_ (baseOf type_ ++ " (" ++ f type_ ++ ")") acc) names (clashing names)
    in
    base
        |> rename (String.split "." >> List.reverse >> List.head >> Maybe.withDefault "")
        |> rename (String.replace "." " ")


{-| An app's name from a space type's NSID: the last part of its domain, capitalized
(`my.bulletin.board` → `Bulletin`).
-}
appName : String -> String
appName nsid =
    case String.split "." nsid |> List.reverse of
        _ :: label :: _ ->
            String.toUpper (String.left 1 label) ++ String.dropLeft 1 label

        _ ->
            nsid


{-| A record type's folder in a space of `type_`: without the type's authority if it shares it
(`my.bulletin.note` → `note`), else in full.
-}
shortName : String -> String -> String
shortName collection type_ =
    let
        authority =
            (String.split "." type_ |> List.reverse |> List.drop 1 |> List.reverse |> String.join ".") ++ "."
    in
    if String.startsWith authority collection && String.length collection > String.length authority then
        String.dropLeft (String.length authority) collection

    else
        collection


{-| The blobs a record references (`{"$type": "blob", "ref": {"$link": cid}, "size": …}`), each
once. One without a size isn't served: its chunk couldn't be planned.
-}
blobsIn : Decode.Value -> List { cid : String, mimeType : Maybe String, size : Int }
blobsIn value =
    let
        blob =
            Decode.map4 (\t cid mimeType size -> ( t, { cid = cid, mimeType = mimeType, size = size } ))
                (Decode.field "$type" Decode.string)
                (Decode.at [ "ref", "$link" ] Decode.string)
                (Decode.maybe (Decode.field "mimeType" Decode.string))
                (Decode.field "size" Decode.int)

        walk v ( seen, found ) =
            case Decode.decodeValue blob v of
                Ok ( "blob", b ) ->
                    if Set.member b.cid seen then
                        ( seen, found )

                    else
                        ( Set.insert b.cid seen, b :: found )

                _ ->
                    case Decode.decodeValue (Decode.keyValuePairs Decode.value) v of
                        Ok fields ->
                            List.foldl (Tuple.second >> walk) ( seen, found ) (List.sortBy Tuple.first fields)

                        Err _ ->
                            case Decode.decodeValue (Decode.list Decode.value) v of
                                Ok values ->
                                    List.foldl walk ( seen, found ) values

                                Err _ ->
                                    ( seen, found )
    in
    walk value ( Set.empty, [] ) |> Tuple.second |> List.reverse


fileExtension : Maybe String -> String
fileExtension mimeType =
    let
        known =
            Dict.fromList
                [ ( "image/jpeg", "jpg" )
                , ( "image/png", "png" )
                , ( "image/gif", "gif" )
                , ( "image/webp", "webp" )
                , ( "image/heic", "heic" )
                , ( "image/avif", "avif" )
                , ( "image/svg+xml", "svg" )
                , ( "video/mp4", "mp4" )
                , ( "video/quicktime", "mov" )
                , ( "video/webm", "webm" )
                , ( "audio/mpeg", "mp3" )
                , ( "audio/mp4", "m4a" )
                , ( "audio/ogg", "ogg" )
                , ( "audio/wav", "wav" )
                , ( "application/pdf", "pdf" )
                , ( "text/plain", "txt" )
                , ( "text/markdown", "md" )
                , ( "text/html", "html" )
                , ( "text/csv", "csv" )
                , ( "application/json", "json" )
                , ( "application/zip", "zip" )
                ]
    in
    mimeType
        |> Maybe.andThen (String.split ";" >> List.head)
        |> Maybe.map (String.trim >> String.toLower)
        |> Maybe.andThen (\t -> Dict.get t known)
        |> Maybe.withDefault "bin"



-- KEEPING IT


{-| As the local database keeps it (the sessions aren't: they're made again).
-}
encode : Snapshot -> Encode.Value
encode snapshot =
    Encode.object
        [ ( "spaces"
          , Encode.list
                (\s ->
                    Encode.object
                        [ ( "uri", Encode.string s.uri )
                        , ( "repos", Encode.list Store.encodeSpace (Dict.values s.repos) )
                        , ( "problem", Maybe.map Encode.string s.problem |> Maybe.withDefault Encode.null )
                        ]
                )
                (Dict.values snapshot.spaces)
          )
        , ( "handles", Encode.dict identity Encode.string snapshot.handles )
        , ( "titles", Encode.dict identity Encode.string snapshot.titles )
        , ( "problem", Maybe.map Encode.string snapshot.problem |> Maybe.withDefault Encode.null )
        , ( "readAt", Encode.int snapshot.readAt )
        ]


decoder : Decoder Snapshot
decoder =
    Decode.map5 Snapshot
        (Decode.field "spaces"
            (Decode.list
                (Decode.map3 Space
                    (Decode.field "uri" Decode.string)
                    (Decode.field "repos" (Decode.list Store.spaceDecoder |> Decode.map (List.map (\k -> ( k.repo, k )) >> Dict.fromList)))
                    (Decode.field "problem" (Decode.nullable Decode.string))
                )
                |> Decode.map (List.map (\s -> ( s.uri, s )) >> Dict.fromList)
            )
        )
        (Decode.field "handles" (Decode.dict Decode.string))
        (Decode.field "titles" (Decode.dict Decode.string))
        (Decode.field "problem" (Decode.nullable Decode.string))
        (Decode.field "readAt" Decode.int)
