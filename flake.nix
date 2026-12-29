{
  description = "kradalby's shared Nix flake library: cache-friendly Go checks and toolchain.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    # Dogfoods goSource: go.dev's source, newer than nixpkgs' Go.
    go = {
      url = "https://go.dev/dl/go1.27.4.src.tar.gz";
      flake = false;
    };
  };

  outputs =
    { self
    , nixpkgs
    , flake-utils
    , treefmt-nix
    , go
    }:
    let
      ciTools = pkgs: map pkgs.lib.getBin [
        pkgs.bash
        pkgs.coreutils
        pkgs.curl
        pkgs.findutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.gnutar
        pkgs.jq
        pkgs.zstd
      ];
    in
    {
      lib = import ./lib/go.nix { inherit treefmt-nix; };

      # What flake.yml runs its steps with, per runner as GitHub names them.
      ciTools = nixpkgs.lib.mapAttrs
        (_: system: toString (ciTools nixpkgs.legacyPackages.${system}))
        {
          Linux-X64 = "x86_64-linux";
          Linux-ARM64 = "aarch64-linux";
          macOS-ARM64 = "aarch64-darwin";
        };
    }
    # eachDefaultSystem still lists x86_64-darwin, which nixpkgs 26.11 dropped:
    # evaluating any output for it throws.
    // flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        kn = self.lib;
        example = kn.callGoApp pkgs go ./examples/minimal/package.nix { };
        # Dogfood the helpers against a minimal module so the lib has its own CI.
        common = {
          inherit pkgs;
          root = ./examples/minimal;
          pname = "example";
          vendorHash = null;
          goSource = go;
          package = example;
          prettier = true; # dogfood web/doc formatting (examples/minimal/README.md)
          # Dogfood the formatter escape hatches: shfmt is not a program this
          # lib enables, and "sh" is not an extension it collects, so
          # examples/minimal/hello.sh is only reached if both knobs work.
          fmtExts = [ "sh" ];
          treefmtExtra = {
            programs.shfmt.enable = true;
            # prettier 3.8 reads .editorconfig and walks *past* the project
            # root to find one, so a developer's ~/.editorconfig restyles the
            # tree locally while the sandboxed check — which has no home dir —
            # disagrees. Pin it off so both see the same rules.
            settings.formatter.prettier.options = [ "--no-editorconfig" ];
          };
        };
      in
      {
        packages.default = example;
        formatter = kn.formatter common;
        devShells.default = pkgs.mkShell {
          packages =
            let
              t = kn.goDevTools common;
            in
            [ t.go t.gopls t.golangci-lint t.gofumpt pkgs.prek pkgs.gnumake ];
        };
        checks = {
          build = example;
          gotest = kn.goTest common;
          golangci-lint = kn.goLint common;
          generate = kn.goGenerate common;
          formatting = kn.goFormat common;
        }
        # The same on every system, so one is enough.
        // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          ci-plan = pkgs.runCommand "ci-plan" { nativeBuildInputs = ciTools pkgs ++ [ pkgs.yq-go pkgs.nodejs ]; } ''
            bash ${./tests/plan.sh} ${./.github/workflows/flake.yml}
            touch $out
          '';
        };
      }
    );
}
