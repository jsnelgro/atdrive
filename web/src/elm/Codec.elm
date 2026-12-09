module Codec exposing
    ( Blob, Bytes
    , andMap, optionalField, optionalPair, encodeNullable
    , blobDecoder, encodeBlob, bytesDecoder, encodeBytes, cidLinkDecoder, encodeCidLink
    )

{-| What generated code (web/generated/elm) builds on: decoding records field by field, optional
fields, and atproto's JSON forms for bytes, blobs and CID links.

@docs Blob, Bytes
@docs andMap, optionalField, optionalPair, encodeNullable
@docs blobDecoder, encodeBlob, bytesDecoder, encodeBytes, cidLinkDecoder, encodeCidLink

-}

import Json.Decode as Decode exposing (Decoder)
import Json.Encode as Encode


{-| Raw bytes, as atproto JSON writes them (`{"$bytes": "<base64>"}`): the base64 text, standard
alphabet without padding. Elm never looks inside; TypeScript services take and return this form.
-}
type alias Bytes =
    String


{-| A blob reference: its CID, MIME type and size in bytes.
-}
type alias Blob =
    { cid : String
    , mimeType : String
    , size : Int
    }


{-| Decode a record field by field: `Decode.succeed Record |> andMap a |> andMap b`.
-}
andMap : Decoder a -> Decoder (a -> b) -> Decoder b
andMap =
    Decode.map2 (|>)


{-| A field that may be missing (or null): `Nothing` then. A field that's there has to decode,
unlike `Decode.maybe`, which would hide a malformed value as a missing one.
-}
optionalField : String -> Decoder a -> Decoder (Maybe a)
optionalField name decoder =
    Decode.value
        |> Decode.andThen
            (\value ->
                case Decode.decodeValue (Decode.field name Decode.value) value of
                    Ok field ->
                        if field == Encode.null then
                            Decode.succeed Nothing

                        else
                            Decode.field name (Decode.map Just decoder)

                    Err _ ->
                        Decode.succeed Nothing
            )


{-| A field to write only when there's a value.
-}
optionalPair : String -> (a -> Encode.Value) -> Maybe a -> Maybe ( String, Encode.Value )
optionalPair name encode =
    Maybe.map (\value -> ( name, encode value ))


{-| `null` for `Nothing`.
-}
encodeNullable : (a -> Encode.Value) -> Maybe a -> Encode.Value
encodeNullable encode =
    Maybe.map encode >> Maybe.withDefault Encode.null


{-| `{"$bytes": "<base64>"}`.
-}
bytesDecoder : Decoder Bytes
bytesDecoder =
    Decode.field "$bytes" Decode.string


encodeBytes : Bytes -> Encode.Value
encodeBytes bytes =
    Encode.object [ ( "$bytes", Encode.string bytes ) ]


{-| `{"$link": "<cid>"}`.
-}
cidLinkDecoder : Decoder String
cidLinkDecoder =
    Decode.field "$link" Decode.string


encodeCidLink : String -> Encode.Value
encodeCidLink cid =
    Encode.object [ ( "$link", Encode.string cid ) ]


{-| `{"$type": "blob", "ref": {"$link": cid}, "mimeType", "size"}`, or the legacy form
`{"cid", "mimeType"}` (size unknown: 0).
-}
blobDecoder : Decoder Blob
blobDecoder =
    Decode.oneOf
        [ Decode.map3 Blob
            (Decode.field "ref" cidLinkDecoder)
            (Decode.field "mimeType" Decode.string)
            (Decode.field "size" Decode.int)
        , Decode.map3 Blob
            (Decode.field "cid" Decode.string)
            (Decode.field "mimeType" Decode.string)
            (Decode.succeed 0)
        ]


encodeBlob : Blob -> Encode.Value
encodeBlob blob =
    Encode.object
        [ ( "$type", Encode.string "blob" )
        , ( "ref", encodeCidLink blob.cid )
        , ( "mimeType", Encode.string blob.mimeType )
        , ( "size", Encode.int blob.size )
        ]
