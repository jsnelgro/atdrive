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
        byName a b =
            case compare (String.toLower a.name) (String.toLower b.name) of
                EQ ->
                    compare a.id b.id

                order ->
                    order

        directed order =
            if ascending then
                order

            else
                flip order

        -- Missing values last, whichever the direction; ties by name.
        byValue : (Node -> Maybe Int) -> Node -> Node -> Order
        byValue value a b =
            case ( value a, value b ) of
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

        time field node =
            field node |> Maybe.andThen Timestamp.parse |> Maybe.map Time.posixToMillis

        within =
            case key of
                Name ->
                    \a b -> directed (byName a b)

                Size ->
                    byValue
                        (\n ->
                            if n.kind == File then
                                n.size

                            else
                                Nothing
                        )

                Created ->
                    byValue (time .createdAt)

                Modified ->
                    byValue (time .modifiedAt)

        folderFirst a b =
            case ( a.kind == File, b.kind == File ) of
                ( False, True ) ->
                    LT

                ( True, False ) ->
                    GT

                _ ->
                    within a b
    in
    List.sortWith folderFirst nodes


flip : Order -> Order
flip order =
    case order of
        LT ->
            GT

        GT ->
            LT

        EQ ->
            EQ
