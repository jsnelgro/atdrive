module Drive.Sort exposing (Sort, Key(..), default, sort, toggle)

{-| The order a folder's contents are listed in. Folders always come first, as in Finder; a value
a node doesn't have (a folder's size, a date an older record lacks) sorts last either way.

@docs Sort, Key, default, sort, toggle

-}

import Drive.Tree exposing (Kind(..), Node)
import Time
import Timestamp


type Key
    = Name
    | Size
    | Created
    | Modified


type alias Sort =
    { key : Key
    , ascending : Bool
    }


default : Sort
default =
    { key = Name, ascending = True }


{-| Sort by `key`; again by the same key, the other way. Dates start newest first.
-}
toggle : Key -> Sort -> Sort
toggle key current =
    if current.key == key then
        { current | ascending = not current.ascending }

    else
        { key = key, ascending = key == Name }


sort : Sort -> List Node -> List Node
sort { key, ascending } nodes =
    let
        -- Each node's sort keys, worked out once (a large folder is compared many times over).
        decorate node =
            { node = node
            , isFile = node.kind == File
            , name = String.toLower node.name
            , value =
                case key of
                    Name ->
                        Nothing

                    Size ->
                        if node.kind == File then
                            node.size

                        else
                            Nothing

                    Created ->
                        time node.createdAt

                    Modified ->
                        time node.modifiedAt
            }

        time field =
            field |> Maybe.andThen Timestamp.parse |> Maybe.map Time.posixToMillis

        byName a b =
            case compare a.name b.name of
                EQ ->
                    compare a.node.id b.node.id

                order ->
                    order

        directed order =
            if ascending then
                order

            else
                flip order

        -- Missing values last, whichever the direction; ties by name.
        within a b =
            if key == Name then
                directed (byName a b)

            else
                case ( a.value, b.value ) of
                    ( Just x, Just y ) ->
                        case compare x y of
                            EQ ->
                                byName a b

                            order ->
                                directed order

                    ( Just _, Nothing ) ->
                        LT

                    ( Nothing, Just _ ) ->
                        GT

                    ( Nothing, Nothing ) ->
                        byName a b

        folderFirst a b =
            case ( a.isFile, b.isFile ) of
                ( False, True ) ->
                    LT

                ( True, False ) ->
                    GT

                _ ->
                    within a b
    in
    nodes |> List.map decorate |> List.sortWith folderFirst |> List.map .node


flip : Order -> Order
flip order =
    case order of
        LT ->
            GT

        GT ->
            LT

        EQ ->
            EQ
