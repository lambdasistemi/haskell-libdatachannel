{-# LANGUAGE CApiFFI #-}

{- |
Module      : Network.WebRTC.DataChannel.Internal.Native
Description : Raw imports of the libdatachannel C API
Copyright   : (c) Lambda Sistemi
License     : Apache-2.0

Every import is @safe@. libdatachannel takes internal locks in almost every
call and may run a callback synchronously on the calling thread (for example,
setting a stored callback replays the event it stored). A @safe@ call
releases the capability, so a native thread waiting to enter Haskell is never
blocked behind a Haskell thread waiting on a native lock.
-}
module Network.WebRTC.DataChannel.Internal.Native (
    -- * Return codes
    errSuccess,
    errNotAvailable,
    errTooSmall,

    -- * Callback types
    IdCallback,
    EnumCallback,
    StringCallback,
    PairCallback,
    wrapIdCallback,
    wrapEnumCallback,
    wrapStringCallback,
    wrapPairCallback,

    -- * Runtime
    c_rtcInitLogger,
    c_rtcCleanup,

    -- * Peer connections
    c_createPeerConnection,
    c_rtcClosePeerConnection,
    c_rtcDeletePeerConnection,
    c_rtcSetLocalDescriptionCallback,
    c_rtcSetLocalCandidateCallback,
    c_rtcSetStateChangeCallback,
    c_rtcSetGatheringStateChangeCallback,
    c_rtcSetDataChannelCallback,
    c_rtcSetLocalDescription,
    c_rtcSetRemoteDescription,
    c_rtcAddRemoteCandidate,
    c_rtcGetLocalDescription,
    c_rtcGetLocalDescriptionType,

    -- * Data channels
    c_rtcCreateDataChannel,
    c_rtcSetOpenCallback,
    c_rtcSetClosedCallback,
    c_rtcSetErrorCallback,
    c_rtcSetAvailableCallback,
    c_rtcSetBufferedAmountLowCallback,
    c_rtcSendMessage,
    c_rtcReceiveMessage,
    c_rtcClose,
    c_rtcDeleteDataChannel,
    c_rtcMaxMessageSize,
    c_rtcGetDataChannelLabel,
    c_rtcGetBufferedAmount,
    c_rtcSetBufferedAmountLowThreshold,
) where

import Foreign.C.String (CString)
import Foreign.C.Types (CInt (..))
import Foreign.Ptr (FunPtr, Ptr)

-- | @RTC_ERR_SUCCESS@.
errSuccess :: CInt
errSuccess = 0

-- | @RTC_ERR_NOT_AVAIL@: the element is not available yet.
errNotAvailable :: CInt
errNotAvailable = -3

-- | @RTC_ERR_TOO_SMALL@: the supplied buffer is too small.
errTooSmall :: CInt
errTooSmall = -4

-- | @void (*)(int id, void *ptr)@: open, closed, available, low buffer.
type IdCallback = CInt -> Ptr () -> IO ()

-- | @void (*)(int id, int value, void *ptr)@: state changes, new channel.
type EnumCallback = CInt -> CInt -> Ptr () -> IO ()

-- | @void (*)(int id, const char *text, void *ptr)@: channel error.
type StringCallback = CInt -> CString -> Ptr () -> IO ()

-- | @void (*)(int id, const char *a, const char *b, void *ptr)@: description, candidate.
type PairCallback = CInt -> CString -> CString -> Ptr () -> IO ()

-- | Allocate a native entry point for an 'IdCallback'.
foreign import ccall "wrapper"
    wrapIdCallback :: IdCallback -> IO (FunPtr IdCallback)

-- | Allocate a native entry point for an 'EnumCallback'.
foreign import ccall "wrapper"
    wrapEnumCallback :: EnumCallback -> IO (FunPtr EnumCallback)

-- | Allocate a native entry point for a 'StringCallback'.
foreign import ccall "wrapper"
    wrapStringCallback :: StringCallback -> IO (FunPtr StringCallback)

-- | Allocate a native entry point for a 'PairCallback'.
foreign import ccall "wrapper"
    wrapPairCallback :: PairCallback -> IO (FunPtr PairCallback)

-- | @rtcInitLogger@ with the default standard-output sink.
foreign import ccall safe "rtcInitLogger"
    c_rtcInitLogger :: CInt -> FunPtr (CInt -> CString -> IO ()) -> IO ()

-- | @rtcCleanup@: wait for every native thread to finish.
foreign import capi safe "rtc/rtc.h rtcCleanup"
    c_rtcCleanup :: IO ()

-- | @rtcCreatePeerConnection@ through the configuration shim.
foreign import ccall safe "hs_rtc_create_peer_connection"
    c_createPeerConnection :: Ptr CString -> CInt -> IO CInt

-- | @rtcClosePeerConnection@.
foreign import capi safe "rtc/rtc.h rtcClosePeerConnection"
    c_rtcClosePeerConnection :: CInt -> IO CInt

-- | @rtcDeletePeerConnection@.
foreign import capi safe "rtc/rtc.h rtcDeletePeerConnection"
    c_rtcDeletePeerConnection :: CInt -> IO CInt

-- | @rtcSetLocalDescriptionCallback@.
foreign import ccall safe "rtcSetLocalDescriptionCallback"
    c_rtcSetLocalDescriptionCallback :: CInt -> FunPtr PairCallback -> IO CInt

-- | @rtcSetLocalCandidateCallback@.
foreign import ccall safe "rtcSetLocalCandidateCallback"
    c_rtcSetLocalCandidateCallback :: CInt -> FunPtr PairCallback -> IO CInt

-- | @rtcSetStateChangeCallback@.
foreign import ccall safe "rtcSetStateChangeCallback"
    c_rtcSetStateChangeCallback :: CInt -> FunPtr EnumCallback -> IO CInt

-- | @rtcSetGatheringStateChangeCallback@.
foreign import ccall safe "rtcSetGatheringStateChangeCallback"
    c_rtcSetGatheringStateChangeCallback :: CInt -> FunPtr EnumCallback -> IO CInt

-- | @rtcSetDataChannelCallback@.
foreign import ccall safe "rtcSetDataChannelCallback"
    c_rtcSetDataChannelCallback :: CInt -> FunPtr EnumCallback -> IO CInt

-- | @rtcSetLocalDescription@.
foreign import capi safe "rtc/rtc.h rtcSetLocalDescription"
    c_rtcSetLocalDescription :: CInt -> CString -> IO CInt

-- | @rtcSetRemoteDescription@.
foreign import capi safe "rtc/rtc.h rtcSetRemoteDescription"
    c_rtcSetRemoteDescription :: CInt -> CString -> CString -> IO CInt

-- | @rtcAddRemoteCandidate@.
foreign import capi safe "rtc/rtc.h rtcAddRemoteCandidate"
    c_rtcAddRemoteCandidate :: CInt -> CString -> CString -> IO CInt

-- | @rtcGetLocalDescription@.
foreign import capi safe "rtc/rtc.h rtcGetLocalDescription"
    c_rtcGetLocalDescription :: CInt -> CString -> CInt -> IO CInt

-- | @rtcGetLocalDescriptionType@.
foreign import capi safe "rtc/rtc.h rtcGetLocalDescriptionType"
    c_rtcGetLocalDescriptionType :: CInt -> CString -> CInt -> IO CInt

-- | @rtcCreateDataChannel@: reliable and ordered.
foreign import capi safe "rtc/rtc.h rtcCreateDataChannel"
    c_rtcCreateDataChannel :: CInt -> CString -> IO CInt

-- | @rtcSetOpenCallback@.
foreign import ccall safe "rtcSetOpenCallback"
    c_rtcSetOpenCallback :: CInt -> FunPtr IdCallback -> IO CInt

-- | @rtcSetClosedCallback@.
foreign import ccall safe "rtcSetClosedCallback"
    c_rtcSetClosedCallback :: CInt -> FunPtr IdCallback -> IO CInt

-- | @rtcSetErrorCallback@.
foreign import ccall safe "rtcSetErrorCallback"
    c_rtcSetErrorCallback :: CInt -> FunPtr StringCallback -> IO CInt

-- | @rtcSetAvailableCallback@.
foreign import ccall safe "rtcSetAvailableCallback"
    c_rtcSetAvailableCallback :: CInt -> FunPtr IdCallback -> IO CInt

-- | @rtcSetBufferedAmountLowCallback@.
foreign import ccall safe "rtcSetBufferedAmountLowCallback"
    c_rtcSetBufferedAmountLowCallback :: CInt -> FunPtr IdCallback -> IO CInt

-- | @rtcSendMessage@; a non-negative size sends binary.
foreign import capi safe "rtc/rtc.h rtcSendMessage"
    c_rtcSendMessage :: CInt -> CString -> CInt -> IO CInt

-- | @rtcReceiveMessage@; a null buffer peeks the size.
foreign import capi safe "rtc/rtc.h rtcReceiveMessage"
    c_rtcReceiveMessage :: CInt -> CString -> Ptr CInt -> IO CInt

-- | @rtcClose@.
foreign import capi safe "rtc/rtc.h rtcClose"
    c_rtcClose :: CInt -> IO CInt

-- | @rtcDeleteDataChannel@.
foreign import capi safe "rtc/rtc.h rtcDeleteDataChannel"
    c_rtcDeleteDataChannel :: CInt -> IO CInt

-- | @rtcMaxMessageSize@.
foreign import capi safe "rtc/rtc.h rtcMaxMessageSize"
    c_rtcMaxMessageSize :: CInt -> IO CInt

-- | @rtcGetDataChannelLabel@.
foreign import capi safe "rtc/rtc.h rtcGetDataChannelLabel"
    c_rtcGetDataChannelLabel :: CInt -> CString -> CInt -> IO CInt

-- | @rtcGetBufferedAmount@.
foreign import capi safe "rtc/rtc.h rtcGetBufferedAmount"
    c_rtcGetBufferedAmount :: CInt -> IO CInt

-- | @rtcSetBufferedAmountLowThreshold@.
foreign import capi safe "rtc/rtc.h rtcSetBufferedAmountLowThreshold"
    c_rtcSetBufferedAmountLowThreshold :: CInt -> CInt -> IO CInt
