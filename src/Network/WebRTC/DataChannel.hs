{-# LANGUAGE EmptyDataDecls #-}

{- | IO interface for data channels. Native callbacks enqueue data only.
There is no Haskell global mutable state or unsafePerformIO. Native callbacks never run user code or propagate a Haskell exception into C. FunPtr and StablePtr storage outlives native callback execution. User code runs on Haskell threads. All native failures raise 'RTCException'.
Operations on explicitly closed handles raise 'HandleClosed' except close itself.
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

import Control.Exception (Exception)
import Data.ByteString (ByteString)

-- | Runtime lifetime. Close all of its children before final native cleanup.
data Runtime

-- | Peer connection owned by a runtime.
data Peer

-- | Reliable, ordered binary channel owned by a peer.
data Channel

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

-- | FIFO notifications for one peer. The peer owns each incoming channel.
data PeerEvent = LocalDescription Description | LocalCandidate Candidate | State ConnectionState | GatheringState GatheringState | Incoming Channel

-- | FIFO notifications for one channel. Opened is retained for incoming and outgoing channels, including when native open precedes delivery of the handle. Messages own their binary contents.
data ChannelEvent = Opened | Message ByteString | BufferedLow | ChannelError String | ChannelClosed deriving (Eq, Show)

-- | HandleClosed identifies the operation. NativeError identifies the C function and its negative return code.
data RTCException = HandleClosed String | NativeError String Int deriving (Eq, Show)

instance Exception RTCException

-- | Bracket native logging and cleanup. The scope owns all peers. Application exceptions release the scope.
withRuntime :: LogLevel -> (Runtime -> IO a) -> IO a
withRuntime _ _ = error "not implemented: withRuntime"

-- | Close the runtime and children, quiescing callbacks before releasing storage. Repeated close succeeds.
closeRuntime :: Runtime -> IO ()
closeRuntime _ = error "not implemented: closeRuntime"

-- | Bracket a peer with the supplied ICE server URLs. Empty means host candidates only. Negotiation is explicit.
withPeer :: Runtime -> [String] -> (Peer -> IO a) -> IO a
withPeer _ _ _ = error "not implemented: withPeer"

-- | Close the peer and its channels. Wait for callback quiescence. Repeated close succeeds.
closePeer :: Peer -> IO ()
closePeer _ = error "not implemented: closePeer"

-- | Read the next peer event once across competing readers. Closing wakes blocked readers with HandleClosed.
nextPeerEvent :: Peer -> IO PeerEvent
nextPeerEvent _ = error "not implemented: nextPeerEvent"

-- | Start generation of a local offer or answer. Consume the description and candidates on the peer queue.
setLocalDescription :: Peer -> DescriptionType -> IO ()
setLocalDescription _ _ = error "not implemented: setLocalDescription"

-- | Apply the remote SDP and role. A native error preserves the C call name and code.
setRemoteDescription :: Peer -> Description -> IO ()
setRemoteDescription _ _ = error "not implemented: setRemoteDescription"

-- | Apply one trickled ICE candidate after its remote description.
addRemoteCandidate :: Peer -> Candidate -> IO ()
addRemoteCandidate _ _ = error "not implemented: addRemoteCandidate"

-- | Read the current SDP. After gathering completes it includes the gathered candidates.
getLocalDescription :: Peer -> IO Description
getLocalDescription _ = error "not implemented: getLocalDescription"

-- | Bracket a new reliable ordered data channel carrying the specified label.
withChannel :: Peer -> String -> (Channel -> IO a) -> IO a
withChannel _ _ _ = error "not implemented: withChannel"

-- | Close and release the channel after callbacks stop. Repeated close succeeds, including after parent close.
closeChannel :: Channel -> IO ()
closeChannel _ = error "not implemented: closeChannel"

-- | Read the next event once across competing readers. Remote closure emits ChannelClosed. Explicit close wakes blocked readers with HandleClosed.
nextChannelEvent :: Channel -> IO ChannelEvent
nextChannelEvent _ = error "not implemented: nextChannelEvent"

-- | Send one complete binary message, including empty messages. Safe for concurrent senders.
sendMessage :: Channel -> ByteString -> IO ()
sendMessage _ _ = error "not implemented: sendMessage"

-- | Return the negotiated maximum payload size in bytes.
maxMessageSize :: Channel -> IO Int
maxMessageSize _ = error "not implemented: maxMessageSize"

-- | Read the channel label.
getChannelLabel :: Channel -> IO String
getChannelLabel _ = error "not implemented: getChannelLabel"

-- | Read the number of bytes waiting to be sent.
bufferedAmount :: Channel -> IO Int
bufferedAmount _ = error "not implemented: bufferedAmount"

-- | Set the buffered-byte threshold for downward crossings. A crossing enqueues BufferedLow.
setBufferedAmountLowThreshold :: Channel -> Int -> IO ()
setBufferedAmountLowThreshold _ _ = error "not implemented: setBufferedAmountLowThreshold"
