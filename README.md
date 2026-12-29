# kranix

kradalby's shared Nix flake library: cache-friendly checks, one function per check, composed in
your flake's `checks` so `nix build .#checks.<system>.<name>` is the CI gate.

## Use

```nix
{
  inputs = {
    nixpkgs.url = "nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    kranix.url = "github:kradalby/kranix";
    kranix.inputs.nixpkgs.follows = "nixpkgs"; # required: shared store paths / cache
  };

  outputs = { self, nixpkgs, flake-utils, kranix, ... }:
    # not eachDefaultSystem: nixpkgs 26.11 dropped x86_64-darwin
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        kn = kranix.lib;
        common = {
          inherit pkgs;
          root = ./.;
          pname = "myapp";
          version = "0.1.0";
          vendorHash = "sha256-…"; # null if dep-free or vendored in-tree
          goSource = inputs.go;    # optional: go.dev source tarball, see below
        };
      in
      {
        packages.default = kn.goBuild common;
        formatter = kn.formatter common;
        checks = {
          build = kn.goBuild common;
          gotest = kn.goTest common;
          golangci-lint = kn.goLint common;
          formatting = kn.goFormat common;
        };
      });
}
```

## Functions (Go)

| Function             | Output                          | Notes                                                                   |
| -------------------- | ------------------------------- | ----------------------------------------------------------------------- |
| `goBuild common`     | `buildGoModule` package         | use for `packages.default` and `checks.build`                           |
| `goTest common`      | `go test ./...` check           | `goRace = true` adds `-race` (CGO); `goSkip = [ "Pat" ]`; `testWrapper = "xvfb-run"`; `retries = 3` for flaky suites |
| `goLint common`      | `golangci-lint run ./...` check | full tree                                                               |
| `goGenerate common`  | `go generate` drift check       | regenerates in the sandbox, fails on diff; `generateCommand`, `preGen`/`postGen` |
| `goFormat common`    | treefmt check                   | gofumpt + goimports + nixfmt; `prettier = true` adds web/doc files      |
| `formatter common`   | `nix fmt` wrapper               | the flake's `formatter` output                                          |
| `goDevTools common`  | attrset of tools                | `go`, gopls, gotools, golangci-lint, gofumpt, delve, go-tools, govulncheck on the repo's Go, for a devShell |
| `goToolchain pkgs src` | `{ go, buildGoModule, withGo }` | Go from a go.dev source tarball; `withGo pkg` rebuilds a nixpkgs Go tool on it |
| `callGoApp pkgs src ./package.nix {}` | the repo's package | `pkgs.callPackage` plus the pinned `buildGoModule`; overlay, `packages` and module default all use it |

## Go toolchain

nixpkgs lags Go releases. Set `goSource` to go.dev's source tarball (a flake or
tack input named `go`) and every function uses Go built from it, with nixpkgs'
recipe for that major: the package, tests, golangci-lint, gofumpt and
goimports. Without it, `goPkg` (default `pkgs.go`) is used as before.

Build the app once, from a callPackage-style `package.nix`, and pass it to the
checks as `package` so they reuse it instead of building a second copy:

```nix
callApp = pkgs: kn.callGoApp pkgs inputs.go ./package.nix { };
overlays.default = final: _: { myapp = callApp final; };
packages.default = callApp pkgs;            # nixpkgs.legacyPackages.${system}
checks.build = callApp pkgs;                # common.package = callApp pkgs;
# module: package option default = callApp pkgs;  (the host's pkgs)
```

`common` keys: `pkgs`, `root`, `pname`, `vendorHash` (required); `version`, `goSource`, `package`, `goPkg`,
`embedDirs` (extra `//go:embed` dirs), `extraSrc`, `excludeSrc`, `goSkip`, `goRace`,
`goTags`, `proxyVendor`, `goCache`, `prettier`, `fmtExclude`, `fmtExts`, `fmtInclude`,
`goFmt`, `nixFmt`, `treefmtExtra` (optional). Each function takes `...` and ignores keys
it doesn't use, so one `common` set drives them all.

`goCache` accepts a derivation whose setup hook seeds `$TMPDIR/go-cache` with
precompiled dependencies (e.g. [numtide/build-go-cache](https://github.com/numtide/build-go-cache));
it is wired into the build and every check. Go's cache keys include build flags, so
the cache must be built with the same `-trimpath`/`-race`/CGO configuration as its
consumer or every lookup misses.

`prettier = true` formats md/yaml/ts/js/css/scss/sass/html/json through prettier in
addition to the Go/Nix formatters (off by default; `fmtExclude` drops paths, e.g.
generated dirs).

## Formatting

`goFormat` and `formatter` share one treefmt module, so `nix fmt` and the check can
never disagree. `goFmt` selects the Go formatter — `"gofumpt"` (default), `"gofmt"`,
or `"off"` (Nix only; let golangci-lint enforce Go formatting). `nixFmt` selects the
Nix formatter — `"nixfmt"` (default, [RFC 166]), `"nixpkgs-fmt"`, or `"off"`.
`gofmt` and `goimports` run with `goPkg`, so a `go.mod` newer than nixpkgs' default
Go formats offline instead of failing to fetch a toolchain.

> **The Nix default changed** from `nixpkgs-fmt` to `nixfmt`. Repos pin this flake in
> their `flake.lock`, so nothing moves until `nix flake update`; when it does, `.nix`
> files need reformatting (`nix fmt`) or the `formatting` check goes red. Set
> `nixFmt = "nixpkgs-fmt"` to stay on the old formatter.

`treefmtExtra` is the escape hatch for anything the knobs above do not cover: an
attrset [recursively merged][recursiveUpdate] *over* the base treefmt module, so it can
enable formatters this lib knows nothing about and replace settings the base picked.

```nix
common = {
  # …
  prettier = true;
  fmtExts = [ "elm" ];            # widen the check's source beyond go/nix/prettier
  treefmtExtra = {
    programs.elm-format.enable = true;
    settings.formatter.prettier.options = [ "--no-editorconfig" ];
  };
};
```

`fmtExts` matters because `goFormat`'s source is fileset-filtered: a file that is not
in the source cannot be formatted, no matter which `programs` are enabled — the check
would pass while formatting nothing. `fmtInclude` does the same for paths an extension
cannot name (extensionless scripts, a `Makefile`, a dotfile a formatter reads).

Leaf values in `treefmtExtra` win over the base module. Overriding what treefmt-nix's
*own* program modules define (e.g. list-typed `options`, which the module system
concatenates) needs `lib.mkForce` in `treefmtExtra`.

Prettier reads `.editorconfig`, `.prettierignore` and `.prettierrc*` from the source
tree, so `goFormat` includes them when `prettier = true`. Prettier also walks *past*
the project root looking for `.editorconfig`: a repo without one picks up the
developer's `~/.editorconfig` locally while the sandboxed check (no home directory)
does not, and the two disagree. `settings.formatter.prettier.options =
[ "--no-editorconfig" ]` in `treefmtExtra` closes that gap.

[RFC 166]: https://github.com/NixOS/rfcs/pull/166
[recursiveUpdate]: https://nixos.org/manual/nixpkgs/stable/#function-library-lib.attrsets.recursiveUpdate

## CI

`flake.yml` is a reusable workflow that builds a whole flake: `checks`, `packages`,
`devShells`, `nixosConfigurations`, `darwinConfigurations` and `homeConfigurations`, on
x86_64 and aarch64 Linux and Apple Silicon. It evaluates once and only builds what no
cache holds, so the caller never changes when the flake does:

```yaml
# .github/workflows/ci.yml
name: CI
on:
  push:
    branches: [main]
  pull_request:
permissions: {}
jobs:
  nix:
    uses: kradalby/kranix/.github/workflows/flake.yml@main
    permissions:
      contents: read
      actions: read
      id-token: write
```

Require `nix / result` in branch rules; the other job names follow the flake.
Builds read the Actions cache first, then tsnixcache. Only pushes to `main` upload to
tsnixcache, and those builds skip the Actions cache, because its contents are unsigned.
Not in a fork: its `main` is what others merged upstream.
Pushes to `main` also save the flake's inputs, so a pull request does not download them again.
Each path is uploaded as soon as it is built, by `tsnixcache watch` from tsnixcache's `main`.

If the Actions cache cannot be set up, the build goes on without it. Only a Mac build
that needs something built on Linux in the same run then fails, unless it publishes.

In a repo that `kradalby` does not own, the same caller works, with these differences:

- No tsnixcache, neither to read nor to upload. Builds use the Actions cache and
  cache.nixos.org, also on `main`. There is nothing to configure.
- The caller still has to grant `id-token: write`, because the jobs ask for it. GitHub
  refuses to start the run otherwise. This workflow does not use the token there.
- Only pushes to `main` save the flake's inputs. With another default branch, most pull
  requests download them each time.

The steps take their tools (`ciTools`, nix-eval-jobs) from kranix's `flake.lock`, not from
the runner image. Only bash is the runner's until nix is there.

Inputs, both optional: `systems` limits what is built, for example
`aarch64-linux aarch64-darwin`. `raspberry-pi-cache: true` also trusts the
nixos-raspberrypi cache, for flakes with a Pi.

### Runners

- **Mac**: at most one per run, after Linux has passed, and only when something real is
  missing: a check, or a derivation without `preferLocalBuild`. That flag marks config
  files and symlink trees. They are evaluated, not built, so a mistake in one shows up on
  the Mac that uses it. A darwin system whose packages are cached needs no runner.
  When GitHub finds no Mac and cancels the job, the run asks once more by itself.
- **arm Linux**: one for all checks and shells, with the packages they need. One for each
  other package and each host. Linux builds inside a darwin system, like a VM image, run
  here too.
- **x86 Linux**: one per output. Set `meta.hestia.group = "small"` on checks that should
  share one; a group must stay within one system.

Call this workflow at `@main`, never a tag or commit: a fix here then reaches every repo
at once. All other actions are tags, locked to commits in `.github/workflows/actions.lock`,
in the caller and here. After changing a `uses:`, run `gh actions-lock`; it leaves this
workflow out. `checks.x86_64-linux.ci-plan` tests how runners are planned.

Rerun failed jobs within a week; after that, rerun all jobs.

## Other options

`proxyVendor = true` fetches deps via the module proxy (`go mod download`) instead
of `go mod vendor`, so build-tag-only deps (e.g. a `//go:build e2e` import) resolve
offline. It yields a different `vendorHash` than vendor mode — give that lane its own.

Each check's `src` is `lib.fileset`-filtered to only its inputs, so unrelated edits
(docs, CI, other lockfile inputs) hit the binary cache instead of rebuilding. Every
directory named `testdata` (the `go test` convention) is included automatically,
anywhere in the tree; only `//go:embed` targets and unconventional fixtures need
`embedDirs`/`extraSrc`.
