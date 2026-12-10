module Main (main) where

import Network.WebRTC.DataChannel (DescriptionType (..))
import Test.Hspec (describe, hspec, it, shouldNotBe)

main :: IO ()
main =
    hspec $
        describe "Signaling" $
            it "distinguishes offer and answer" $
                Offer `shouldNotBe` Answer
