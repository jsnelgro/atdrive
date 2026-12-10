module SyncTest exposing (suite)

import Drive.Sync as Sync exposing (Decision(..))
import Expect
import Json.Encode as Encode
import Service.Space exposing (Op)
import Service.Store as Store
import Test exposing (Test, describe, test)


collection : String
collection =
    "app.atdrive.node"


record : String -> String -> Store.Record
record rkey cid =
    { collection = collection, rkey = rkey, cid = cid, value = Encode.string cid }


kept : List Store.Record -> Sync.Kept
kept records =
    { space = "at://did:plc:a/space/app.atdrive.drive/self", repo = "did:plc:a", rev = "r2", state = "s2", syncedAt = 0, records = records }


put : String -> Maybe String -> String -> Op
put rkey prev cid =
    { rev = "r3", collection = collection, rkey = rkey, cid = Just cid, prev = prev, value = Just (Encode.string cid) }


delete : String -> String -> Op
delete rkey prev =
    { rev = "r3", collection = collection, rkey = rkey, cid = Nothing, prev = Just prev, value = Nothing }


feed : String -> List Op -> Bool -> Service.Space.ChangesResult
feed rev ops matches =
    { ops = ops, commit = Just { rev = rev, data = "cid" }, state = "s3", matches = matches }


summary : Decision -> String
summary decision =
    case decision of
        Unchanged ->
            "unchanged"

        Take t ->
            "take " ++ t.rev ++ " put " ++ String.join "," (List.map (\r -> r.rkey ++ "=" ++ r.cid) t.put) ++ " delete " ++ String.join "," (List.map .rkey t.delete)

        Relist why ->
            "relist: " ++ why

        Gone ->
            "gone"

        RolledBack r ->
            "rolled back from " ++ r.seen ++ " to " ++ r.served


suite : Test
suite =
    describe "Sync.decide"
        [ test "nothing new at the same revision" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r2" [] True)
                    |> summary
                    |> Expect.equal "unchanged"
        , test "takes writes that follow what's kept" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1", record "b" "c2" ])
                    (feed "r3" [ put "a" (Just "c1") "c3", put "n" Nothing "c4", delete "b" "c2" ] True)
                    |> summary
                    |> Expect.equal "take r3 put a=c3,n=c4 delete b"
        , test "takes only a record's last write" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ])
                    (feed "r3" [ put "a" (Just "c1") "c2", put "a" (Just "c2") "c3" ] True)
                    |> summary
                    |> Expect.equal "take r3 put a=c3 delete "
        , test "leaves out a record made and deleted in between" <|
            \_ ->
                Sync.decide (kept [])
                    (feed "r3" [ put "t" Nothing "c1", delete "t" "c1" ] True)
                    |> summary
                    |> Expect.equal "take r3 put  delete "
        , test "a new revision with no writes is taken if it hashes the same" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r3" [] True)
                    |> summary
                    |> Expect.equal "take r3 put  delete "
        , test "relists when the feed skipped a write" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r3" [ put "a" (Just "c0") "c2" ] True)
                    |> summary
                    |> Expect.equal "relist: its change feed skipped a write"
        , test "relists when a record that's new to it was kept" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r3" [ put "a" Nothing "c2" ] True)
                    |> summary
                    |> Expect.equal "relist: its change feed skipped a write"
        , test "relists when a write came without its record" <|
            \_ ->
                Sync.decide (kept [])
                    (feed "r3" [ { rev = "r3", collection = collection, rkey = "a", cid = Just "c1", prev = Nothing, value = Nothing } ] True)
                    |> summary
                    |> Expect.equal "relist: a change came without its record"
        , test "relists when the result isn't what the commit hashes" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r3" [ put "a" (Just "c1") "c2" ] False)
                    |> summary
                    |> Expect.equal "relist: its records don't match its commit"
        , test "relists when the revision moved, nothing came and the hash differs" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r3" [] False)
                    |> summary
                    |> Expect.equal "relist: its change feed and its commit disagree"
        , test "a repo with no commit is gone" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) { ops = [], commit = Nothing, state = "", matches = False }
                    |> summary
                    |> Expect.equal "gone"
        , test "refuses a server behind what's kept" <|
            \_ ->
                Sync.decide (kept [ record "a" "c1" ]) (feed "r1" [] True)
                    |> summary
                    |> Expect.equal "rolled back from r2 to r1"
        ]
