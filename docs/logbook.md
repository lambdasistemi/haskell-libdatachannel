# Development logbook

## December 10, 2026

Milestone 1 opened with a [Cabal package and CI scaffold](https://github.com/lambdasistemi/haskell-libdatachannel/pull/1). The [public interface and acceptance suite](https://github.com/lambdasistemi/haskell-libdatachannel/pull/2) cover complete descriptions, trickled candidates, binary channels and independent peers. The initial interface uses explicit failing stubs.

The [data-channel binding](https://github.com/lambdasistemi/haskell-libdatachannel/pull/3) implements that interface; the whole acceptance suite passes, including both aiortc roles. Making it pass reliably exposed three upstream defects in libdatachannel 0.24.1 and its backends, which set the teardown order and the choice of libjuice over libnice ([How the binding works](abstraction.md)).
