module Drive.UploadQueue exposing (Batch, cancel, complete, ready, take)

{-| Batches own a preparation handle until both queued and running files are
gone. A transition returns the handles to release once, including a preparation
which finished after cancellation or sign-out.
-}

import Dict exposing (Dict)
import Drive.Upload as Upload


type alias Batch =
    { target : Upload.Target
    , handle : Maybe String
    , made : Dict String String
    , queue : List Upload.PlannedFile
    , running : Int
    }


type alias Batches =
    Dict Int Batch


retire : Batches -> ( Batches, List String )
retire batches =
    let
        ( idle, active ) =
            Dict.partition (\_ b -> List.isEmpty b.queue && b.running == 0) batches
    in
    ( active, List.filterMap .handle (Dict.values idle) )


ready : Int -> String -> Dict String String -> Batches -> ( Batches, List String )
ready id handle made batches =
    case Dict.get id batches of
        Just b ->
            retire (Dict.insert id { b | handle = Just handle, made = made } batches)

        Nothing ->
            ( batches, [ handle ] )


cancel : String -> Batches -> ( Batches, List String )
cancel file batches =
    batches
        |> Dict.map (\_ b -> { b | queue = List.filter (\f -> f.chosen.id /= file) b.queue })
        |> retire


complete : Int -> Batches -> ( Batches, List String )
complete id batches =
    Dict.update id (Maybe.map (\b -> { b | running = b.running - 1 })) batches
        |> retire


type alias Job =
    { batch : Int, handle : String, file : Upload.PlannedFile, target : Upload.Target, made : Dict String String, remaining : Batches }


take : Int -> Batches -> Maybe Job
take limit batches =
    let
        next pending =
            case pending of
                [] ->
                    Nothing

                ( id, b ) :: rest ->
                    case ( b.queue, b.handle ) of
                        ( file :: more, Just handle ) ->
                            Just
                                { batch = id
                                , handle = handle
                                , file = file
                                , target = b.target
                                , made = b.made
                                , remaining = Dict.insert id { b | queue = more, running = b.running + 1 } batches
                                }

                        _ ->
                            next rest
    in
    if List.sum (List.map .running (Dict.values batches)) >= limit then
        Nothing

    else
        next (Dict.toList batches)
