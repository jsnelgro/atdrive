module Drive.UploadQueue exposing (Batch, cancel, complete, fail, ready, start, take)

{-| Only a prepared batch can own running files. Keep its handle until the last
queued or running file is gone. A transition returns the handles to release.
-}

import Dict exposing (Dict)
import Drive.Upload as Upload
import Set exposing (Set)


type Batch
    = Preparing Upload.Target (List Upload.PlannedFile)
    | Ready Upload.Target (List Upload.PlannedFile) Prepared


type alias Prepared =
    { handle : String
    , made : Dict String String
    , running : Set String
    }


type alias Batches =
    Dict Int Batch


start : Upload.Target -> List Upload.PlannedFile -> Batch
start target files =
    let
        add file ( seen, queue ) =
            if Set.member file.chosen.id seen then
                ( seen, queue )

            else
                ( Set.insert file.chosen.id seen, file :: queue )
    in
    Preparing target (List.foldr add ( Set.empty, [] ) files |> Tuple.second)


keep : Int -> Batch -> ( Batches, List String ) -> ( Batches, List String )
keep id batch ( batches, handles ) =
    case batch of
        Preparing _ [] ->
            ( Dict.remove id batches, handles )

        Ready _ [] owner ->
            if Set.isEmpty owner.running then
                ( Dict.remove id batches, owner.handle :: handles )

            else
                ( Dict.insert id batch batches, handles )

        _ ->
            ( Dict.insert id batch batches, handles )


ready : Int -> String -> Dict String String -> Batches -> ( Batches, List String )
ready id handle made batches =
    case Dict.get id batches of
        Just (Preparing target queue) ->
            keep id (Ready target queue { handle = handle, made = made, running = Set.empty }) ( batches, [] )

        Just (Ready _ _ owner) ->
            if owner.handle == handle then
                ( batches, [] )

            else
                ( batches, [ handle ] )

        Nothing ->
            ( batches, [ handle ] )


fail : Int -> Batches -> Maybe ( List String, Batches )
fail id batches =
    case Dict.get id batches of
        Just (Preparing _ files) ->
            Just ( List.map (.chosen >> .id) files, Dict.remove id batches )

        _ ->
            Nothing


cancel : String -> Batches -> ( Batches, List String )
cancel file batches =
    let
        without =
            List.filter (\f -> f.chosen.id /= file)

        update id batch =
            case batch of
                Preparing target queue ->
                    keep id (Preparing target (without queue))

                Ready target queue owner ->
                    keep id (Ready target (without queue) owner)
    in
    Dict.foldl update ( Dict.empty, [] ) batches


complete : Int -> String -> Batches -> Maybe ( Batches, List String )
complete id file batches =
    case Dict.get id batches of
        Just (Ready target queue owner) ->
            if Set.member file owner.running then
                Just (keep id (Ready target queue { owner | running = Set.remove file owner.running }) ( batches, [] ))

            else
                Nothing

        _ ->
            Nothing


type alias Job =
    { batch : Int, handle : String, file : Upload.PlannedFile, target : Upload.Target, made : Dict String String, remaining : Batches }


take : Int -> Batches -> Maybe Job
take limit batches =
    let
        count batch =
            case batch of
                Preparing _ _ ->
                    0

                Ready _ _ owner ->
                    Set.size owner.running

        next pending =
            case pending of
                [] ->
                    Nothing

                ( id, Ready target (file :: more) owner ) :: _ ->
                    Just
                        { batch = id
                        , handle = owner.handle
                        , file = file
                        , target = target
                        , made = owner.made
                        , remaining = Dict.insert id (Ready target more { owner | running = Set.insert file.chosen.id owner.running }) batches
                        }

                _ :: rest ->
                    next rest
    in
    if List.sum (List.map count (Dict.values batches)) >= limit then
        Nothing

    else
        next (Dict.toList batches)
