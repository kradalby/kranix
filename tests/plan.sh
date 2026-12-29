# Runs steps of flake.yml on small cases: which runners it plans, and when the
# result is green. nix and curl are stubs, so no case needs a Mac, a store or a
# network.
# usage: plan.sh path/to/flake.yml
set -euo pipefail

export RUNNER_TEMP GITHUB_OUTPUT GITHUB_STEP_SUMMARY TS_CLIENT_ID=id CACHED= UNSEEN= FETCHED=
RUNNER_TEMP=$(mktemp -d)
GITHUB_OUTPUT=$RUNNER_TEMP/output
GITHUB_STEP_SUMMARY=$RUNNER_TEMP/summary
yq -r '.jobs.eval.steps[] | select(.id == "rows").run' "$1" >"$RUNNER_TEMP/step"
yq -r '.jobs.eval.steps[] | select(.name == "Write selector").run' "$1" >"$RUNNER_TEMP/selector"
yq -r '.jobs.eval.steps[] | select(.name == "Evaluate").run' "$1" >"$RUNNER_TEMP/evaluate"
yq -r '.jobs.eval.steps[] | select(.name == "Look for the outputs in the caches").run' "$1" >"$RUNNER_TEMP/look"
yq -r '.jobs.result.steps[0].run' "$1" >"$RUNNER_TEMP/result"
yq -r 'explode(.) | .jobs.linux.steps[] | select(.name == "Upload to tsnixcache").run' "$1" >"$RUNNER_TEMP/upload"

mkdir "$RUNNER_TEMP/bin"
cat >"$RUNNER_TEMP/bin/nix" <<EOF
#!$BASH
[ "\$1" != run ] || { cat "$RUNNER_TEMP/evaluated"; exit; }
[ "\$1" != copy ] || { mkdir -p "$RUNNER_TEMP/linux-outputs"; echo "\${@:5}" >"$RUNNER_TEMP/copied"; exit; }
[ "\$1" != config ] || { echo "http://tsnixcache?priority=35 http://127.0.0.1:4117"; exit; }
cat "$RUNNER_TEMP/show"
EOF
# The dry run also finds what is in UNSEEN, which nix-eval-jobs did not, and can
# fetch the output named in FETCHED.
cat >"$RUNNER_TEMP/bin/nix-store" <<EOF
#!$BASH
[ "\$UNSEEN" != broken ] || { echo "error: no daemon" >&2; exit 1; }
if [ "\$UNSEEN" = flaky ] && [ ! -e "$RUNNER_TEMP/asked" ]; then
  touch "$RUNNER_TEMP/asked"
  printf 'error: unable to download x\ndon'"'"'t know how to build these paths:\n' >&2
  exit 0
fi
if [ "\$UNSEEN" = evicted ] && [ "\$NIX_CONFIG" != "substituters = http://tsnixcache?priority=35" ]; then UNSEEN=dangling; fi
[ "\$UNSEEN" != evicted ] || UNSEEN=
shift 2
{ echo "these derivations will be built:"
  for root; do
    [ "\$root" = "/nix/store/\$FETCHED.drv" ] ||
      jq -r --arg root "\$root" 'select(.drvPath == \$root) | "  " + (.drvPath, .neededBuilds[])' "$RUNNER_TEMP/jobs.jsonl"
  done
  [ "\$UNSEEN" != dangling ] || { echo "don't know how to build these paths:"; echo "  /nix/store/dangling"; exit 0; }
  [ -z "\$UNSEEN" ] || [ "\$UNSEEN" = flaky ] || echo "  /nix/store/\$UNSEEN.drv"
  echo "these paths will be fetched:"
  echo "  /nix/store/bash"; } >&2
EOF
# tsnixcache holds the outputs named in CACHED. It can be down, or break off.
cat >"$RUNNER_TEMP/bin/curl" <<EOF
#!$BASH
[ "\$CACHED" != down ] || { printf 000; exit 7; }
[ "\$CACHED" != broken ] || { printf 200; exit 18; }
[[ " \$* " = *" --head "* ]] || { echo "not a HEAD request" >&2; exit 2; }
name=\${!#}
name=\${name#http://tsnixcache/}
[ "\$name" != sick.narinfo ] || { printf 500; exit 0; }
[ "\$name" != slow.narinfo ] || { printf 000; exit 28; }
[[ " \$CACHED " = *" \${name%.narinfo} "* ]] && printf 200 || printf 404
EOF
chmod +x "$RUNNER_TEMP"/bin/*
PATH=$RUNNER_TEMP/bin:$PATH

# job ATTR SYSTEM NAME [NEEDED...]: one line of nix-eval-jobs output
job() {
  jq -nc '$ARGS.positional as [$attr, $system, $name] | {
    attr: $attr, system: $system, drvPath: "/nix/store/\($name).drv",
    neededBuilds: ($ARGS.positional[3:] | map("/nix/store/\(.).drv"))
  }' --args "$@"
}

# drv NAME SYSTEM real|cheap|fetch|unknown [INPUT[:OUTPUT]...]: one derivation as nix
# shows it. "fetch" is a fixed-output one, which has no path in its outputs, and
# "unknown" has a path nowhere. A library has a doc output as well.
drv() {
  jq -nc '$ARGS.positional as [$name, $system, $kind] | {($name + ".drv"): {
    system: $system,
    inputs: {drvs: ($ARGS.positional[3:] | map(split(":") | {(.[0] + ".drv"): {outputs: [.[1] // "out"]}}) | add // {})},
    outputs: (if $kind | IN("fetch", "unknown") then {out: {hash: "sha256-", method: "flat"}} else
      {out: {path: ($name + "-out")}} + if $name == "lib" then {doc: {path: "libdoc-doc"}} else {} end end),
    env: ({out: (if $kind == "unknown" then "/1rz4g4znpzjwh" else "/nix/store/\($name)-out" end)} + if $kind == "cheap" then {preferLocalBuild: "1"} else {} end)
  }}' --args "$@"
}

run() { bash --noprofile --norc -eo pipefail "$RUNNER_TEMP/$1"; }

# plan JOBS DRVS: prints "stage runner name: derivations" for every planned job
plan() {
  echo "$1" >"$RUNNER_TEMP/jobs.jsonl"
  jq -s '{derivations: (add // {})}' <<<"$2" >"$RUNNER_TEMP/show"
  : >"$GITHUB_OUTPUT"
  run step >"$RUNNER_TEMP/log" 2>&1 || { cat "$RUNNER_TEMP/log"; return 1; }
  sed -n 's/^handover=//; t show; d; :show; s|/nix/store/||g; s/\.drv//g; p' "$GITHUB_OUTPUT" >"$RUNNER_TEMP/handover"
  grep -v '^handover=' "$GITHUB_OUTPUT" | jq -Rr 'capture("^(?<stage>linux|mac)=(?<plan>.*)$") // error("odd output: " + .) | .stage as $stage |
    if .plan == "none" then "\($stage) none" else
      .plan | fromjson.include[] | "\($stage) \(.os) \(.name): \(.installables | gsub("/nix/store/|\\.drv\\^\\*"; ""))"
    end'
}
hands() { [ "$(cat "$RUNNER_TEMP/handover")" = "$1" ]; }

# expect NAME WANT JOBS DRVS
expect() {
  local got
  got=$(plan "$3" "$4") || { echo "FAIL $1: $got"; exit 1; }
  if [ "$2" != "$got" ]; then
    printf 'FAIL %s\n--- want\n%s\n--- got\n%s\n' "$1" "$2" "$got"
    exit 1
  fi
  echo "ok $1"
}

# passes NAME COMMAND...
passes() {
  local name=$1
  shift
  "$@" || { echo "FAIL $name"; exit 1; }
  echo "ok $name"
}

# fails NAME MESSAGE COMMAND...: the command fails, and says why
fails() {
  local name=$1 message=$2 out
  shift 2
  if out=$("$@" 2>&1); then echo "FAIL $name: passed"; exit 1; fi
  if ! grep -qF "$message" <<<"$out"; then echo "FAIL $name: $out"; exit 1; fi
  echo "ok $name"
}

m=aarch64-darwin l=aarch64-linux x=x86_64-linux
none=$'linux none\nmac none'

expect "nothing missing needs no runner" "$none" "" ""

expect "a darwin system of config files needs no runner" "$none" \
  "$(job darwinConfigurations.mac $m system etc)" "$(drv system $m cheap etc; drv etc $m cheap)"

expect "a real mac build gets a mac, without the config files" \
  $'linux none\nmac macos-26 aarch64-darwin: tool' \
  "$(job darwinConfigurations.mac $m system etc tool)" "$(drv system $m cheap etc; drv etc $m cheap tool; drv tool $m real)"

expect "a check runs even when it is cheap" \
  $'linux none\nmac macos-26 aarch64-darwin: fmt' \
  "$(job checks.$m.fmt $m fmt)" "$(drv fmt $m cheap)"

expect "linux parts of a mac build go to linux, cheap or not" \
  $'linux ubuntu-24.04-arm aarch64-linux: image unit\nmac none' \
  "$(job darwinConfigurations.mac $m system image unit)" "$(drv system $m cheap image unit; drv image $l real; drv unit $l cheap)"

expect "linux parts of a mac check are built too" \
  $'linux ubuntu-24.04-arm aarch64-linux: vm\nmac macos-26 aarch64-darwin: test' \
  "$(job checks.$m.test $m test vm)" "$(drv test $m real vm; drv vm $l real)"

passes "and handed to the Mac" hands "vm"
expect "also when Linux builds it anyway" \
  $'linux ubuntu-24.04-arm packages.aarch64-linux.vm: vm\nlinux ubuntu-24.04-arm aarch64-linux: kernel\nmac macos-26 aarch64-darwin: test' \
  "$(job packages.$l.vm $l vm kernel; job checks.$m.test $m test vm kernel)" "$(drv test $m real vm; drv vm $l real kernel; drv kernel $l real)"
passes "without what only Linux needs" hands "vm"
PUBLISH=true expect "a run that publishes" \
  $'linux ubuntu-24.04-arm aarch64-linux: vm\nmac macos-26 aarch64-darwin: test' \
  "$(job checks.$m.test $m test vm)" "$(drv test $m real vm; drv vm $l real)"
passes "hands over nothing" hands ""

expect "a build is planned once" \
  $'linux ubuntu-24.04-arm packages.aarch64-linux.image: image\nmac none' \
  "$(job packages.$l.image $l image; job darwinConfigurations.mac $m system image)" "$(drv system $m cheap image; drv image $l real)"

expect "x86 outputs and hosts do not share a runner" \
  $'linux ubuntu-24.04 checks.x86_64-linux.a: xa\nlinux ubuntu-24.04 checks.x86_64-linux.b: xb\nlinux ubuntu-24.04-arm nixosConfigurations.pi: pi\nmac none' \
  "$(job nixosConfigurations.pi $l pi; job checks.$x.a $x xa; job checks.$x.b $x xb)" ""

small() { job "$@" | jq -c '.meta.hestia.group = "small"'; }
expect "a group shares a runner, without what is cached" \
  $'linux ubuntu-24.04 checks.x86_64-linux.c: xc\nlinux ubuntu-24.04 small: xa xb\nmac none' \
  "$(small checks.$x.a $x xa; small checks.$x.b $x xb; job checks.$x.c $x xc; small checks.$x.d $x xd | jq -c '.isCached = true')" ""
expect "a group named like an output does not take it in" \
  $'linux ubuntu-24.04 checks.x86_64-linux.b: xb\nlinux ubuntu-24.04 checks.x86_64-linux.b: xa\nmac none' \
  "$(job checks.$x.a $x xa | jq -c '.meta.hestia.group = "checks.x86_64-linux.b"'; job checks.$x.b $x xb)" ""
expect "a group that is not a string is none" \
  $'linux ubuntu-24.04 checks.x86_64-linux.a: xa\nlinux ubuntu-24.04 checks.x86_64-linux.b: xb\nmac none' \
  "$(job checks.$x.a $x xa | jq -c '.meta.hestia = "odd"'; job checks.$x.b $x xb | jq -c '.meta.hestia.group = 1')" ""
expect "one derivation under two names gets one runner" \
  $'linux ubuntu-24.04 checks.x86_64-linux.build: app\nmac none' \
  "$(job checks.$x.build $x app; job packages.$x.default $x app)" ""
fails "a group of two systems" "group small mixes systems" \
  plan "$(small checks.$x.a $x xa; small checks.$l.a $l la)" ""

# hugin: packages.default is also checks.build, and both need the frontend.
expect "arm checks, shells and the packages they need share a runner" \
  $'linux ubuntu-24.04-arm packages.aarch64-linux.sdcard: sdcard\nlinux ubuntu-24.04-arm aarch64-linux: elm hugin lint shell\nmac none' \
  "$(job packages.$l.default $l hugin elm; job checks.$l.build $l hugin elm; job packages.$l.elm $l elm
    job checks.$l.lint $l lint elm; job devShells.$l.default $l shell; job packages.$l.sdcard $l sdcard)" ""

fails "an unknown system inside a mac build" "no runner for riscv64-linux" \
  plan "$(job darwinConfigurations.mac $m system odd)" "$(drv system $m cheap odd; drv odd riscv64-linux real)"
fails "an output of an unknown system" "no runner for riscv64-linux" \
  plan "$(job packages.riscv64-linux.odd riscv64-linux odd)" ""
fails "a derivation nobody could inspect" "not every derivation was inspected" \
  plan "$(job darwinConfigurations.mac $m system tool)" "$(drv system $m cheap)"

# Evaluation reports a miss when a cache fails to answer, so tsnixcache is asked again.
tool_job=$(job darwinConfigurations.mac $m system tool)
tool_drv=$(drv system $m cheap tool; drv tool $m real)
CACHED="tool src"
expect "a build that evaluation wrongly missed needs no runner" "$none" "$tool_job" "$tool_drv"
expect "neither does a download" "$none" \
  "$(job darwinConfigurations.mac $m system src)" "$(drv system $m cheap src; drv src $m fetch)"
expect "nor what only a cached build needs" "$none" \
  "$(job checks.$m.tool $m tool compiler vm)" "$(drv tool $m real compiler vm; drv compiler $m real; drv vm $l real)"
expect "but what another build needs as well is built" \
  $'linux none\nmac macos-26 aarch64-darwin: compiler test' \
  "$(job checks.$m.tool $m tool compiler; job checks.$m.test $m test compiler)" \
  "$(drv tool $m real compiler; drv test $m real compiler; drv compiler $m real)"
CACHED=lib
expect "an output nobody asks for may be missing" "$none" \
  "$(job darwinConfigurations.mac $m system lib)" "$(drv system $m cheap lib; drv lib $m real)"
expect "an output somebody asks for may not" \
  $'linux none\nmac macos-26 aarch64-darwin: lib' \
  "$(job darwinConfigurations.mac $m system lib)" "$(drv system $m cheap lib:doc; drv lib $m real)"
UNSEEN=lib
expect "also when evaluation looked at another output only" \
  $'linux none\nmac macos-26 aarch64-darwin: lib' \
  "$(job darwinConfigurations.mac $m system apps path)" \
  "$(drv system $m cheap apps path; drv apps $m cheap lib; drv path $m cheap lib:doc; drv lib $m real)"
UNSEEN=broken
fails "a dry run that fails" "no daemon" plan "$tool_job" "$tool_drv"
UNSEEN=dangling
fails "a cache with a path that needs a lost one" "don't know how to build" plan "$tool_job" "$tool_drv"
UNSEEN=evicted
expect "the same in hestia" $'linux none\nmac macos-26 aarch64-darwin: tool' "$tool_job" "$tool_drv"
UNSEEN=flaky
expect "a cache that answers the second time" $'linux none\nmac macos-26 aarch64-darwin: tool' "$tool_job" "$tool_drv"
UNSEEN=
FETCHED=tool
expect "an output that another cache has needs no runner" "$none" "$(job packages.$m.tool $m tool)" ""
FETCHED=
CACHED=tool
expect "an error for what the plan does not need is no error" "$none" \
  "$(job checks.$m.tool $m tool sick slow)" "$(drv tool $m real sick slow; drv sick $m real; drv slow $m real)"
CACHED=
fails "an error for what it needs" "tsnixcache answered 500 for /nix/store/sick-out" \
  plan "$(job checks.$m.tool $m tool sick)" "$(drv tool $m real sick; drv sick $m real)"
CACHED=down
odd_job=$(job checks.$m.odd $m odd)
expect "an output without a path is built, and not asked for" \
  $'linux none\nmac macos-26 aarch64-darwin: odd' "$odd_job" "$(drv odd $m unknown)"
fails "a cache that does not answer" "tsnixcache answered 000/curl-7" plan "$tool_job" "$tool_drv"
CACHED=broken
fails "a cache that breaks off" "tsnixcache answered 200/curl-18" plan "$tool_job" "$tool_drv"
CACHED=

# systems INPUT WANT: the selector gets the input as single-spaced words
systems() { SYSTEMS=$1 run selector && grep -qF "(split \" +\" \"$2\")" "$RUNNER_TEMP/select.nix"; }
passes "no systems" systems "" ""
passes "systems with other whitespace" systems $'aarch64-linux\taarch64-darwin \n' "$l $m"
fails "a typo in systems" "unknown system" systems aarch64-linuz ""

# evaluate JOBS: the step sees these lines from nix-eval-jobs
evaluate() { echo "$1" >"$RUNNER_TEMP/evaluated"; KRANIX=kranix run evaluate; }
passes "outputs that evaluate" evaluate "$tool_job"
passes "a flake without outputs" evaluate ""
fails "an output that does not evaluate" "::error title=Does not evaluate::checks.a%0A100%25%0Abad" \
  evaluate "$tool_job"$'\n''{"attr": "checks.a", "error": "\u001b[31m100%\u001b[0m\nbad"}'

# look OUTPUTS WANT: isCached of a job with these outputs
look() {
  jq -nc --argjson outputs "$1" '{attr: "a", outputs: $outputs}' >"$RUNNER_TEMP/jobs.jsonl"
  run look >/dev/null && [ "$(jq .isCached "$RUNNER_TEMP/jobs.jsonl")" = "$2" ]
}
CACHED="tool lib"
passes "all outputs in a cache" look '{"out": "/nix/store/tool-out", "doc": "/nix/store/lib-doc"}' true
passes "one output missing" look '{"out": "/nix/store/tool-out", "doc": "/nix/store/other-doc"}' false
passes "an output without a path" look '{"out": null}' false
CACHED=down
passes "no answer is a miss" look '{"out": "/nix/store/tool-out"}' false
CACHED=

: >"$GITHUB_STEP_SUMMARY"
passes "a plan to sum up" plan "$(job packages.$l.image $l image)" "" >/dev/null
passes "the summary names the build" grep -qF "| packages.aarch64-linux.image | ubuntu-24.04-arm | image |" "$GITHUB_STEP_SUMMARY"

# result EVAL LINUX-PLAN LINUX MAC-PLAN MAC
result() {
  EVAL=$1 LINUX_PLAN=$2 LINUX=$3 MAC_PLAN=$4 MAC=$5 run result
}

# red NAME RESULT...: the step says no, as opposed to not working
red() {
  local name=$1 out status=0
  shift
  out=$(result "$@" 2>&1) || status=$?
  if [ "$status" != 1 ] || [ "$(wc -l <<<"$out")" != 1 ]; then echo "FAIL $name: $status $out"; exit 1; fi
  echo "ok $name"
}

passes "green when nothing was missing" result success none skipped none skipped
passes "green when everything passed" result success '{}' success '{}' success
red "red when evaluation failed" failure "" skipped "" skipped
red "red when evaluation failed after planning" failure none skipped none skipped
red "red when linux failed" success '{}' failure '{}' skipped
red "red when a planned job did not run" success none skipped '{}' skipped
red "red when a job nobody planned failed" success none failure none skipped
red "red when a plan got lost" success "" skipped none skipped

# upload BUILD PUSH-STATUS WATCH-STATUS: the last step of a build. It must always
# stop the watcher, which is what uploads the rest.
cat >"$RUNNER_TEMP/bin/tsnixcache" <<EOF
#!$BASH
echo "\$1" >>"$RUNNER_TEMP/calls"
[ "\$1" = push ] && { cat >/dev/null; exit "\$PUSH"; }
exit "\$WATCH"
EOF
chmod +x "$RUNNER_TEMP/bin/tsnixcache"
touch "$RUNNER_TEMP/watch.log" "$RUNNER_TEMP/token"
upload() {
  : >"$RUNNER_TEMP/calls"
  BUILD=$1 PUSH=$2 WATCH=$3 INSTALLABLES=a TSNIXCACHE_SESSION=$RUNNER_TEMP run upload
}
calls() { [ "$(paste -sd ' ' "$RUNNER_TEMP/calls")" = "$1" ]; }

passes "uploads after a build" upload success 0 0
passes "pushes, then stops the watcher" calls "push wait-for"
passes "uploads after a failed build" upload failure 0 0
passes "only stops the watcher" calls "wait-for"
fails "a failed push" "" upload success 1 0
passes "stops the watcher anyway" calls "push wait-for"
fails "a failed watcher" "" upload success 0 1

# export_outputs INSTALLABLES: the Mac needs vm and image
yq -r 'explode(.) | .jobs.linux.steps[] | select(.name == "Export outputs for the Mac").run' "$1" >"$RUNNER_TEMP/export"
export_outputs() {
  : >"$GITHUB_OUTPUT"
  : >"$RUNNER_TEMP/copied"
  HANDOVER="/s/vm.drv /s/image.drv" PART=linux-outputs-0 INSTALLABLES=$1 run export
}
exports() { [ "$(cat "$RUNNER_TEMP/copied")" = "$1" ] && [ "$(cat "$GITHUB_OUTPUT")" = "$2" ]; }
passes "a build the Mac needs" export_outputs "/s/a.drv^* /s/vm.drv^*"
passes "exports only that" exports "/s/vm.drv^*" "part=linux-outputs-0"
passes "a build the Mac does not need" export_outputs "/s/a.drv^* /s/m.drv^*"
passes "exports nothing" exports "" ""

# policy OWNER EVENT REF HEAD ACTOR WANT: who may publish, and as whom it joins the
# tailnet. FORK=true: the repo is a fork. For these expressions JavaScript works
# like GitHub.
yq -o=json .env "$1" >"$RUNNER_TEMP/env.json"
policy() {
  [ "$(node -e '
    const [file, owner, event, ref, head, actor] = process.argv.slice(1);
    const github = {
      repository_owner: owner, repository: owner + "/repo", event_name: event, ref, actor,
      event: { repository: { fork: process.env.FORK === "true" }, pull_request: { head: { repo: { full_name: head || null } } } },
    };
    const env = JSON.parse(require("fs").readFileSync(file));
    const get = (name) => String(new Function("github", "return " + env[name].replace(/^\s*\$\{\{|\}\}\s*$/g, ""))(github));
    const id = get("TS_CLIENT_ID");
    const role = id === "" ? "none" : get("TS_AUDIENCE") === "api.tailscale.com/" + id ? get("TS_TAG") : "mismatch";
    console.log(get("MAIN"), get("PUBLISH"), role);
  ' "$RUNNER_TEMP/env.json" "${@:1:5}")" = "$6" ]
}
main=refs/heads/main pr=refs/pull/1/merge
passes "our main publishes" policy kradalby push $main "" kradalby "true true tag:github-builder"
passes "our branches do not" policy kradalby push refs/heads/x "" kradalby "false false none"
passes "our pull requests read" policy kradalby pull_request $pr kradalby/repo kradalby "false false tag:github-reader"
passes "forks do not" policy kradalby pull_request $pr other/repo other "false false none"
passes "nor does dependabot" policy kradalby pull_request $pr kradalby/repo "dependabot[bot]" "false false none"
FORK=true passes "the main of our fork does not publish" policy kradalby push $main "" kradalby "true false none"
FORK=true passes "pull requests in our fork read" policy kradalby pull_request $pr kradalby/repo kradalby "false false tag:github-reader"
passes "a main of others does not publish" policy other push $main "" kradalby "true false none"
passes "nor do their pull requests read" policy other pull_request $pr other/repo kradalby "false false none"
passes "nor those from our fork" policy other pull_request $pr kradalby/repo kradalby "false false none"
