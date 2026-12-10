{- |
Module      : Network.WebRTC.DataChannel.Internal.Lifetime
Description : Use and close guard shared by every handle
Copyright   : (c) Lambda Sistemi
License     : Apache-2.0

A lifetime is the open, closing or closed stage of one handle plus the
number of operations currently using its native identifier. An operation
enters only while the handle is open; close moves the handle to closing,
waits until no operation is inside, runs the teardown once, and marks the
handle closed. A second close waits for the first to finish. Native
identifiers are therefore never passed to C after their teardown started.
-}
module Network.WebRTC.DataChannel.Internal.Lifetime (
    Lifetime,
    newLifetime,
    openOrThrow,
    using,
    closeOnce,
) where

import Control.Concurrent.STM (
    STM,
    TVar,
    atomically,
    check,
    modifyTVar',
    newTVarIO,
    readTVar,
    throwSTM,
    writeTVar,
 )
import Control.Exception (Exception, bracket_, finally, uninterruptibleMask_)
import Control.Monad (unless)

data Stage = Open | Closing | Closed
    deriving (Eq)

-- | Stage and active users of one handle.
data Lifetime = Lifetime
    { lifetimeStage :: TVar Stage
    , lifetimeUsers :: TVar Int
    }

-- | A new open lifetime with no users.
newLifetime :: IO Lifetime
newLifetime = Lifetime <$> newTVarIO Open <*> newTVarIO 0

-- | Whether the handle is still open.
isOpen :: Lifetime -> STM Bool
isOpen life = (== Open) <$> readTVar (lifetimeStage life)

-- | Throw the given exception unless the handle is open.
openOrThrow :: (Exception e) => e -> Lifetime -> STM ()
openOrThrow closed life = do
    open <- isOpen life
    unless open $ throwSTM closed

-- | Register one user, or throw the given exception if the handle is not open.
enter :: (Exception e) => e -> Lifetime -> STM ()
enter closed life = do
    openOrThrow closed life
    modifyTVar' (lifetimeUsers life) (+ 1)

-- | Unregister one user.
leave :: Lifetime -> STM ()
leave life = modifyTVar' (lifetimeUsers life) (subtract 1)

-- | Run an action as a user of the handle.
using :: (Exception e) => e -> Lifetime -> IO a -> IO a
using closed life =
    bracket_ (atomically $ enter closed life) (atomically $ leave life)

{- | Close the handle once. The first caller waits for the users to leave and
runs the teardown; later callers wait until the handle is closed. The whole
operation is uninterruptible so teardown is never abandoned half way.
-}
closeOnce :: Lifetime -> IO () -> IO ()
closeOnce life teardown = uninterruptibleMask_ $ do
    first <- atomically $ do
        stage <- readTVar (lifetimeStage life)
        case stage of
            Open -> True <$ writeTVar (lifetimeStage life) Closing
            _ -> pure False
    if first
        then
            ( do
                atomically $ readTVar (lifetimeUsers life) >>= check . (== 0)
                teardown
            )
                `finally` atomically (writeTVar (lifetimeStage life) Closed)
        else atomically $ readTVar (lifetimeStage life) >>= check . (== Closed)
