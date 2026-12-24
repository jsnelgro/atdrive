module Drive.Download exposing (plan)

{-| What serving a file takes: its chunks in order, how big each is once decrypted, and what the
whole must hash to. The files service fetches, checks and decrypts by this plan.

@docs plan

-}

import Drive.Tree exposing (Kind(..), Node)
import Mime
import Service.Files as Files


{-| The plan for a file of a share read in `session` from `repo`; `Err` says why there's none.
-}
plan : Int -> { session : String, repo : String } -> Node -> Result String Files.RegisterArgs
plan generation { session, repo } node =
    if node.kind /= File then
        Err "Only files can be downloaded."

    else
        let
            -- An encrypted chunk is its plaintext and a 16-byte tag (docs/FORMAT.md, "Chunks").
            plainSize chunk =
                case chunk.id of
                    Just _ ->
                        chunk.size - 16

                    Nothing ->
                        chunk.size

            total =
                List.sum (List.map plainSize node.chunks)

            size =
                Maybe.withDefault total node.size
        in
        if List.any (\c -> plainSize c < 0) node.chunks then
            Err "Its chunks are too small to be encrypted chunks."

        else if total /= size then
            Err "Its chunks don't add up to its size."

        else
            Ok
                { generation = generation
                , session = session
                , repo = repo
                , name = node.name
                , mimeType = Mime.fromName node.name
                , size = size
                , chunks = List.map (\c -> { cid = c.cid, size = c.size, id = c.id }) node.chunks
                , sha256 = node.sha256
                , text = Nothing
                }
