# Runs the "Plan runners" step of flake.yml on small cases. nix is a stub that
# prints canned derivations, so no case needs a Mac, a store or a network.
# usage: plan.sh path/to/flake.yml
set -euo pipefail

export RUNNER_TEMP GITHUB_OUTPUT MATRIX
RUNNER_TEMP=$(mktemp -d)
GITHUB_OUTPUT=$RUNNER_TEMP/output
yq -r '.jobs.eval.steps[] | select(.id == "rows").run' "$1" >"$RUNNER_TEMP/step"

# The step calls nix through xargs, which needs a real program.
mkdir "$RUNNER_TEMP/bin"
printf '#!%s\ncat "$RUNNER_TEMP/show"\n' "$BASH" >"$RUNNER_TEMP/bin/nix"
chmod +x "$RUNNER_TEMP/bin/nix"
PATH=$RUNNER_TEMP/bin:$PATH

# job ATTR SYSTEM NAME [NEEDED...]: one line of nix-eval-jobs output
job() {
  jq -nc '$ARGS.positional as [$attr, $system, $name] | {
    attr: $attr, system: $system, drvPath: "/nix/store/\($name).drv",
    neededBuilds: ($ARGS.positional[3:] | map("/nix/store/\(.).drv"))
  }' --args "$@"
}

# drv NAME SYSTEM [cheap]: one derivation as nix shows it
drv() {
  jq -nc '{($ARGS.positional[0] + ".drv"): {
    system: $ARGS.positional[1],
    env: (if $ARGS.positional[2] then {preferLocalBuild: "1"} else {} end)
  }}' --args "$@"
}

# plan JOBS DRVS: prints "runner: derivations" for every planned job
plan() {
  echo "$1" >"$RUNNER_TEMP/jobs.jsonl"
  jq -s '{derivations: (add // {})}' <<<"$2" >"$RUNNER_TEMP/show"
  MATRIX=$(jq -sc '{include: map({name: .attr, system, os: "unused", installables: "\(.drvPath)^*"})}' <<<"$1")
  : >"$GITHUB_OUTPUT"
  bash --noprofile --norc -eo pipefail "$RUNNER_TEMP/step" >/dev/null || return
  sed 's/^[a-z]*=//' "$GITHUB_OUTPUT" |
    jq -r '.include[] | "\(.os) \(.name): \(.installables | gsub("/nix/store/|\\.drv\\^\\*"; ""))"'
}

expect() {
  if [ "$2" != "$3" ]; then
    printf 'FAIL %s\n--- want\n%s\n--- got\n%s\n' "$1" "$2" "$3"
    exit 1
  fi
  echo "ok $1"
}

fails() {
  if plan "$2" "$3" >/dev/null 2>&1; then
    echo "FAIL $1: planned instead of failing"
    exit 1
  fi
  echo "ok $1"
}

m=aarch64-darwin l=aarch64-linux x=x86_64-linux

expect "nothing missing needs no runner" "" "$(plan "" "")"

expect "a darwin system of config files needs no runner" "" \
  "$(plan "$(job darwinConfigurations.mac $m system etc)" "$(drv system $m cheap; drv etc $m cheap)")"

expect "a real mac build gets a mac, without the config files" \
  "macos-15 aarch64-darwin: tool" \
  "$(plan "$(job darwinConfigurations.mac $m system etc tool)" "$(drv system $m cheap; drv etc $m cheap; drv tool $m)")"

expect "a check runs even when it is cheap" \
  "macos-15 aarch64-darwin: fmt" \
  "$(plan "$(job checks.$m.fmt $m fmt)" "$(drv fmt $m cheap)")"

expect "linux parts of a mac build go to linux, cheap or not" \
  "ubuntu-24.04-arm aarch64-linux: image unit" \
  "$(plan "$(job darwinConfigurations.mac $m system image unit)" "$(drv system $m cheap; drv image $l; drv unit $l cheap)")"

expect "linux parts of a mac check are built too" \
  "$(printf '%s\n' "ubuntu-24.04-arm aarch64-linux: vm" "macos-15 aarch64-darwin: test")" \
  "$(plan "$(job checks.$m.test $m test vm)" "$(drv test $m; drv vm $l)")"

expect "a build is planned once" \
  "ubuntu-24.04-arm packages.$l.image: image" \
  "$(plan "$(job packages.$l.image $l image; job darwinConfigurations.mac $m system image)" "$(drv system $m cheap; drv image $l)")"

expect "arm checks and shells share a runner, x86 and hosts do not" \
  "$(printf '%s\n' "ubuntu-24.04-arm nixosConfigurations.pi: pi" "ubuntu-24.04 checks.$x.a: xa" "ubuntu-24.04 checks.$x.b: xb" "ubuntu-24.04-arm aarch64-linux: a shell")" \
  "$(plan "$(job checks.$l.a $l a; job devShells.$l.default $l shell; job nixosConfigurations.pi $l pi; job checks.$x.a $x xa; job checks.$x.b $x xb)" "")"

fails "an unknown system" "$(job darwinConfigurations.mac $m system odd)" "$(drv system $m cheap; drv odd riscv64-linux)"
fails "a derivation nobody could inspect" "$(job darwinConfigurations.mac $m system tool)" "$(drv system $m cheap)"
