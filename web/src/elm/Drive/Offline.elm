module Drive.Offline exposing
    ( Limits, limits
    , keptBy, keptFiles, available
    , gib
    )

{-| What's kept offline, and how much the cache may hold.

File contents are only fetched when they're read, or kept offline ("Keep offline" on a file,
a folder or a shared folder, which covers everything in it, now and later). Whatever else was
read stays cached until there's no room for it, least recently used first.

@docs Limits, limits
@docs keptBy, keptFiles, available
@docs gib

-}

import Dict
import Drive.Tree as Tree exposing (Kind(..), Node, Tree)
import Set exposing (Set)


{-| How much the cache may hold: all of it, and of that, what isn't kept offline.
-}
type alias Limits =
    { total : Int
    , recent : Int
    }


gib : Int
gib =
    1024 * 1024 * 1024


{-| The limits, from what the browser says (`Cache.usage`): `quota`, this origin's share of
the disk, and `usage`, what it uses, the cache (`cached`) included.

  - The cache may take 80% of what the rest of the origin's storage leaves, so a write rarely
    meets the quota (when one does, it makes room and tries again).
  - What's cached because it was read, and isn't kept offline, takes at most half of that, and
    never more than 2 GiB: it's only there to be quick.
  - A browser that doesn't say its quota is taken to have 1 GiB.

-}
limits : { a | quota : Maybe Int, usage : Maybe Int, cached : Int } -> Limits
limits usage =
    let
        quota =
            Maybe.withDefault gib usage.quota

        others =
            max 0 (Maybe.withDefault usage.cached usage.usage - usage.cached)

        -- Not `//`: it's 32-bit, and these are often more than 4 GiB.
        total =
            floor (toFloat (max 0 (quota - others)) * 0.8)
    in
    { total = total, recent = min (2 * gib) (floor (toFloat total / 2)) }


{-| The node that keeps `id` offline: itself, or the nearest folder (or mount) above it that's
kept. `Nothing` if nothing does.
-}
keptBy : Set String -> Tree -> String -> Maybe String
keptBy pins tree id =
    if Set.member id pins then
        Just id

    else
        Tree.ancestors id tree
            |> List.reverse
            |> List.map .id
            |> List.filter (\a -> Set.member a pins)
            |> List.head


{-| Every file kept offline.
-}
keptFiles : Set String -> Tree -> List Node
keptFiles pins tree =
    if Set.isEmpty pins then
        []

    else
        Dict.values tree.nodes
            |> List.filter (\n -> n.kind == File && keptBy pins tree n.id /= Nothing)


{-| The files whose every chunk is cached: those open offline.
-}
available : Set String -> Tree -> List String
available cached tree =
    Dict.values tree.nodes
        |> List.filter (\n -> n.kind == File && List.all (\c -> Set.member c.cid cached) n.chunks)
        |> List.map .id
