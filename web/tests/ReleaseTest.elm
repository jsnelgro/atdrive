module ReleaseTest exposing (suite)

import Expect
import Release exposing (Info, whatItIs)
import Test exposing (Test, describe, test)


release : String -> String -> Info
release version commit =
    { version = version, commit = commit, fingerprint = "00" }


suite : Test
suite =
    describe "Release.whatItIs"
        [ test "the same version (a later build of main): the commit it's built from" <|
            \_ ->
                whatItIs (Just (release "0.7.1" "f4925b7e7013")) (release "0.7.1" "a1b2c3d4e5f6")
                    |> Expect.equal "Built from a1b2c3d"
        , test "another version (a release): its version, and the one installed" <|
            \_ ->
                whatItIs (Just (release "0.7.1" "f4925b7e7013")) (release "0.8.0" "a1b2c3d4e5f6")
                    |> Expect.equal "Version 0.8.0 (you have 0.7.1)"
        , test "nothing installed to compare with: its version" <|
            \_ ->
                whatItIs Nothing (release "0.7.1" "a1b2c3d4e5f6")
                    |> Expect.equal "Version 0.7.1"
        ]
