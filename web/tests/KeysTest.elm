module KeysTest exposing (suite)

import Drive.Keys as Keys exposing (Decision(..))
import Expect
import Test exposing (Test, describe, test)


me : String
me =
    "me"


check : { trust : Keys.Trust, sender : String, keyring : List String, replaced : List String, roster : List String } -> Decision
check { trust, sender, keyring, replaced, roster } =
    Keys.check { trust = trust, me = me, sender = sender, keyring = keyring, replaced = replaced, roster = roster }


known : List String -> Keys.Trust
known keys =
    { knownKeys = keys, approver = Nothing, settingsGeneration = Just 1 }


suite : Test
suite =
    describe "Whether a device takes a keyring (KeyTrust)"
        [ test "its own, after the recovery key" <|
            \_ -> check { trust = Keys.empty, sender = me, keyring = [ "k1" ], replaced = [], roster = [] } |> Expect.equal Accept
        , test "its first, from the device whose code the user compared" <|
            \_ ->
                check { trust = { knownKeys = [], approver = Just "a", settingsGeneration = Nothing }, sender = "a", keyring = [ "k1" ], replaced = [], roster = [] }
                    |> Expect.equal Accept
        , test "not its first from anyone else, even in the roster it came with" <|
            \_ ->
                check { trust = { knownKeys = [], approver = Just "a", settingsGeneration = Nothing }, sender = "pds", keyring = [ "k1" ], replaced = [], roster = [ "pds" ] }
                    |> Expect.equal UnknownSender
        , test "later ones from a device in the roster, holding every key it had" <|
            \_ -> check { trust = known [ "k1" ], sender = "b", keyring = [ "k1", "k2" ], replaced = [], roster = [ "b" ] } |> Expect.equal Accept
        , test "not from a device outside the roster" <|
            \_ -> check { trust = known [ "k1" ], sender = "c", keyring = [ "k1", "k2" ], replaced = [], roster = [ "b" ] } |> Expect.equal UnknownSender
        , test "never one missing a key it had: an old keyring played back" <|
            \_ -> check { trust = known [ "k1", "k2" ], sender = me, keyring = [ "k1" ], replaced = [], roster = [] } |> Expect.equal MissingKnownKey
        , test "unless the settings say that key was replaced" <|
            \_ -> check { trust = known [ "k1", "k2" ], sender = "b", keyring = [ "k3" ], replaced = [ "k1", "k2" ], roster = [ "b" ] } |> Expect.equal Accept
        , test "remembers every key it took, and the newest settings it read" <|
            \_ ->
                Keys.accepting [ "k2", "k3" ] 4 (known [ "k1", "k2" ])
                    |> Expect.equal { knownKeys = [ "k1", "k2", "k3" ], approver = Nothing, settingsGeneration = Just 4 }
        , test "never goes back to older settings" <|
            \_ -> (Keys.accepting [] 2 { knownKeys = [], approver = Nothing, settingsGeneration = Just 5 }).settingsGeneration |> Expect.equal (Just 5)
        ]
