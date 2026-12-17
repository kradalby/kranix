# Cache-friendly Go flake checks, one function per check.
#
#   lib.goBuild    common   → packages.default / checks.build
#   lib.goTest     common   → checks.gotest        (+ goRace / goSkip)
#   lib.goLint     common   → checks.golangci-lint
#   lib.goGenerate common   → checks.generate      (go generate drift)
#   lib.goFormat   common   → checks.formatting    (treefmt)
#   lib.formatter  common   → formatter            (`nix fmt`)
#   (lib.prometheusRules lives in prometheus.nix)
#
# `common` is one attrset shared across the calls; each function takes `...`
# and ignores keys it doesn't use:
#
#   common = { inherit pkgs; root = ./.; pname = "app";
#              vendorHash = "sha256-…"; goSource = inputs.go; };
#
# Each check's src is fileset-filtered to only its inputs, so unrelated edits
# hit the binary cache instead of rebuilding. Tests/lint run fully offline:
# vendored goModules tree (-mod=vendor), or GOPROXY=off when vendorHash = null.
{ treefmt-nix }:
let
  # Go from a go.dev source tarball (`src`, e.g. a tack/flake input named `go`),
  # built with pkgs' recipe for its major so the recipe's patches fit; go_latest
  # when pkgs has none for that major yet. withGo rebuilds a nixpkgs Go tool
  # with it.
  goToolchain =
    pkgs: src:
    let
      lib = pkgs.lib;
      version = lib.removePrefix "go" (lib.head (lib.splitString "\n" (builtins.readFile "${src}/VERSION")));
      mm = lib.versions.majorMinor version;
      # The compiler runs on the build machine, as nixpkgs' buildGoNNNModule
      # uses buildPackages.go_1_NN; same derivation when not cross-compiling.
      bp = pkgs.buildPackages;
      go = (bp."go_${lib.replaceStrings [ "." ] [ "_" ] mm}" or bp.go_latest).overrideAttrs {
        inherit version src;
      };
      # Not pkgs.buildGoModule.override: overlays that alias it recurse.
      buildGoModule = pkgs.callPackage "${pkgs.path}/pkgs/build-support/go/module.nix" { inherit go; };
      # Every buildGoNNNModule too: a tool built on an older Go cannot read the
      # newer Go's export data (golangci-lint pins one major behind).
      # Their own test suites assert the Go they were released for, so a newer
      # pinned Go fails them (stable's delve, staticcheck); the tools still work.
      withGo =
        pkg:
        (pkg.override (
          args:
          builtins.intersectAttrs args (
            { inherit go buildGoModule; buildGoLatestModule = buildGoModule; }
            // lib.genAttrs (builtins.filter (n: builtins.match "buildGo[0-9]+Module" n != null) (builtins.attrNames args)) (
              _: buildGoModule
            )
          )
        )).overrideAttrs
          { doCheck = false; };
    in
    { inherit go buildGoModule withGo; };

  # The repo's Go: goSource's toolchain, else goPkg, else pkgs.go.
  toolchainFor =
    { pkgs, goSource ? null, goPkg ? null, ... }:
    if goSource != null then
      goToolchain pkgs goSource
    else
      let
        go = if goPkg != null then goPkg else pkgs.go;
      in
      {
        inherit go;
        buildGoModule = pkgs.callPackage "${pkgs.path}/pkgs/build-support/go/module.nix" { inherit go; };
        withGo = p: p;
      };

  # A callPackage-style package.nix built with pkgs and the pinned Go. The one
  # place a repo's overlay, packages and module default build its app, so all
  # three are the same derivation on the same pkgs.
  callGoApp =
    pkgs: src: path: args:
    pkgs.callPackage path ({ inherit (goToolchain pkgs src) buildGoModule; } // args);

  # Private: derive the shared context once from the common args.
  mkCtx =
    { pkgs
    , root
    , pname ? "app"
    , version ? "0.0.0"
    , vendorHash
    , embedDirs ? [ ] # extra //go:embed dirs, e.g. [ (root + "/static") ]
    , extraSrc ? [ ] # extra files/dirs tests read, e.g. [ (root + "/fixture.json") ]
    , excludeSrc ? [ ] # dirs to drop, e.g. a nested module [ (root + "/provider") ]
    , subPackages ? null # buildGoModule subPackages, e.g. [ "cmd/app" ]
    , ldflags ? [ ] # buildGoModule ldflags
    , env ? { } # buildGoModule env, e.g. { CGO_ENABLED = "0"; }
    , proxyVendor ? false # fetch via `go mod download` (module proxy) instead
      # of `go mod vendor`; needed when deps live only behind a build tag
      # (e.g. //go:build e2e), which `go mod vendor` drops.
    , package ? null # the repo's own package (callGoApp); checks reuse its
      # goModules instead of building a second copy of the app.
    , goCache ? null # a derivation whose setup hook seeds $TMPDIR/go-cache with
      # precompiled deps (e.g. numtide/build-go-cache); wired into the build and
      # every check so dep compilation is amortized across derivations. The
      # cache must be built with the same flags (-trimpath/-race/CGO) as its
      # consumer or Go's cache keys miss entirely.
    , ...
    }@args:
    let
      tc = toolchainFor args;
      goPkg = tc.go;
      lib = pkgs.lib;
      fs = lib.fileset;
      # Every directory named "testdata" anywhere under root — the `go test`
      # convention — so fixtures never need per-repo listing in extraSrc.
      # vendor/, node_modules/ and .git/ are pruned from the walk.
      testdataDirs = dir:
        lib.concatLists (lib.mapAttrsToList
          (n: t:
            if t != "directory" || n == "vendor" || n == "node_modules" || n == ".git"
            then [ ]
            else if n == "testdata"
            then [ (dir + "/${n}") ]
            else testdataDirs (dir + "/${n}"))
          (builtins.readDir dir));
      goSrc = fs.toSource {
        inherit root;
        # Whitelist Go inputs (incl. the repo's lint config so golangci-lint uses
        # it), minus any committed vendor/ tree (the checks vendor via goModules).
        fileset = fs.difference
          (fs.unions ([
            (root + "/go.mod")
            (fs.maybeMissing (root + "/go.sum"))
            (fs.fileFilter (f: f.hasExt "go") root)
            (fs.maybeMissing (root + "/.golangci.yml"))
            (fs.maybeMissing (root + "/.golangci.yaml"))
            (fs.maybeMissing (root + "/.golangci.toml"))
          ] ++ testdataDirs root ++ map fs.maybeMissing (embedDirs ++ extraSrc)))
          (fs.unions (map fs.maybeMissing ([ (root + "/vendor") ] ++ excludeSrc)));
      };
      pkg = if package != null then package else tc.buildGoModule ({
        inherit pname version vendorHash proxyVendor;
        src = goSrc;
        doCheck = false;
        inherit ldflags;
      }
      // lib.optionalAttrs (subPackages != null) { inherit subPackages; }
      // lib.optionalAttrs (env != { }) { inherit env; }
      // lib.optionalAttrs (goCache != null) { nativeBuildInputs = [ goCache ]; });
      # $TMPDIR/go-cache matches nixpkgs' buildGoModule and build-go-cache's
      # setup hook, so a goCache seed lands where go actually looks.
      goEnv = ''
        export HOME=$TMPDIR
        export GOCACHE=$TMPDIR/go-cache
        # go's -p and -parallel both default to GOMAXPROCS, i.e. every visible
        # CPU. buildGoModule passes -p $NIX_BUILD_CORES; these hand-rolled
        # derivations must opt in or they oversubscribe a shared builder.
        export GOMAXPROCS=''${NIX_BUILD_CORES:-1}
      '' + (if vendorHash == null then ''
        export GOFLAGS=-mod=mod
        export GOPROXY=off
      '' else if proxyVendor then ''
        # goModules is the module download cache (proxy layout); serve it as a
        # file:// GOPROXY so tag-only deps resolve offline under -mod=mod.
        export GOFLAGS=-mod=mod
        export GOPROXY=file://${pkg.goModules}
        export GOSUMDB=off
      '' else ''
        export GOFLAGS=-mod=vendor
        ln -s ${pkg.goModules} vendor
      '');
    in
    { inherit pkgs lib goSrc pkg goEnv pname goPkg goCache tc; };

  # Read the module path from a repo's go.mod (the `module <path>` line), used
  # as goimports' `-local` prefix so the repo's own packages group last.
  goModuleOf = pkgs: root:
    let
      ml = pkgs.lib.findFirst (l: pkgs.lib.hasPrefix "module " l) null
        (pkgs.lib.splitString "\n" (builtins.readFile (root + "/go.mod")));
    in
    if ml == null then null else pkgs.lib.elemAt (pkgs.lib.splitString " " ml) 1;

  # goFmt picks the Go formatter: "gofumpt" (default), "gofmt", or "off"
  # (nix-only; let golangci-lint enforce Go formatting). nixFmt picks the Nix
  # formatter: "nixfmt" (default, RFC 166), "nixpkgs-fmt", or "off". prettier
  # adds web/doc formatting (md, yaml, ts, css, …) for repos that ship those.
  # localPrefix (the go module path) makes goimports group local imports last.
  # goPkg is the repo's Go: gofmt and goimports must be at least as new as the
  # go.mod `go` line, or they cannot parse the code / try to fetch a toolchain.
  #
  # treefmtExtra is recursively merged *over* this base module, so a repo can
  # bolt on formatters this lib knows nothing about (programs.elm-format.enable)
  # and replace a setting the base picked (settings.formatter.<f>.options).
  # recursiveUpdate rather than a second module: within one module a leaf can be
  # replaced outright, whereas the module system would either concatenate
  # (list-typed options) or fail on conflicting definitions. Overriding what
  # treefmt-nix's *own* program modules define still needs lib.mkForce there.
  treefmtFor =
    pkgs:
    { goFmt ? "gofumpt"
    , nixFmt ? "nixfmt"
    , prettier ? false
    , localPrefix ? null
    , tc
    , treefmtExtra ? { }
    }:
    let
      # goimports shells out to `go`, and gotools only *appends* nixpkgs'
      # default go to PATH, so prepend the repo's Go. With goSource the tools
      # themselves are rebuilt on that Go too; with goPkg alone they are not,
      # so a newer Go costs no rebuild.
      goimports = pkgs.writeShellScriptBin "goimports" ''
        PATH=${tc.go}/bin''${PATH:+:$PATH} exec ${tc.withGo pkgs.gotools}/bin/goimports "$@"
      '';
    in
    treefmt-nix.lib.evalModule pkgs (pkgs.lib.recursiveUpdate
      {
        projectRootFile = "go.mod";
        programs = {
          gofumpt = { enable = goFmt == "gofumpt"; package = tc.withGo pkgs.gofumpt; };
          gofmt = { enable = goFmt == "gofmt"; package = tc.go; };
          goimports = { enable = goFmt != "off"; package = goimports; };
          nixfmt.enable = nixFmt == "nixfmt";
          nixpkgs-fmt.enable = nixFmt == "nixpkgs-fmt";
          prettier.enable = prettier;
        };
        settings.formatter = pkgs.lib.optionalAttrs (goFmt != "off" && localPrefix != null) {
          goimports.options = [ "-w" "-local" localPrefix ];
        };
      }
      treefmtExtra);

  # Default extensions prettier owns; the goFormat fileset opts these in when
  # enabled. Override per-repo via `prettierExts` (e.g. drop json for repos with
  # hand-formatted json testdata).
  defaultPrettierExts = [ "css" "html" "js" "json" "jsx" "md" "mdx" "scss" "ts" "tsx" "vue" "yaml" "yml" ];
in
{
  inherit goToolchain callGoApp;

  goBuild = args: (mkCtx args).pkg;

  # The repo's Go plus the usual Go dev tools built on it, for a devShell's
  # `packages`. Take only what the repo uses.
  goDevTools =
    args:
    let
      tc = toolchainFor args;
    in
    {
      inherit (tc) go;
    }
    // builtins.mapAttrs (_: tc.withGo) {
      inherit (args.pkgs) gopls gotools golangci-lint gofumpt delve go-tools govulncheck;
    };

  # nativeCheckInputs: extra tools on PATH during the test (e.g. softhsm, a db).
  # testEnv: extra shell run before `go test` (export integration env, etc.).
  # testPackages: package pattern(s) to test, defaults to the whole module.
  # testExclude: import-path substrings to drop from the package list (kept in
  #   source so dependents still compile), e.g. [ "/integration" ] for a Docker
  #   suite that can't run in the sandbox.
  # goTags: build tags, e.g. [ "e2e" ]. name: override the derivation name.
  # testFlags: extra `go test` flags, e.g. [ "-timeout=60m" ].
  # testWrapper: command the test runs under, e.g. "xvfb-run" for browser suites.
  # retries: rerun a failing suite up to N times; for flaky integration/browser
  #   suites on shared builders (pair with -failfast in testFlags to keep a
  #   flaky attempt cheap). A real failure fails every attempt.
  goTest =
    { goSkip ? [ ]
    , goRace ? false
    , nativeCheckInputs ? [ ]
    , testEnv ? ""
    , testPackages ? "./..."
    , testExclude ? [ ]
    , goTags ? [ ]
    , testFlags ? [ ]
    , testWrapper ? ""
    , retries ? 1
    , name ? null
    , ...
    }@args:
    let
      c = mkCtx args;
      raceFlag = c.lib.optionalString goRace "-race";
      tagsFlag = c.lib.optionalString (goTags != [ ]) "-tags=${c.lib.concatStringsSep "," goTags}";
      skipFlag = c.lib.optionalString (goSkip != [ ]) "-skip '${c.lib.concatStringsSep "|" goSkip}'";
      flagsStr = c.lib.concatStringsSep " " testFlags;
      # Resolve the package set at build time so excluded packages stay in the
      # source tree (dependents still compile) but are not themselves tested.
      pkgList =
        if testExclude == [ ]
        then testPackages
        else "$(go list ${testPackages} | grep -vE '${c.lib.concatStringsSep "|" testExclude}')";
      wrapper = c.lib.optionalString (testWrapper != "") "${testWrapper} ";
      testCmd = "${wrapper}go test ${raceFlag} ${tagsFlag} ${flagsStr} ${skipFlag} ${pkgList}";
    in
    c.pkgs.stdenv.mkDerivation {
      name = if name != null then name else "${c.pname}-gotest";
      src = c.goSrc;
      nativeBuildInputs = [ c.goPkg ]
        ++ c.lib.optional (c.goCache != null) c.goCache
        ++ nativeCheckInputs;
      buildPhase = ''
        ${c.goEnv}
        ${testEnv}
      '' + (if retries == 1 then ''
        ${testCmd}
      '' else ''
        ok=
        for attempt in $(seq 1 ${toString retries}); do
          echo "go test attempt $attempt/${toString retries}"
          if ${testCmd}; then
            ok=1
            break
          fi
        done
        [ -n "$ok" ] || {
          echo "go test failed after ${toString retries} attempts" >&2
          exit 1
        }
      '');
      installPhase = "touch $out";
    };

  # golangciLint: override the golangci-lint package (e.g. one built with a
  # newer Go when go.mod targets a version above nixpkgs' default).
  goLint =
    { golangciLint ? null, ... }@args:
    let
      c = mkCtx args;
      gcl = if golangciLint != null then golangciLint else c.tc.withGo c.pkgs.golangci-lint;
    in
    c.pkgs.stdenv.mkDerivation {
      name = "${c.pname}-golangci-lint";
      src = c.goSrc;
      nativeBuildInputs = [ c.goPkg gcl ]
        ++ c.lib.optional (c.goCache != null) c.goCache;
      buildPhase = ''
        ${c.goEnv}
        export GOLANGCI_LINT_CACHE=$TMPDIR/golangci
        golangci-lint run ./...
      '';
      installPhase = "touch $out";
    };

  # `go generate` drift check: regenerate in the sandbox and fail if the
  # committed output differs. generateCommand: override the generate invocation
  # (e.g. to exclude packages that need the network). preGen/postGen: shell run
  # before/after generation — stage inputs the generators need (node_modules,
  # …) in preGen and remove them again in postGen so they don't show up in the
  # drift diff. The src must carry every file the generators read *and* every
  # generated file (use extraSrc); a missing input fails loudly here.
  goGenerate =
    { generateCommand ? "go generate ./..."
    , nativeCheckInputs ? [ ]
    , preGen ? ""
    , postGen ? ""
    , name ? null
    , ...
    }@args:
    let
      c = mkCtx args;
    in
    c.pkgs.stdenv.mkDerivation {
      name = if name != null then name else "${c.pname}-gogenerate";
      src = c.goSrc;
      nativeBuildInputs = [ c.goPkg ]
        ++ c.lib.optional (c.goCache != null) c.goCache
        ++ nativeCheckInputs;
      buildPhase = ''
        ${c.goEnv}
        cp -R . "$TMPDIR/pristine"
        ${preGen}
        ${generateCommand}
        ${postGen}
        if ! diff -ru --no-dereference "$TMPDIR/pristine" .; then
          echo "ERROR: go generate produced changes — regenerate and commit." >&2
          exit 1
        fi
      '';
      installPhase = "touch $out";
    };

  # fmtExclude: dirs/files to skip (generated code, vendored deploy configs, …).
  # prettier: also format web/doc files (md, yaml, ts, css, …) via prettier.
  # fmtExts: extra extensions to pull into the check's source, for formatters
  #   wired up through treefmtExtra, e.g. [ "elm" ] with programs.elm-format.
  #   Without this the files are not in src at all, so no `programs` setting can
  #   reach them and the check silently formats nothing.
  # fmtInclude: extra paths for files an extension cannot name (extensionless
  #   scripts, dotfiles a formatter reads), e.g. [ (root + "/Makefile") ].
  goFormat =
    { pkgs
    , root
    , fmtExclude ? [ ]
    , fmtExts ? [ ]
    , fmtInclude ? [ ]
    , goFmt ? "gofumpt"
    , nixFmt ? "nixfmt"
    , prettier ? false
    , prettierExts ? defaultPrettierExts
    , goImportsLocal ? goModuleOf pkgs root
    , treefmtExtra ? { }
    , ...
    }@args:
    let
      lib = pkgs.lib;
      fs = lib.fileset;
      # Prettier reads .editorconfig / .prettierrc for print width etc., so the
      # config must be in the source tree or the check disagrees with local runs.
      prettierConfig = map (f: fs.maybeMissing (root + "/${f}")) [
        ".editorconfig"
        ".prettierignore"
        ".prettierrc"
        ".prettierrc.json"
        ".prettierrc.yaml"
        ".prettierrc.yml"
        ".prettierrc.toml"
        ".prettierrc.js"
        "prettier.config.js"
      ];
      base = fs.unions ([
        (root + "/go.mod")
        (fs.fileFilter (f: f.hasExt "go") root)
        (fs.fileFilter (f: f.hasExt "nix") root)
      ] ++ lib.optional (fmtExts != [ ]) (fs.fileFilter (f: lib.any f.hasExt fmtExts) root)
      ++ map fs.maybeMissing fmtInclude
      ++ lib.optionals prettier
        ([ (fs.fileFilter (f: lib.any f.hasExt prettierExts) root) ] ++ prettierConfig));
      fileset =
        if fmtExclude == [ ]
        then base
        else fs.difference base (fs.unions (map fs.maybeMissing fmtExclude));
      fmtSrc = fs.toSource { inherit root; inherit fileset; };
    in
    (treefmtFor pkgs {
      inherit goFmt nixFmt prettier treefmtExtra;
      tc = toolchainFor args;
      localPrefix = goImportsLocal;
    }).config.build.check fmtSrc;

  # Same treefmt module as goFormat, so `nix fmt` and the check cannot disagree.
  formatter =
    { pkgs
    , root
    , goFmt ? "gofumpt"
    , nixFmt ? "nixfmt"
    , prettier ? false
    , goImportsLocal ? goModuleOf pkgs root
    , treefmtExtra ? { }
    , ...
    }@args:
    (treefmtFor pkgs {
      inherit goFmt nixFmt prettier treefmtExtra;
      tc = toolchainFor args;
      localPrefix = goImportsLocal;
    }).config.build.wrapper;
}
