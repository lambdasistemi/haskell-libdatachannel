{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}

{- |
Module      : Network.WebRTC.DataChannel
Description : IO bindings for libdatachannel's data channels
Copyright   : (c) Lambda Sistemi
License     : Apache-2.0

IO interface for data channels. Native callbacks enqueue data only.
There is no Haskell global mutable state or unsafePerformIO. Native callbacks
never run user code or propagate a Haskell exception into C. FunPtr and
StablePtr storage outlives native callback execution. User code runs on
Haskell threads. All native failures raise 'RTCException'.
Operations on explicitly closed handles raise 'HandleClosed' except close
itself.

The program must be linked with @-threaded@: libdatachannel calls back from
its own threads. 'withRuntime' refuses to start otherwise.

How it works:

* Each native callback copies its arguments and performs one non-blocking
  STM write; every exception is caught before returning to C. Peer events go
  to a bounded queue; when it is full the newest event is dropped.
* Channel messages are not copied by callbacks. libdatachannel keeps them in
  its own bounded per-channel queue (which pushes back on the sender when
  full); the callback only raises an \"available\" flag and
  'nextChannelEvent' pulls messages with @rtcReceiveMessage@ on the reading
  Haskell thread.
* Closing a handle first waits until no other operation is using it, then
  resets every native callback to @NULL@ (libdatachannel waits for a running
  callback before replacing it), deletes the native object, and only then
  frees the callback entry points (except one state callback per runtime,
  which is never freed; see 'closePeer').
-}
module Network.WebRTC.DataChannel (
    Runtime,
    Peer,
    Channel,
    LogLevel (..),
    DescriptionType (..),
    Description (..),
    Candidate (..),
    ConnectionState (..),
    GatheringState (..),
    PeerEvent (..),
    ChannelEvent (..),
    RTCException (..),
    withRuntime,
    closeRuntime,
    withPeer,
    closePeer,
    nextPeerEvent,
    setLocalDescription,
    setRemoteDescription,
    addRemoteCandidate,
    getLocalDescription,
    withChannel,
    closeChannel,
    nextChannelEvent,
    sendMessage,
    maxMessageSize,
    getChannelLabel,
    bufferedAmount,
    setBufferedAmountLowThreshold,
) where

import Control.Applicative ((<|>))
import Control.Concurrent (rtsSupportsBoundThreads)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (
    STM,
    TBQueue,
    TVar,
    atomically,
    check,
    isFullTBQueue,
    modifyTVar',
    newTBQueueIO,
    newTVarIO,
    orElse,
    readTBQueue,
    readTVar,
    readTVarIO,
    stateTVar,
    swapTVar,
    writeTBQueue,
    writeTVar,
 )
import Control.Exception (
    Exception,
    SomeException,
    bracket,
    catch,
    mask_,
    onException,
    throwIO,
 )
import Control.Monad (forM_, unless, void, when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCStringLen)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.IntSet (IntSet)
import Data.IntSet qualified as IntSet
import Foreign.C.String (CString)
import Foreign.C.Types (CInt)
import Foreign.Marshal.Alloc (alloca, allocaBytes)
import Foreign.Marshal.Array (withArrayLen)
import Foreign.Marshal.Utils (withMany)
import Foreign.Ptr (FunPtr, freeHaskellFunPtr, nullFunPtr, nullPtr)
import Foreign.Storable (peek, poke)
import GHC.Foreign qualified as GHC
import GHC.IO.Encoding (TextEncoding)
import GHC.IO.Encoding.Failure (CodingFailureMode (TransliterateCodingFailure))
import GHC.IO.Encoding.UTF8 (mkUTF8)
import Network.WebRTC.DataChannel.Internal.Lifetime (
    Lifetime,
    closeOnce,
    newLifetime,
    openOrThrow,
    using,
 )
import Network.WebRTC.DataChannel.Internal.Native

-- | Runtime lifetime. Owns its peers and closes them when it closes.
data Runtime = Runtime
    { runtimeLifetime :: Lifetime
    , runtimePeers :: TVar (IntMap Peer)
    , runtimeOnState :: FunPtr EnumCallback
    {- ^ State callback shared by the runtime's peers, routed by peer id.
    Never freed: see 'closePeer'.
    -}
    }

-- | Peer connection owned by a runtime.
data Peer = Peer
    { peerId :: CInt
    , peerRuntime :: Runtime
    , peerLifetime :: Lifetime
    , peerEvents :: TBQueue PeerSignal
    , peerChannels :: TVar (IntMap Channel)
    , peerUnclaimed :: TVar IntSet
    , peerCallbacks :: PeerCallbacks
    }

-- | Reliable, ordered binary channel owned by a peer.
data Channel = Channel
    { channelId :: CInt
    , channelPeer :: Peer
    , channelLifetime :: Lifetime
    , channelSignals :: ChannelSignals
    , channelReceiving :: MVar ()
    , channelCallbacks :: ChannelCallbacks
    }

-- | Verbosity for libdatachannel's native logger.
data LogLevel = Silent | Error | Warning | Info | Debug | Verbose deriving (Eq, Show)

-- | Role of a description's author.
data DescriptionType = Offer | Answer deriving (Eq, Show)

-- | SDP and the role required by rtcSetRemoteDescription.
data Description = Description DescriptionType String deriving (Eq, Show)

-- | Candidate attribute and its SDP media identifier, in that order.
data Candidate = Candidate String String deriving (Eq, Show)

-- | Native connection states in lifecycle order.
data ConnectionState = New | Connecting | Connected | Disconnected | Failed | Closed deriving (Eq, Show)

-- | Native gathering states.
data GatheringState = GatheringNew | Gathering | Complete deriving (Eq, Show)

{- | FIFO notifications for one peer. The peer owns each incoming channel.

The queue holds at most 1024 undelivered events; a native event arriving
when it is full is dropped (an incoming channel dropped this way is still
owned, and closed, by its peer).
-}
data PeerEvent = LocalDescription Description | LocalCandidate Candidate | State ConnectionState | GatheringState GatheringState | Incoming Channel

{- | FIFO notifications for one channel. Opened is retained for incoming and outgoing channels, including when native open precedes delivery of the handle. Messages own their binary contents.

Messages are delivered in the order they were received. 'Opened' comes
before the first message; 'BufferedLow' and 'ChannelError' are delivered
as soon as they are pending (consecutive 'BufferedLow' crossings not yet
read are reported once). 'ChannelClosed' comes after every received message
and is then returned by every further read, until the channel is closed
explicitly.
-}
data ChannelEvent = Opened | Message ByteString | BufferedLow | ChannelError String | ChannelClosed deriving (Eq, Show)

-- | HandleClosed identifies the operation. NativeError identifies the C function and its negative return code.
data RTCException = HandleClosed String | NativeError String Int deriving (Eq, Show)

instance Exception RTCException

-- Internal state

-- | What a peer callback copied out of C.
data PeerSignal
    = SignalDescription ByteString ByteString
    | SignalCandidate ByteString ByteString
    | SignalState ConnectionState
    | SignalGathering GatheringState
    | SignalIncoming CInt

data PeerCallbacks = PeerCallbacks
    { onDescription :: FunPtr PairCallback
    , onCandidate :: FunPtr PairCallback
    , onGathering :: FunPtr EnumCallback
    , onChannel :: FunPtr EnumCallback
    }

-- | Flags and bounded queue a channel's callbacks write to.
data ChannelSignals = ChannelSignals
    { signalOpened :: TVar Bool
    , signalAvailable :: TVar Bool
    , signalLow :: TVar Bool
    , signalErrors :: TBQueue ByteString
    , signalClosed :: TVar Bool
    }

data ChannelCallbacks = ChannelCallbacks
    { onOpen :: FunPtr IdCallback
    , onClosed :: FunPtr IdCallback
    , onError :: FunPtr StringCallback
    , onAvailable :: FunPtr IdCallback
    , onLow :: FunPtr IdCallback
    }

-- | Control events of a channel, in delivery priority.
data ChannelSignal = SignalOpened | SignalError ByteString | SignalLow | SignalClosed

peerQueueBound :: (Num a) => a
peerQueueBound = 1024

errorQueueBound :: (Num a) => a
errorQueueBound = 16

-- Runtime

-- | Bracket native logging and the peers opened in the scope. The scope owns all peers. Application exceptions release the scope. See 'closeRuntime' for what is released.
withRuntime :: LogLevel -> (Runtime -> IO a) -> IO a
withRuntime level = bracket (openRuntime level) closeRuntime

openRuntime :: LogLevel -> IO Runtime
openRuntime level = do
    unless rtsSupportsBoundThreads
        $ ioError
        $ userError
            "Network.WebRTC.DataChannel: the threaded RTS is required (link with -threaded)"
    c_rtcInitLogger (logLevelCode level) nullFunPtr
    peers <- newTVarIO IntMap.empty
    onState <- wrapEnumCallback $ \pc code _ -> nativeCallback $ atomically $ do
        peer <- IntMap.lookup (fromIntegral pc) <$> readTVar peers
        forM_ ((,) <$> peer <*> connectionState code) $ \(p, s) ->
            offer (peerEvents p) (SignalState s)
    lifetime <- newLifetime
    pure Runtime{runtimeLifetime = lifetime, runtimePeers = peers, runtimeOnState = onState}

logLevelCode :: LogLevel -> CInt
logLevelCode = \case
    Silent -> 0
    Error -> 2
    Warning -> 3
    Info -> 4
    Debug -> 5
    Verbose -> 6

{- | Close the runtime and children, quiescing callbacks before releasing storage. Repeated close succeeds.

Every peer and channel the runtime still owns is closed and its native
object deleted. libdatachannel's process-wide state (its thread pool and
the SCTP stack) is deliberately left initialised and is reused by the next
runtime: @rtcCleanup@ is not called. With libdatachannel 0.24.1, after a
peer connection whose association the remote side shut down,
@rtcCleanup@ can wait forever for an SCTP socket that is never released,
while holding the lock every later native call needs; a process that opens
another runtime would then hang.
-}
closeRuntime :: Runtime -> IO ()
closeRuntime rt = closeOnce (runtimeLifetime rt) $ collectFailures $ \attempt -> do
    peers <- readTVarIO (runtimePeers rt)
    mapM_ (attempt . closePeer) (IntMap.elems peers)

-- Peers

-- | Bracket a peer with the supplied ICE server URLs. Empty means host candidates only. Negotiation is explicit.
withPeer :: Runtime -> [String] -> (Peer -> IO a) -> IO a
withPeer rt servers = bracket (openPeer rt servers) closePeer

openPeer :: Runtime -> [String] -> IO Peer
openPeer rt servers = using (HandleClosed "withPeer") (runtimeLifetime rt) $ do
    lifetime <- newLifetime
    events <- newTBQueueIO peerQueueBound
    channels <- newTVarIO IntMap.empty
    unclaimed <- newTVarIO IntSet.empty
    callbacks <- newPeerCallbacks events unclaimed
    pid <-
        withMany withUtf8 servers (\cs -> withArrayLen cs $ \n p -> c_createPeerConnection p (fromIntegral n))
            `onException` freePeerCallbacks callbacks
    when (pid < 0) $ do
        freePeerCallbacks callbacks
        throwIO $ NativeError "rtcCreatePeerConnection" (fromIntegral pid)
    let peer =
            Peer
                { peerId = pid
                , peerRuntime = rt
                , peerLifetime = lifetime
                , peerEvents = events
                , peerChannels = channels
                , peerUnclaimed = unclaimed
                , peerCallbacks = callbacks
                }
    atomically $ modifyTVar' (runtimePeers rt) (IntMap.insert (fromIntegral pid) peer)
    flip onException (closePeer peer) $ do
        native "rtcSetStateChangeCallback" $
            c_rtcSetStateChangeCallback pid (runtimeOnState rt)
        native "rtcSetLocalDescriptionCallback" $
            c_rtcSetLocalDescriptionCallback pid (onDescription callbacks)
        native "rtcSetLocalCandidateCallback" $
            c_rtcSetLocalCandidateCallback pid (onCandidate callbacks)
        native "rtcSetGatheringStateChangeCallback" $
            c_rtcSetGatheringStateChangeCallback pid (onGathering callbacks)
        native "rtcSetDataChannelCallback" $
            c_rtcSetDataChannelCallback pid (onChannel callbacks)
    pure peer

newPeerCallbacks :: TBQueue PeerSignal -> TVar IntSet -> IO PeerCallbacks
newPeerCallbacks events unclaimed =
    PeerCallbacks
        <$> wrapPairCallback
            ( \_ sdp kind _ -> nativeCallback $ do
                signal <- SignalDescription <$> BS.packCString kind <*> BS.packCString sdp
                atomically $ offer events signal
            )
        <*> wrapPairCallback
            ( \_ cand mid _ -> nativeCallback $ do
                signal <- SignalCandidate <$> BS.packCString cand <*> BS.packCString mid
                atomically $ offer events signal
            )
        <*> wrapEnumCallback
            ( \_ code _ ->
                nativeCallback
                    $ atomically
                    $ forM_ (gatheringState code)
                    $ offer events . SignalGathering
            )
        <*> wrapEnumCallback
            ( \_ dc _ -> nativeCallback $ atomically $ do
                modifyTVar' unclaimed $ IntSet.insert (fromIntegral dc)
                offer events $ SignalIncoming dc
            )

freePeerCallbacks :: PeerCallbacks -> IO ()
freePeerCallbacks cbs = do
    freeHaskellFunPtr (onDescription cbs)
    freeHaskellFunPtr (onCandidate cbs)
    freeHaskellFunPtr (onGathering cbs)
    freeHaskellFunPtr (onChannel cbs)

connectionState :: CInt -> Maybe ConnectionState
connectionState = \case
    0 -> Just New
    1 -> Just Connecting
    2 -> Just Connected
    3 -> Just Disconnected
    4 -> Just Failed
    5 -> Just Closed
    _ -> Nothing

gatheringState :: CInt -> Maybe GatheringState
gatheringState = \case
    0 -> Just GatheringNew
    1 -> Just Gathering
    2 -> Just Complete
    _ -> Nothing

{- | Close the peer and its channels. Wait for callback quiescence. Repeated close succeeds.

Teardown order: reset every peer callback to @NULL@ (each reset waits for a
running callback); close the peer's channels, including incoming channels
not yet delivered by 'nextPeerEvent'; delete the native peer, which closes
it at once (the SCTP association is aborted); free the peer's callback
entry points.

The state callback is the one entry point not owned by the peer. When a
peer reaches the closed state, libdatachannel detaches the state callback
and calls it once more without the lock that a reset waits for, so no reset
can prove that call has returned. The state callback is therefore one entry
point per runtime, routed by peer id, and is never freed. Waiting for that
last call instead would require closing the peer gracefully before deleting
it, and graceful SCTP shutdown in libdatachannel 0.24.1 occasionally leaves
a socket that usrsctp never frees.
-}
closePeer :: Peer -> IO ()
closePeer peer = closeOnce (peerLifetime peer) $ collectFailures $ \attempt -> do
    let pid = peerId peer
    fenced <-
        allSucceed
            attempt
            [ native "rtcSetStateChangeCallback" $
                c_rtcSetStateChangeCallback pid nullFunPtr
            , native "rtcSetLocalDescriptionCallback" $
                c_rtcSetLocalDescriptionCallback pid nullFunPtr
            , native "rtcSetLocalCandidateCallback" $
                c_rtcSetLocalCandidateCallback pid nullFunPtr
            , native "rtcSetGatheringStateChangeCallback" $
                c_rtcSetGatheringStateChangeCallback pid nullFunPtr
            , native "rtcSetDataChannelCallback" $
                c_rtcSetDataChannelCallback pid nullFunPtr
            ]
    children <- readTVarIO (peerChannels peer)
    mapM_ (attempt . closeChannel) (IntMap.elems children)
    orphans <- atomically $ swapTVar (peerUnclaimed peer) IntSet.empty
    mapM_ (attempt . discardChannel . fromIntegral) (IntSet.toList orphans)
    attempt $ native "rtcDeletePeerConnection" $ c_rtcDeletePeerConnection pid
    when fenced $ freePeerCallbacks (peerCallbacks peer)
    atomically
        $ modifyTVar' (runtimePeers (peerRuntime peer))
        $ IntMap.delete (fromIntegral pid)

-- | Read the next peer event once across competing readers. Closing wakes blocked readers with HandleClosed.
nextPeerEvent :: Peer -> IO PeerEvent
nextPeerEvent peer = do
    signal <- atomically $ do
        openOrThrow closed (peerLifetime peer)
        readTBQueue (peerEvents peer)
    case signal of
        SignalDescription kind sdp -> case descriptionType kind of
            Just t -> LocalDescription . Description t <$> decodeUtf8 sdp
            Nothing -> nextPeerEvent peer
        SignalCandidate cand mid ->
            fmap LocalCandidate $ Candidate <$> decodeUtf8 cand <*> decodeUtf8 mid
        SignalState s -> pure $ State s
        SignalGathering s -> pure $ GatheringState s
        SignalIncoming dc -> do
            claimed <- mask_ $ using closed (peerLifetime peer) $ do
                fresh <- atomically $ stateTVar (peerUnclaimed peer) $ \set ->
                    (IntSet.member (fromIntegral dc) set, IntSet.delete (fromIntegral dc) set)
                if fresh then Just <$> adoptChannel peer dc else pure Nothing
            maybe (nextPeerEvent peer) (pure . Incoming) claimed
  where
    closed = HandleClosed "nextPeerEvent"

-- | Start generation of a local offer or answer. Consume the description and candidates on the peer queue.
setLocalDescription :: Peer -> DescriptionType -> IO ()
setLocalDescription peer kind =
    usingPeer "setLocalDescription" peer
        $ withUtf8 (descriptionTypeName kind)
        $ native "rtcSetLocalDescription" . c_rtcSetLocalDescription (peerId peer)

-- | Apply the remote SDP and role. A native error preserves the C call name and code.
setRemoteDescription :: Peer -> Description -> IO ()
setRemoteDescription peer (Description kind sdp) =
    usingPeer "setRemoteDescription" peer $
        withUtf8 sdp $ \csdp -> withUtf8 (descriptionTypeName kind) $ \ckind ->
            native "rtcSetRemoteDescription" $ c_rtcSetRemoteDescription (peerId peer) csdp ckind

-- | Apply one trickled ICE candidate after its remote description.
addRemoteCandidate :: Peer -> Candidate -> IO ()
addRemoteCandidate peer (Candidate cand mid) =
    usingPeer "addRemoteCandidate" peer $
        withUtf8 cand $ \ccand -> withUtf8 mid $ \cmid ->
            native "rtcAddRemoteCandidate" $ c_rtcAddRemoteCandidate (peerId peer) ccand cmid

{- | Read the current SDP. After gathering completes it includes the gathered candidates.

A description type other than offer or answer is reported as
@NativeError \"rtcGetLocalDescriptionType\" (-2)@ (@RTC_ERR_FAILURE@).
-}
getLocalDescription :: Peer -> IO Description
getLocalDescription peer = usingPeer "getLocalDescription" peer $ do
    sdp <- nativeString "rtcGetLocalDescription" $ c_rtcGetLocalDescription (peerId peer)
    kind <- nativeString "rtcGetLocalDescriptionType" $ c_rtcGetLocalDescriptionType (peerId peer)
    case descriptionType kind of
        Just t -> Description t <$> decodeUtf8 sdp
        Nothing -> throwIO $ NativeError "rtcGetLocalDescriptionType" (-2)

usingPeer :: String -> Peer -> IO a -> IO a
usingPeer op peer = using (HandleClosed op) (peerLifetime peer)

descriptionTypeName :: DescriptionType -> String
descriptionTypeName = \case
    Offer -> "offer"
    Answer -> "answer"

descriptionType :: ByteString -> Maybe DescriptionType
descriptionType = \case
    "offer" -> Just Offer
    "answer" -> Just Answer
    _ -> Nothing

-- Channels

-- | Bracket a new reliable ordered data channel carrying the specified label.
withChannel :: Peer -> String -> (Channel -> IO a) -> IO a
withChannel peer label = bracket (openChannel peer label) closeChannel

openChannel :: Peer -> String -> IO Channel
openChannel peer label = usingPeer "withChannel" peer $ do
    dc <- withUtf8 label $ c_rtcCreateDataChannel (peerId peer)
    when (dc < 0) $ throwIO $ NativeError "rtcCreateDataChannel" (fromIntegral dc)
    adoptChannel peer dc

{- | Give a native channel its Haskell state and callbacks and register it
with its peer. On failure the native channel is closed and deleted.
-}
adoptChannel :: Peer -> CInt -> IO Channel
adoptChannel peer dc = do
    signals <-
        ChannelSignals
            <$> newTVarIO False
            <*> newTVarIO False
            <*> newTVarIO False
            <*> newTBQueueIO errorQueueBound
            <*> newTVarIO False
    callbacks <- newChannelCallbacks signals `onException` discardChannel dc
    lifetime <- newLifetime
    receiving <- newMVar ()
    let channel =
            Channel
                { channelId = dc
                , channelPeer = peer
                , channelLifetime = lifetime
                , channelSignals = signals
                , channelReceiving = receiving
                , channelCallbacks = callbacks
                }
    atomically $ modifyTVar' (peerChannels peer) $ IntMap.insert (fromIntegral dc) channel
    flip onException (closeChannel channel) $ do
        native "rtcSetOpenCallback" $ c_rtcSetOpenCallback dc (onOpen callbacks)
        native "rtcSetErrorCallback" $ c_rtcSetErrorCallback dc (onError callbacks)
        native "rtcSetAvailableCallback" $ c_rtcSetAvailableCallback dc (onAvailable callbacks)
        native "rtcSetBufferedAmountLowCallback" $
            c_rtcSetBufferedAmountLowCallback dc (onLow callbacks)
        native "rtcSetClosedCallback" $ c_rtcSetClosedCallback dc (onClosed callbacks)
    pure channel

newChannelCallbacks :: ChannelSignals -> IO ChannelCallbacks
newChannelCallbacks signals =
    ChannelCallbacks
        <$> wrapIdCallback (raise signalOpened)
        <*> wrapIdCallback (raise signalClosed)
        <*> wrapStringCallback
            ( \_ text _ -> nativeCallback $ do
                err <- BS.packCString text
                atomically $ offer (signalErrors signals) err
            )
        <*> wrapIdCallback (raise signalAvailable)
        <*> wrapIdCallback (raise signalLow)
  where
    raise flag _ _ = nativeCallback $ atomically $ writeTVar (flag signals) True

freeChannelCallbacks :: ChannelCallbacks -> IO ()
freeChannelCallbacks cbs = do
    freeHaskellFunPtr (onOpen cbs)
    freeHaskellFunPtr (onClosed cbs)
    freeHaskellFunPtr (onError cbs)
    freeHaskellFunPtr (onAvailable cbs)
    freeHaskellFunPtr (onLow cbs)

{- | Close and release the channel after callbacks stop. Repeated close succeeds, including after parent close.

Teardown order: reset every channel callback to @NULL@ (each reset waits for
a running callback), close the native channel, discard the messages still
queued natively (unblocking a native receiver waiting for room), delete the
native channel, free the callback entry points.
-}
closeChannel :: Channel -> IO ()
closeChannel ch = closeOnce (channelLifetime ch) $ collectFailures $ \attempt -> do
    let dc = channelId ch
    fenced <-
        allSucceed
            attempt
            [ native "rtcSetOpenCallback" $ c_rtcSetOpenCallback dc nullFunPtr
            , native "rtcSetClosedCallback" $ c_rtcSetClosedCallback dc nullFunPtr
            , native "rtcSetErrorCallback" $ c_rtcSetErrorCallback dc nullFunPtr
            , native "rtcSetAvailableCallback" $ c_rtcSetAvailableCallback dc nullFunPtr
            , native "rtcSetBufferedAmountLowCallback" $
                c_rtcSetBufferedAmountLowCallback dc nullFunPtr
            ]
    attempt $ discardChannel dc
    when fenced $ freeChannelCallbacks (channelCallbacks ch)
    atomically
        $ modifyTVar' (peerChannels (channelPeer ch))
        $ IntMap.delete (fromIntegral dc)

-- | Close a native channel, drop its queued messages and delete it.
discardChannel :: CInt -> IO ()
discardChannel dc = collectFailures $ \attempt -> do
    attempt $ native "rtcClose" $ c_rtcClose dc
    attempt drain
    attempt $ native "rtcDeleteDataChannel" $ c_rtcDeleteDataChannel dc
  where
    drain = receiveMessage dc >>= mapM_ (const drain)

-- | Read the next event once across competing readers. Remote closure emits ChannelClosed. Explicit close wakes blocked readers with HandleClosed.
nextChannelEvent :: Channel -> IO ChannelEvent
nextChannelEvent ch = do
    pending <- atomically $ do
        openOrThrow closed life
        (Just <$> control) `orElse` pure Nothing
    case pending of
        Just signal -> deliver signal
        Nothing -> do
            received <-
                using closed life
                    $ withMVar (channelReceiving ch)
                    $ const (receiveMessage (channelId ch))
            case received of
                Just bytes -> do
                    -- libdatachannel signals only the empty to non-empty
                    -- transition; more messages may be queued, so pass the
                    -- hint on to the next waiting reader.
                    atomically $ writeTVar (signalAvailable signals) True
                    pure $ Message bytes
                Nothing -> do
                    next <- atomically $ do
                        openOrThrow closed life
                        (Just <$> control)
                            `orElse` (Nothing <$ takeFlag (signalAvailable signals))
                            `orElse` (Just SignalClosed <$ (readTVar (signalClosed signals) >>= check))
                    maybe (nextChannelEvent ch) deliver next
  where
    closed = HandleClosed "nextChannelEvent"
    life = channelLifetime ch
    signals = channelSignals ch
    control =
        (SignalOpened <$ takeFlag (signalOpened signals))
            `orElse` (SignalError <$> readTBQueue (signalErrors signals))
            `orElse` (SignalLow <$ takeFlag (signalLow signals))
    deliver = \case
        SignalOpened -> pure Opened
        SignalError err -> ChannelError <$> decodeUtf8 err
        SignalLow -> pure BufferedLow
        SignalClosed -> pure ChannelClosed

-- | Pop one natively queued message, if any.
receiveMessage :: CInt -> IO (Maybe ByteString)
receiveMessage dc = alloca $ \sizePtr -> do
    poke sizePtr 0
    peeked <- c_rtcReceiveMessage dc nullPtr sizePtr
    if peeked == errNotAvailable
        then pure Nothing
        else do
            void $ checked "rtcReceiveMessage" peeked
            capacity <- max 1 . abs <$> peek sizePtr
            allocaBytes (fromIntegral capacity) $ \buffer -> do
                poke sizePtr capacity
                result <- c_rtcReceiveMessage dc buffer sizePtr
                if
                    | result == errNotAvailable -> pure Nothing
                    | result == errTooSmall -> receiveMessage dc
                    | otherwise -> do
                        void $ checked "rtcReceiveMessage" result
                        size <- peek sizePtr
                        -- A negative size marks a text message, counted with its terminator.
                        let len = if size >= 0 then size else negate size - 1
                        Just <$> BS.packCStringLen (buffer, fromIntegral len)

-- | Send one complete binary message, including empty messages. Safe for concurrent senders.
sendMessage :: Channel -> ByteString -> IO ()
sendMessage ch bytes =
    usingChannel "sendMessage" ch $
        unsafeUseAsCStringLen bytes $ \(ptr, len) ->
            native "rtcSendMessage" $ c_rtcSendMessage (channelId ch) ptr (fromIntegral len)

-- | Return the negotiated maximum payload size in bytes.
maxMessageSize :: Channel -> IO Int
maxMessageSize ch =
    usingChannel "maxMessageSize" ch $
        fromIntegral <$> (checked "rtcMaxMessageSize" =<< c_rtcMaxMessageSize (channelId ch))

-- | Read the channel label.
getChannelLabel :: Channel -> IO String
getChannelLabel ch =
    usingChannel "getChannelLabel" ch $
        decodeUtf8 =<< nativeString "rtcGetDataChannelLabel" (c_rtcGetDataChannelLabel (channelId ch))

-- | Read the number of bytes waiting to be sent.
bufferedAmount :: Channel -> IO Int
bufferedAmount ch =
    usingChannel "bufferedAmount" ch $
        fromIntegral <$> (checked "rtcGetBufferedAmount" =<< c_rtcGetBufferedAmount (channelId ch))

-- | Set the buffered-byte threshold for downward crossings. A crossing enqueues BufferedLow.
setBufferedAmountLowThreshold :: Channel -> Int -> IO ()
setBufferedAmountLowThreshold ch amount =
    usingChannel "setBufferedAmountLowThreshold" ch
        $ native "rtcSetBufferedAmountLowThreshold"
        $ c_rtcSetBufferedAmountLowThreshold (channelId ch) (fromIntegral amount)

usingChannel :: String -> Channel -> IO a -> IO a
usingChannel op ch = using (HandleClosed op) (channelLifetime ch)

-- Helpers

-- | Body of every native callback: no exception ever returns to C.
nativeCallback :: IO () -> IO ()
nativeCallback body = body `catch` \(_ :: SomeException) -> pure ()

-- | Enqueue without blocking; drop the item when the queue is full.
offer :: TBQueue a -> a -> STM ()
offer queue item = do
    full <- isFullTBQueue queue
    unless full $ writeTBQueue queue item

-- | Take a raised flag, or retry.
takeFlag :: TVar Bool -> STM ()
takeFlag flag = do
    readTVar flag >>= check
    writeTVar flag False

-- | Raise 'NativeError' for a negative return code.
checked :: String -> CInt -> IO CInt
checked name code
    | code < 0 = throwIO $ NativeError name (fromIntegral code)
    | otherwise = pure code

-- | Run a C call whose only result is its return code.
native :: String -> IO CInt -> IO ()
native name call = void $ checked name =<< call

{- | Read a string through the C convention: a null buffer returns the
needed size including the terminator.
-}
nativeString :: String -> (CString -> CInt -> IO CInt) -> IO ByteString
nativeString name call = do
    size <- checked name =<< call nullPtr 0
    allocaBytes (fromIntegral size) $ \buffer -> do
        result <- call buffer size
        if result == errTooSmall
            then nativeString name call
            else do
                written <- checked name result
                BS.packCStringLen (buffer, max 0 (fromIntegral written - 1))

{- | Run teardown steps, each to completion; afterwards rethrow the first
failure, if any.
-}
collectFailures :: ((IO () -> IO ()) -> IO ()) -> IO ()
collectFailures body = do
    first <- newIORef Nothing
    let attempt step =
            step `catch` \(e :: SomeException) -> modifyIORef' first (<|> Just e)
    body attempt
    readIORef first >>= mapM_ throwIO

-- | Run steps with the attempt of 'collectFailures'; True if none failed.
allSucceed :: (IO () -> IO ()) -> [IO ()] -> IO Bool
allSucceed attempt steps = do
    ok <- newIORef True
    forM_ steps $ \step ->
        attempt $ step `onException` modifyIORef' ok (const False)
    readIORef ok

utf8 :: TextEncoding
utf8 = mkUTF8 TransliterateCodingFailure

withUtf8 :: String -> (CString -> IO a) -> IO a
withUtf8 = GHC.withCString utf8

decodeUtf8 :: ByteString -> IO String
decodeUtf8 bytes = BS.useAsCStringLen bytes $ GHC.peekCStringLen utf8
