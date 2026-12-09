module Drive.Readable exposing
    ( Keys, Keyring, Decision(..), Reason(..)
    , plainDrive, decide, reasonText
    )

{-| Which records a client reads, and with which keys: docs/FORMAT.md, "Plain and sealed
records" (`StoredRecords.unseal` and `DriveKeys` in the Swift client).

| Record | Plain drive | Encrypted drive |
| --------------------------------------- | ----------- | ---------------------------------------- |
| Plain | yes | only while `converting` |
| Sealed with a key in the drive's keyring | (none) | yes |
| Sealed with a key in `retiredKeys` | yes | only while `converting` or `rotating` |
| Sealed with a key in `formerKeys` | (none) | unreadable (`FormerKey`) |
| Sealed with any other key | unreadable | unreadable |

A record that can't be read is never treated as deleted.

@docs Keys, Keyring, Decision, Reason
@docs plainDrive, decide, reasonText

-}


{-| A keyring the crypto service holds (its handle), and the IDs of its keys.
-}
type alias Keyring =
    { handle : String
    , ids : List String
    }


{-| How a drive reads its records: its mode (from the settings' form), the keys this client
holds, and what the settings say about them.
-}
type alias Keys =
    { encrypted : Bool
    , keyring : Maybe Keyring
    , retired : Maybe Keyring
    , former : List String
    , converting : Bool
    , rotating : Bool
    }


{-| A plain drive with no retired keys.
-}
plainDrive : Keys
plainDrive =
    { encrypted = False
    , keyring = Nothing
    , retired = Nothing
    , former = []
    , converting = False
    , rotating = False
    }


{-| What to do with a record.
-}
type Decision
    = ReadPlain
    | OpenWith String
    | Unreadable Reason


{-| Why a record can't be read (`DriveTree.Reason` in the Swift client).
-}
type Reason
    = NewerFormat
    | InvalidName
    | MissingKey
    | Tampered
    | NotSealed
    | FormerKey
    | Incomplete


{-| What to do with a record: `Nothing` if it's plain, or the key ID it's sealed with.
-}
decide : Keys -> Maybe String -> Decision
decide keys sealedWith =
    case sealedWith of
        Nothing ->
            if not keys.encrypted || keys.converting then
                ReadPlain

            else
                Unreadable NotSealed

        Just keyID ->
            case ( holding keyID keys.keyring, holding keyID keys.retired ) of
                ( Just handle, _ ) ->
                    OpenWith handle

                ( Nothing, Just handle ) ->
                    if not keys.encrypted || keys.converting || keys.rotating then
                        OpenWith handle

                    else
                        Unreadable NotSealed

                ( Nothing, Nothing ) ->
                    if List.member keyID keys.former then
                        Unreadable FormerKey

                    else
                        Unreadable MissingKey


holding : String -> Maybe Keyring -> Maybe String
holding keyID =
    Maybe.andThen
        (\keyring ->
            if List.member keyID keyring.ids then
                Just keyring.handle

            else
                Nothing
        )


{-| Why, in words, for someone looking at a share.
-}
reasonText : Reason -> String
reasonText reason =
    case reason of
        NewerFormat ->
            "it was written by a newer version of ATDrive"

        InvalidName ->
            "its name can't be used in a folder"

        MissingKey ->
            "it's sealed with a key this link doesn't give"

        Tampered ->
            "it doesn't decrypt: it was changed on the server, or isn't where it was written"

        NotSealed ->
            "it isn't encrypted with the share's keys, though the share is encrypted"

        FormerKey ->
            "it's sealed with a key the share stopped using"

        Incomplete ->
            "part of its list of chunks is missing"
