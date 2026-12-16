module Drive.Records exposing
    ( Stored, Settings
    , readSettings, readNodes, readValue, find
    , settingsKey, validName
    )

{-| The one place stored records become a drive's values (`StoredRecords` in the Swift client):
plain or sealed, read as `Drive.Readable` decides, opened by the crypto service.

@docs Stored, Settings
@docs readSettings, readNodes, readValue, find
@docs settingsKey, validName

-}

import Codec exposing (Blob)
import ConcurrentTask exposing (ConcurrentTask)
import Dict exposing (Dict)
import Drive.Readable as Readable exposing (Decision(..), Keys, Reason(..))
import Drive.Tree as Tree exposing (Chunk, Kind(..))
import Json.Decode as Decode exposing (Decoder)
import Lexicon.Defs exposing (SealedValue)
import Lexicon.Node
import Lexicon.Settings
import Service.Crypto as Crypto
import Service.Space


type alias Stored =
    Service.Space.StoredRecord


{-| A drive's settings, as read.
-}
type alias Settings =
    Lexicon.Settings.Settings


settingsKey : String
settingsKey =
    "self"


{-| The record at `collection`/`rkey`, if the listing has it.
-}
find : String -> String -> List Stored -> Maybe Stored
find collection rkey =
    List.filter (\r -> r.collection == collection && r.rkey == rkey) >> List.head



-- READING A RECORD


{-| What every stored record has beside its payload: the blob refs, and the sealed value if it's
sealed.
-}
type alias Outer =
    { sealed : Maybe SealedValue
    , chunks : Maybe (List Blob)
    }


outerDecoder : Decoder Outer
outerDecoder =
    Decode.map2 Outer
        (Codec.optionalField "sealed" Lexicon.Defs.sealedValueDecoder)
        (Codec.optionalField "chunks" (Decode.list Codec.blobDecoder))


{-| A record's payload (its fields, opened if sealed) and the blob refs beside it. Never fails:
a record that can't be read is an `Err` with the reason, for the caller to keep apart.
-}
readPayload : Keys -> String -> Decoder a -> Stored -> ConcurrentTask x (Result Reason ( a, Maybe (List Blob) ))
readPayload keys space decoder stored =
    readPayloads keys space decoder [ stored ]
        |> ConcurrentTask.map (List.head >> Maybe.withDefault (Err NewerFormat))


{-| A record read here, or to be opened by the crypto service.
-}
type Step
    = Ready (Result Reason ( Decode.Value, Maybe (List Blob) ))
    | ToOpen Outer Crypto.Sealed


{-| `readPayload` for many records, in order: the sealed ones are opened in one call to the
crypto service, not one each (a drive of 50,000 sealed records took seconds longer that way).
-}
readPayloads : Keys -> String -> Decoder a -> List Stored -> ConcurrentTask x (List (Result Reason ( a, Maybe (List Blob) )))
readPayloads keys space decoder records =
    let
        step stored =
            case Decode.decodeValue outerDecoder stored.value of
                Err _ ->
                    Ready (Err NewerFormat)

                Ok outer ->
                    case ( Readable.decide keys (Maybe.map .keyID outer.sealed), outer.sealed ) of
                        ( ReadPlain, _ ) ->
                            Ready (Ok ( stored.value, outer.chunks ))

                        ( OpenWith handle, Just sealed ) ->
                            ToOpen outer
                                { keyring = handle
                                , sealed = { keyID = sealed.keyID, sealed = sealed.sealed }
                                , collection = stored.collection
                                , rkey = stored.rkey
                                }

                        ( OpenWith _, Nothing ) ->
                            Ready (Err NewerFormat)

                        ( Unreadable reason, _ ) ->
                            Ready (Err reason)

        steps =
            List.map step records

        toOpen =
            List.filterMap
                (\s ->
                    case s of
                        ToOpen _ sealed ->
                            Just sealed

                        Ready _ ->
                            Nothing
                )
                steps

        -- Authentic (or plain) but not understood: written by a newer version.
        decodePayload ( value, chunks ) =
            case Decode.decodeValue decoder value of
                Ok payload ->
                    Ok ( payload, chunks )

                Err _ ->
                    Err NewerFormat

        opened outer unsealed =
            case unsealed of
                Crypto.Opened { value } ->
                    Ok ( value, outer.chunks )

                Crypto.Failed { error } ->
                    Err
                        (case error of
                            Crypto.UnknownKey ->
                                MissingKey

                            Crypto.AuthenticationFailed ->
                                Tampered

                            Crypto.Malformed ->
                                NewerFormat
                        )

        join remaining unsealed done =
            case remaining of
                [] ->
                    List.reverse done

                (Ready result) :: rest ->
                    join rest unsealed (Result.andThen decodePayload result :: done)

                (ToOpen outer _) :: rest ->
                    case unsealed of
                        u :: more ->
                            join rest more (Result.andThen decodePayload (opened outer u) :: done)

                        [] ->
                            join rest [] (Err NewerFormat :: done)
    in
    (if List.isEmpty toOpen then
        ConcurrentTask.succeed []

     else
        Crypto.unsealMany { space = space, records = toOpen }
    )
        |> ConcurrentTask.map (\unsealed -> join steps unsealed [])



-- SETTINGS


{-| The drive's settings, as `keys` read them.
-}
readSettings : Keys -> String -> Stored -> ConcurrentTask x (Result Reason Settings)
readSettings keys space stored =
    readPayload keys space Lexicon.Settings.settingsDecoder stored
        |> ConcurrentTask.map (Result.map Tuple.first)


{-| Any other record's value, plain or sealed as the keys say.
-}
readValue : Keys -> String -> Decoder a -> Stored -> ConcurrentTask x (Result Reason a)
readValue keys space decoder stored =
    readPayload keys space decoder stored
        |> ConcurrentTask.map (Result.map Tuple.first)



-- NODES


{-| Every node record in a listing, as nodes or as unreadable records. `chunks` records (from the
same listing) hold the rest of chunk lists too long for one record.
-}
readNodes : Keys -> String -> List Stored -> ConcurrentTask x ( List Tree.Node, List Tree.Unreadable )
readNodes keys space records =
    let
        continuations =
            records
                |> List.filter (\r -> r.collection == "app.atdrive.chunks")
                |> List.map (\r -> ( r.rkey, r ))
                |> Dict.fromList

        nodeRecords =
            List.filter (\r -> r.collection == "app.atdrive.node") records

        unreadable stored reason =
            { id = stored.rkey, reason = Readable.reasonText reason }
    in
    readPayloads keys space Lexicon.Node.nodeDecoder nodeRecords
        |> ConcurrentTask.andThen
            (\payloads ->
                let
                    read =
                        List.map2 (\stored payload -> ( stored, Result.andThen (toNode stored.rkey) payload )) nodeRecords payloads

                    -- Read now, or (a long chunk list) once its continuations are.
                    ( nodes, failed ) =
                        List.foldr
                            (\( stored, result ) ( ns, fs ) ->
                                case result of
                                    Ok ( node, Nothing ) ->
                                        ( node :: ns, fs )

                                    Err reason ->
                                        ( ns, unreadable stored reason :: fs )

                                    Ok ( _, Just _ ) ->
                                        ( ns, fs )
                            )
                            ( [], [] )
                            read
                in
                read
                    |> List.filterMap
                        (\( stored, result ) ->
                            case result of
                                Ok ( node, Just continued ) ->
                                    readContinuations keys space continuations continued
                                        |> ConcurrentTask.map
                                            (Result.map (\chunks -> { node | chunks = chunks })
                                                >> Result.mapError (unreadable stored)
                                            )
                                        |> Just

                                _ ->
                                    Nothing
                        )
                    |> ConcurrentTask.batch
                    |> ConcurrentTask.map
                        (\more ->
                            ( nodes ++ List.filterMap Result.toMaybe more
                            , failed
                                ++ List.filterMap
                                    (\r ->
                                        case r of
                                            Err e ->
                                                Just e

                                            Ok _ ->
                                                Nothing
                                    )
                                    more
                            )
                        )
            )


type alias Continued =
    { holder : String
    , first : Int
    , count : Int
    }


{-| A node from its payload and blob refs, and where its chunk list continues if it does.
-}
toNode : String -> ( Lexicon.Node.Node, Maybe (List Blob) ) -> Result Reason ( Tree.Node, Maybe Continued )
toNode id ( payload, blobs ) =
    case ( payload.name, payload.kind |> Maybe.andThen Tree.kindFromString ) of
        ( Just name, Just kind ) ->
            if not (validName name) then
                Err InvalidName

            else if kind == Mount && payload.mount == Nothing then
                Err Tampered

            else
                let
                    continued =
                        case ( kind, payload.continuations ) of
                            ( File, Just count ) ->
                                if count > 0 then
                                    Just count

                                else
                                    Nothing

                            _ ->
                                Nothing

                    node chunks =
                        { id = id
                        , name = name
                        , parent = payload.parent
                        , kind = kind
                        , size = payload.size
                        , sha256 = payload.sha256
                        , createdAt = payload.createdAt
                        , modifiedAt = payload.modifiedAt
                        , chunks = chunks
                        , mount =
                            Maybe.map
                                (\m ->
                                    { space = m.space
                                    , keyring = Maybe.withDefault [] m.keyring
                                    , linkKey = m.linkKey
                                    , encrypted = m.encrypted == Just True || m.linkKey /= Nothing || m.keyring /= Nothing
                                    }
                                )
                                payload.mount
                        }
                in
                case continued of
                    Just count ->
                        case ( blobs, payload.contentsFrom ) of
                            ( Nothing, Just holder ) ->
                                Ok
                                    ( node []
                                    , Just
                                        { holder = holder
                                        , first = max 1 (Maybe.withDefault 1 payload.continuationsFrom)
                                        , count = count
                                        }
                                    )

                            _ ->
                                Err Tampered

                    Nothing ->
                        pair blobs payload.chunkIDs
                            |> Result.map (\chunks -> ( node chunks, Nothing ))

        _ ->
            Err NewerFormat


{-| Blob refs and chunk IDs, which come in equal numbers if there are IDs at all.
-}
pair : Maybe (List Blob) -> Maybe (List String) -> Result Reason (List Chunk)
pair blobs ids =
    case ( blobs, ids ) of
        ( Nothing, Nothing ) ->
            Ok []

        ( Just bs, Nothing ) ->
            Ok (List.map (\b -> { cid = b.cid, size = b.size, id = Nothing }) bs)

        ( Just bs, Just is ) ->
            if List.length bs == List.length is then
                Ok (List.map2 (\b i -> { cid = b.cid, size = b.size, id = Just i }) bs is)

            else
                Err Tampered

        ( Nothing, Just _ ) ->
            Err Tampered


{-| The rest of a chunk list: `chunks` records `<holder>-<n>`, each read as any record is.
-}
readContinuations : Keys -> String -> Dict String Stored -> Continued -> ConcurrentTask x (Result Reason (List Chunk))
readContinuations keys space continuations continued =
    List.range continued.first (continued.first + continued.count - 1)
        |> List.map
            (\n ->
                case Dict.get (continued.holder ++ "-" ++ String.fromInt n) continuations of
                    Nothing ->
                        ConcurrentTask.succeed (Err Incomplete)

                    Just stored ->
                        -- The lexicon requires `chunks`, but a sealed record keeps them outside its
                        -- payload: only the IDs are read from it.
                        readPayload keys space (Codec.optionalField "chunkIDs" (Decode.list Decode.string)) stored
                            |> ConcurrentTask.map
                                (Result.andThen (\( chunkIDs, blobs ) -> pair blobs chunkIDs))
            )
        |> ConcurrentTask.batch
        |> ConcurrentTask.map
            (List.foldr (Result.map2 (++)) (Ok []))


{-| A name a folder can hold (`DrivePath.validate`).
-}
validName : String -> Bool
validName name =
    not (String.isEmpty name)
        && (name /= ".")
        && (name /= "..")
        && not (String.contains "/" name)
        && not (String.contains "\u{0000}" name)
        && (utf8Length name <= 255)


utf8Length : String -> Int
utf8Length =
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
