build:
    cabal build all -O0

test:
    cabal test -O0 --test-show-details=direct

format:
    find src test -name '*.hs' -exec fourmolu -i {} +

format-check:
    find src test -name '*.hs' -print0 | xargs -0 fourmolu -m check

hlint:
    hlint src test

ci:
    nix flake check
