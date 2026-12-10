{-# LANGUAGE LambdaCase #-}

-- | Real peers and application-level signaling used by the acceptance suite.
module Session where

import Control.Concurrent.Async (link, withAsync)
import Control.Concurrent.MVar
import Control.Exception (throwIO)
import Control.Monad (forever)
import Data.ByteString (ByteString)
import Data.List (isPrefixOf)
import Network.WebRTC.DataChannel
import Test.Hspec (shouldBe, shouldSatisfy)

data Style = Full | Trickle deriving (Eq, Show)

nextMatching :: IO a -> (a -> Maybe b) -> IO b
nextMatching readOne match = do
    item <- readOne
    maybe (nextMatching readOne match) pure (match item)

opened :: Channel -> IO ()
opened ch = nextMatching (nextChannelEvent ch) $ \case
    Opened -> Just ()
    _ -> Nothing

message :: Channel -> IO ByteString
message ch =
    nextChannelEvent ch >>= \case
        Message bytes -> pure bytes
        ChannelError err -> throwIO (userError err)
        ChannelClosed -> throwIO (userError "closed while awaiting message")
        _ -> message ch

gathered :: Peer -> DescriptionType -> IO Description
gathered pc role = do
    setLocalDescription pc role
    nextMatching (nextPeerEvent pc) $ \case
        GatheringState Complete -> Just ()
        _ -> Nothing
    desc@(Description actual sdp) <- getLocalDescription pc
    actual `shouldBe` role
    lines sdp `shouldSatisfy` any ("a=candidate:" `isPrefixOf`)
    pure desc

incoming :: Peer -> IO Channel
incoming pc = nextMatching (nextPeerEvent pc) $ \case
    Incoming ch -> Just ch
    _ -> Nothing

withPair :: Runtime -> Style -> (Channel -> Channel -> IO a) -> IO a
withPair rt style use =
    withPeer rt [] $ \offerer -> withPeer rt [] $ \answerer ->
        withChannel offerer "loopback" $ \out -> do
            let connected remote = do
                    opened out
                    opened remote
                    getChannelLabel remote >>= (`shouldBe` "loopback")
                    use out remote
            case style of
                Full -> do
                    gathered offerer Offer >>= setRemoteDescription answerer
                    gathered answerer Answer >>= setRemoteDescription offerer
                    incoming answerer >>= connected
                Trickle -> do
                    remote <- newEmptyMVar
                    gotOffer <- newEmptyMVar
                    sentOfferCandidate <- newEmptyMVar
                    sentAnswerCandidate <- newEmptyMVar
                    let relay src dst onDesc candidateSent = do
                            pending <- newMVar (Just [])
                            let forward c = addRemoteCandidate dst c >> tryPutMVar candidateSent () >> pure ()
                            forever $
                                nextPeerEvent src >>= \case
                                    LocalDescription d@(Description _ sdp) -> do
                                        lines sdp `shouldSatisfy` (not . any (isPrefixOf "a=candidate:"))
                                        setRemoteDescription dst d
                                        queued <- swapMVar pending Nothing
                                        mapM_ (mapM_ forward . reverse) queued
                                        onDesc
                                    LocalCandidate c -> modifyMVar_ pending $ \case
                                        Just cs -> pure (Just (c : cs))
                                        Nothing -> forward c >> pure Nothing
                                    Incoming ch -> putMVar remote ch
                                    _ -> pure ()
                    withAsync (relay offerer answerer (putMVar gotOffer ()) sentOfferCandidate) $ \left ->
                        withAsync (relay answerer offerer (pure ()) sentAnswerCandidate) $ \right -> do
                            link left
                            link right
                            setLocalDescription offerer Offer
                            takeMVar gotOffer
                            setLocalDescription answerer Answer
                            takeMVar sentOfferCandidate
                            takeMVar sentAnswerCandidate
                            takeMVar remote >>= connected
