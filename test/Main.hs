{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent (getNumCapabilities, myThreadId)
import Control.Concurrent.Async
import Control.Concurrent.MVar
import Control.Exception (try)
import Control.Monad (forM_, forever, replicateM, replicateM_, unless)
import Data.ByteString qualified as BS
import Data.List (nub, sort)
import Data.Word (Word8)
import Network.WebRTC.DataChannel
import Paths_libdatachannel (getDataFileName)
import Session
import System.Environment (getArgs, getExecutablePath, withArgs)
import System.Exit (ExitCode (..))
import System.IO
import System.Process
import System.Timeout (timeout)
import Test.Hspec

main :: IO ()
main =
    getArgs >>= \case
        "--isolated" : args -> withArgs args $ hspec spec
        args -> do
            runner <- getDataFileName "test/network.sh"
            exe <- getExecutablePath
            callProcess "unshare" (["--user", "--map-root-user", "--net", "sh", runner, exe] ++ args)

runtimeExample :: String -> Int -> (Runtime -> IO ()) -> Spec
runtimeExample title seconds run =
    it title $
        timeout (seconds * 1000000) (withRuntime Silent run) >>= (`shouldBe` Just ())

closed :: RTCException -> Bool
closed (HandleClosed op) = not (null op)
closed _ = False

spec :: Spec
spec = do
    describe "Peer negotiation" $ forM_ [Full, Trickle] $ \style ->
        runtimeExample (show style ++ " descriptions, sends in both directions") 30 $ \rt ->
            withPair rt style $ \a b -> do
                sendMessage a "from offerer"
                message b >>= (`shouldBe` "from offerer")
                sendMessage b "from answerer"
                message a >>= (`shouldBe` "from answerer")
    describe "Binary messages" $ do
        runtimeExample "preserves empty messages and embedded zero bytes" 30 $ \rt ->
            withPair rt Full $ \a b -> forM_ ["", "a\0b\0"] $ \payload -> do
                sendMessage a payload
                message b >>= (`shouldBe` payload)
        runtimeExample "transfers exactly the negotiated maximum payload" 30 $ \rt ->
            withPair rt Full $ \a b -> do
                limit <- maxMessageSize a
                limit `shouldSatisfy` (> 0)
                let payload = BS.replicate limit 171
                sendMessage a payload
                message b >>= (`shouldBe` payload)
        runtimeExample "delivers 256 distinct messages in order" 30 $ \rt ->
            withPair rt Full $ \a b -> do
                let payloads = map BS.singleton [0 .. 255]
                mapM_ (sendMessage a) payloads
                replicateM 256 (message b) >>= (`shouldBe` payloads)
        runtimeExample "signals a downward buffered-amount crossing" 45 $ \rt ->
            withPair rt Full $ \a _ -> do
                limit <- maxMessageSize a
                let payload = BS.replicate (min 16384 limit) 42
                    threshold = 65536
                    fill 0 = expectationFailure "buffer never exceeded the threshold"
                    fill n = do
                        sendMessage a payload
                        amount <- bufferedAmount a
                        unless (amount > threshold) $ fill (n - 1)
                setBufferedAmountLowThreshold a threshold
                fill (8192 :: Int)
                nextMatching (nextChannelEvent a) $ \case
                    BufferedLow -> Just ()
                    _ -> Nothing
                bufferedAmount a >>= (`shouldSatisfy` (<= threshold))
    describe "Lifetime and errors" $ do
        runtimeExample "closes a peer when gathering starts" 30 $ \rt ->
            withPeer rt [] $ \pc -> withChannel pc "closing" $ \_ -> do
                setLocalDescription pc Offer
                nextMatching (nextPeerEvent pc) $ \case
                    GatheringState Gathering -> Just ()
                    _ -> Nothing
                closePeer pc
                nextPeerEvent pc `shouldThrow` closed
        runtimeExample "closes during an active send loop" 30 $ \rt ->
            withPair rt Full $ \a _ -> do
                started <- newEmptyMVar
                let send = do
                        sendMessage a "running"
                        _ <- tryPutMVar started ()
                        pure ()
                withAsync (try (forever send) :: IO (Either RTCException ())) $ \sender -> do
                    takeMVar started
                    closeChannel a
                    wait sender >>= (`shouldSatisfy` either closed (const False))
        runtimeExample "observes remote closure and permits repeated close on both sides" 30 $ \rt ->
            withPair rt Full $ \a b -> do
                closeChannel a
                nextMatching (nextChannelEvent b) $ \case
                    ChannelClosed -> Just ()
                    _ -> Nothing
                closeChannel b
                closeChannel b
                closeChannel a
                sendMessage a "closed" `shouldThrow` closed
        runtimeExample "connects, transfers and tears down 100 times" 600 $ \rt ->
            replicateM_ 100 $ withPair rt Full $ \a b -> do
                sendMessage a "cycle"
                message b >>= (`shouldBe` "cycle")
        runtimeExample "closes the peer and runtime idempotently" 15 $ \rt -> do
            withPeer rt [] $ \pc -> do
                closePeer pc
                closePeer pc
                getLocalDescription pc `shouldThrow` closed
            closeRuntime rt
            closeRuntime rt
            withPeer rt [] (const (pure ())) `shouldThrow` closed
        runtimeExample "releases handles when application code throws" 15 $ \rt -> do
            saved <- newEmptyMVar
            let action = withPeer rt [] $ \pc -> withChannel pc "exception" $ \ch -> do
                    putMVar saved (pc, ch)
                    ioError (userError "application failure")
            action `shouldThrow` anyIOException
            (pc, ch) <- takeMVar saved
            getLocalDescription pc `shouldThrow` closed
            sendMessage ch "closed" `shouldThrow` closed
        runtimeExample "preserves rtcGetLocalDescription and RTC_ERR_NOT_AVAIL" 10 $ \rt ->
            withPeer rt [] $ \pc ->
                getLocalDescription pc
                    `shouldThrow` (== NativeError "rtcGetLocalDescription" (-3))
    describe "Concurrent callers" $
        runtimeExample "preserves every concurrent send across four competing readers" 45 $ \rt ->
            withPair rt Full $ \a b -> do
                getNumCapabilities >>= (`shouldSatisfy` (>= 4))
                let ids = [0 .. 3] :: [Word8]
                    batch n = [BS.pack [n, i] | i <- [0 .. 31]]
                    readBatch = (,) <$> myThreadId <*> replicateM 32 (message b)
                (received, ()) <-
                    concurrently (replicateConcurrently 4 readBatch) $
                        mapConcurrently_ (mapM_ (sendMessage a) . batch) ids
                length (nub (map fst received)) `shouldBe` 4
                sort (concatMap snd received) `shouldBe` sort (concatMap batch ids)
    describe "aiortc interoperability" $ forM_ [Offer, Answer] $ \role ->
        runtimeExample ("Haskell acts as " ++ show role) 45 $ \rt -> withPeer rt [] $ \pc ->
            withPython role $ \toPy fromPy -> do
                let writeSdp (Description _ sdp) = hPutStrLn toPy sdp >> hPutStrLn toPy "." >> hFlush toPy
                    readSdp kind = do
                        let gather =
                                hGetLine fromPy >>= \line ->
                                    if line == "." then pure [] else (line :) <$> gather
                        Description kind . unlines <$> gather
                    exchange ch = do
                        opened ch
                        getChannelLabel ch >>= (`shouldBe` "interop")
                        sendMessage ch "hs\0peer"
                        message ch >>= (`shouldBe` "py\0peer")
                        sendMessage ch "received"
                        hGetLine fromPy >>= (`shouldBe` "received")
                case role of
                    Offer -> withChannel pc "interop" $ \ch -> do
                        gathered pc Offer >>= writeSdp
                        readSdp Answer >>= setRemoteDescription pc
                        exchange ch
                    Answer -> do
                        readSdp Offer >>= setRemoteDescription pc
                        gathered pc Answer >>= writeSdp
                        incoming pc >>= exchange

withPython :: DescriptionType -> (Handle -> Handle -> IO ()) -> IO ()
withPython role run = do
    script <- getDataFileName "test/peer.py"
    let other = case role of Offer -> "answer"; Answer -> "offer"
        process = (proc "python3" ["-u", script, other]){std_in = CreatePipe, std_out = CreatePipe}
    withCreateProcess process $ \input output _ child -> case (input, output) of
        (Just toPy, Just fromPy) -> do
            run toPy fromPy
            waitForProcess child >>= (`shouldBe` ExitSuccess)
        _ -> expectationFailure "Python peer requires stdin and stdout pipes"
