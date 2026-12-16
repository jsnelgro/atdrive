module ReleaseTest exposing (suite)

import Expect
import Release exposing (Info, nameNextTo)
import Test exposing (Test, describe, test)


release : String -> String -> Info
release version commit =
    { version = version, commit = commit, fingerprint = "00" }


suite : Test
suite =
    describe "Release.nameNextTo"
        [ test "another version: just the version" <|
            \_ ->
                nameNextTo (Just (release "0.7.1" "f4925b7e7013")) (release "0.8.0" "a1b2c3d4e5f6")
                    |> Expect.equal "0.8.0"
        , test "the same version (a later build of main): with its commit" <|
            \_ ->
                nameNextTo (Just (release "0.7.1" "f4925b7e7013")) (release "0.7.1" "a1b2c3d4e5f6")
                    |> Expect.equal "0.7.1 (a1b2c3d)"
        , test "nothing to compare with: just the version" <|
            \_ ->
                nameNextTo Nothing (release "0.7.1" "a1b2c3d4e5f6")
                    |> Expect.equal "0.7.1"
        ]
