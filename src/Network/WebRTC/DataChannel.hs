-- | Reliable, ordered WebRTC data channels. Milestone 1 public interface.
module Network.WebRTC.DataChannel (DescriptionType (..)) where

-- | The role of the sender of a session description.
data DescriptionType = Offer | Answer deriving (Eq, Show, Read)
