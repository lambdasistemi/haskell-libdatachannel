{
  description = "WebRTC data channels for Haskell";
  inputs = {
    haskellNix.url = "github:input-output-hk/haskell.nix/04f3b8ad4063be341cb773e79c3ff3d88f2cb6d7";
    hackageNix = { url = "github:input-output-hk/hackage.nix"; flake = false; };
    haskellNix.inputs.hackage.follows = "hackageNix";
    nixpkgs.follows = "haskellNix/nixpkgs-unstable";
    rtcPkgs.url = "github:NixOS/nixpkgs/5adc50831c259f87faeb09ddf930d43597197473";
  };
  outputs = { self, haskellNix, nixpkgs, rtcPkgs, ... }:
    let
      system = "x86_64-linux";
      rtc = rtcPkgs.legacyPackages.${system};
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ haskellNix.overlay (final: prev: {
          datachannel = final.callPackage (rtcPkgs + "/pkgs/by-name/li/libdatachannel/package.nix") {};
        }) ];
      };
      python = rtc.python3.withPackages (ps: [ ps.aiortc ]);
      project = pkgs.haskell-nix.cabalProject' {
        src = ./.;
        compiler-nix-name = "ghc9123";
        shell = {
          exactDeps = true;
          tools = { cabal = {}; fourmolu = {}; hlint = {}; };
          buildInputs = [ pkgs.just pkgs.datachannel python pkgs.iproute2 pkgs.util-linux ];
        };
        modules = [{
          packages.libdatachannel.components.tests.acceptance.build-tools = [ python pkgs.iproute2 pkgs.util-linux ];
        }];
      };
      components = project.hsPkgs.libdatachannel.components;
    in {
      packages.${system} = { default = components.library; acceptance = components.tests.acceptance; };
      checks.${system}.acceptance = project.hsPkgs.libdatachannel.checks.acceptance;
      devShells.${system}.default = project.shell;
    };
}
