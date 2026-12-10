# Haskell bindings to libdatachannel

Milestone 1 targets WebRTC data channels. A Haskell application can take either role, exchange complete descriptions or trickle ICE candidates, and send ordered, reliable binary messages. The application supplies its own signaling transport. Media (tracks, RTP/RTCP and packetizers) and WebSocket support may follow in later milestones.

## Development

Run `nix develop`, then `cabal build` and `cabal test --test-show-details=direct`. Run `nix flake check` for the packaged checks. The Linux development shell includes GHC 9.12.3, the native library and Python with aiortc. Cabal links the shared library with `extra-libraries: datachannel`. The upstream CMake install supplies the header and library.

The acceptance suite uses a private Linux network namespace and runs its Python peer over pipes. [How the binding works](docs/abstraction.md) describes the callback threads, event queues and teardown order.

The package is experimental. Release automation is deferred until the library has an implemented API and a source release policy. The Cabal binary release planner requires executable artifacts. This package exposes a library.

See the [milestone contract](docs/index.md) and [documentation site](https://lambdasistemi.github.io/haskell-libdatachannel/). Licensed under Apache-2.0.
