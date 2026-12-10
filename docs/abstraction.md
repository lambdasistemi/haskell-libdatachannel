# How the binding works

The binding is a thin IO layer over libdatachannel's C API (`rtc/rtc.h`). This page describes what happens underneath the public functions: which thread runs what, where events wait, and in which order a handle is torn down. Everything here is in `src/Network/WebRTC/DataChannel.hs` and the two internal modules beside it.

## Handles

A `Runtime`, `Peer` or `Channel` is a Haskell record around a native integer identifier. Each one carries a lifetime: a stage (open, closing, closed) and the number of operations currently inside a native call with that identifier.

- An operation enters only while the stage is open; otherwise it raises `HandleClosed` naming the operation.
- Close moves the stage to closing, so no new operation can enter, then waits until the operations already inside have left, then runs the teardown once, then marks the handle closed.
- A second close, from any thread, waits until the first has finished. Every close returns only after the native object is gone.
- The teardown runs under `uninterruptibleMask_`: an asynchronous exception (a `timeout`, a cancelled `async`) cannot abandon it half way. Each teardown step runs to completion even if an earlier one failed; the first failure is rethrown at the end.

The runtime keeps the peers it created, and each peer keeps its channels, so closing a parent closes its children first. A child closed on its own removes itself from its parent.

## Callbacks and events

libdatachannel calls back on its own threads. Each callback is a `foreign import ccall "wrapper"` entry point that does one thing: copy its arguments into Haskell memory and perform one non-blocking STM write. The callback body is wrapped in a handler that discards every exception, so nothing unwinds into C. No user code runs on a native thread.

```mermaid
flowchart LR
    subgraph native[libdatachannel threads]
        D[description / candidate / state / gathering / new channel]
        O[open / closed / error / buffered low / available]
    end
    subgraph haskell[Haskell memory]
        PQ[(peer queue<br/>bounded, 1024)]
        F[(channel flags<br/>and error queue, 16)]
        RQ[(libdatachannel's own<br/>message queue)]
    end
    D -->|copy, write if not full| PQ
    O -->|raise flag| F
    RQ -.->|rtcReceiveMessage| R
    PQ --> P[nextPeerEvent<br/>on a Haskell thread]
    F --> R[nextChannelEvent<br/>on a Haskell thread]
```

Peer events (descriptions, candidates, state and gathering changes, new incoming channels) go to a bounded queue of 1024 entries. A callback never waits for room: when the queue is full the event is dropped. A single negotiation produces a few dozen events, so the bound is only reached by an application that stops reading. An incoming channel is also recorded in the peer before its event is queued, so a dropped or unread incoming channel is still closed with its peer.

Channel events use flags rather than a queue: opened, buffered amount low, available and remote closure are each a boolean that a callback raises and a reader takes. Errors go to a bounded queue of 16. Several low-buffer crossings that nobody has read yet are reported once.

Messages are not copied by callbacks at all. libdatachannel keeps received messages in its own per-channel queue, which holds at most 1024 messages and makes the receiving side wait when it is full, so a slow reader slows the sender down instead of growing memory. The binding sets only the "available" callback, which raises a flag. `nextChannelEvent` then pulls the next message with `rtcReceiveMessage` on the reading thread: it asks for the size, allocates a buffer, and copies the message into a strict `ByteString`. Readers of one channel take turns on a lock around this pull, so competing readers each receive whole, distinct messages.

The native "available" callback fires only when the queue goes from empty to non-empty. A reader that receives a message therefore raises the flag again before returning, so another blocked reader wakes up and checks for the next message.

`nextChannelEvent` returns, in this order of preference: a pending `Opened` (it is never lost, even when the channel opened before its handle was delivered, because libdatachannel stores an open event that has no callback yet and replays it when the callback is set); a pending `ChannelError` or `BufferedLow`; the next message; and, only when no message is left, `ChannelClosed`. After the remote side closes, every further read returns `ChannelClosed` until the channel is closed locally. A reader blocked in `nextPeerEvent` or `nextChannelEvent` is woken with `HandleClosed` when its handle closes.

## Native calls

Every import is `safe`. libdatachannel takes locks in almost every call and sometimes runs a callback on the calling thread, for example when setting a callback replays a stored event. A `safe` call releases the Haskell capability, so a native thread that needs a capability to run a callback is never stuck behind a Haskell thread that waits for a native lock. The program must use the threaded runtime (`-threaded`); `withRuntime` refuses to start otherwise.

Every negative return code raises `NativeError` with the C function name and the code. Strings are passed as UTF-8; SDP and labels coming back are decoded as UTF-8 with invalid bytes replaced. Messages are binary: `sendMessage` passes the bytes with their explicit length, so zero bytes and empty messages go through unchanged. A text message received from another implementation is delivered as its bytes, without the terminator.

The peer configuration is filled by a small C function (`cbits/hs_datachannel.c`) so the binding does not depend on the layout of `rtcConfiguration`. It sets the ICE servers and disables automatic negotiation; everything else keeps libdatachannel's default.

## Teardown order

Freeing a callback entry point while a native thread is still inside it would crash the process. The binding releases callback storage only after libdatachannel can no longer call it. Two facts of libdatachannel make this possible:

- Replacing a callback (here, with `NULL`) waits for a running call of that callback to return, and later events find no callback.
- The state-change callback is the exception: when a peer reaches the closed state, libdatachannel detaches that callback from the peer and calls it once more, so replacing it does not wait for that last call.

Closing a channel:

1. wait until no operation is using the channel;
2. replace the open, closed, error, available and low-buffer callbacks with `NULL`;
3. `rtcClose`, then drop the messages still queued natively (this also releases a native receiver waiting for room in a full queue), then `rtcDeleteDataChannel`;
4. free the five callback entry points and remove the channel from its peer.

Closing a peer:

```mermaid
sequenceDiagram
    participant H as closePeer (Haskell thread)
    participant C as libdatachannel
    participant S as state callback (native thread)
    H->>C: set description, candidate, gathering, new-channel callbacks to NULL
    Note over H,C: each reset waits for a running call
    H->>H: close every channel of the peer, and incoming channels never delivered
    H->>C: rtcClosePeerConnection
    C-->>S: state Closed (last call, detached from the peer)
    S->>H: raise the closed flag
    H->>H: wait for the flag (at most 10 seconds)
    H->>C: rtcDeletePeerConnection
    H->>H: free the five callback entry points
```

If the closed state is not reported within ten seconds, the state callback's entry point is kept allocated instead of freed: a small leak is preferred to a native thread entering freed code. In the test suite the confirmation arrives well within the bound (the 100-cycle test takes about nine seconds in total).

If resetting a callback fails, that handle's entry points are kept for the same reason, and the failure is raised once the rest of the teardown has run.

Closing the runtime closes every peer it still owns and then calls `rtcCleanup`, which waits for libdatachannel's threads to finish. `rtcCleanup` is process-wide, so one runtime should be open at a time.

## What is not covered

- The binding does not set libdatachannel's message callback; messages are always pulled. A callback-driven fast path could be added without changing the API.
- Logging goes to libdatachannel's default sink (standard output) at the chosen level; there is no Haskell log callback.
- Media tracks and WebSockets are outside milestone 1.
