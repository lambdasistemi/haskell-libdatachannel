# Data channels

Milestone 1 lets two applications exchange reliable, ordered messages over WebRTC. The caller chooses how to exchange session descriptions and ICE candidates. Wait for gathering to complete before exporting a complete description, or forward description and candidate events incrementally. Media (tracks, RTP/RTCP and packetizers) and WebSockets are outside this milestone and may follow later.

## Resource and event contract

Bracket a runtime, peer connection and outgoing channel. Each incoming channel belongs to its peer. Explicit close is idempotent and parent teardown closes children. Operations on a closed handle raise a typed exception. A native failure identifies the failed C call and error code.

Native callbacks enqueue events per handle. Haskell consumers read them on their own threads. Callback storage stays alive until native callbacks have stopped. The binding uses IO and introduces no global mutable state. A message is a strict ByteString, including binary zero bytes. Applications can read the maximum message size, inspect the buffered amount and wait for a low-buffer event before sending more data.

## Running checks

From the checkout run:

```sh
nix develop -c cabal build
nix develop -c cabal test --test-show-details=direct
nix build .#checks.x86_64-linux.acceptance
```

The Linux test runner creates a private network namespace with a single local ICE address. The kernel routes traffic for that address through loopback. The namespace has no default route. Tests require unprivileged user namespaces and the dummy network driver.

The Hspec suite exercises complete and trickled descriptions, both traffic directions, binary messages up to the negotiated maximum, FIFO delivery, backpressure, teardown races, exception cleanup and 100 connection cycles. Four senders and four event consumers share one channel pair with four RTS capabilities. Two more cases launch aiortc as an independent offerer or answerer and exchange SDP over pipes.

The public API starts with explicit failing stubs. Until native bindings are implemented, the expected result is a compiled suite whose examples fail at runtime acquisition.
