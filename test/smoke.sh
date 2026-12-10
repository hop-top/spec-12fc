#!/usr/bin/env bash
# Local smoke test for the 12fc Action scripts.
#
# Strategy: substitute a stub `kit` binary on PATH, run scripts/run.sh
# against a fixture, assert the produced report / matrix / badge match
# expected shape and verdict.
#
# Runs three scenarios:
#   clean   → exit 0, verdict=pass, badge color=brightgreen
#   leaky   → exit 2, verdict=fail, badge color=red
#   broken  → exit 5, verdict=fail, badge color=red
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
fail_count=0
pass_count=0

step() { printf "\n\033[1;36m▶ %s\033[0m\n" "$*"; }
ok()   { printf "  \033[1;32m✓\033[0m %s\n" "$*"; pass_count=$((pass_count+1)); }
fail() { printf "  \033[1;31m✗\033[0m %s\n" "$*"; fail_count=$((fail_count+1)); }

assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [ "$actual" = "$expected" ]; then ok "$label = $expected"
  else fail "$label expected '$expected' got '$actual'"; fi
}

assert_json_path() {
  local file="$1" path="$2" expected="$3" label="$4"
  local actual
  actual=$(python3 -c "import json; d=json.load(open('$file')); print(d$path)")
  assert_eq "$actual" "$expected" "$label"
}

run_scenario() {
  local mode="$1" expect_exit="$2" expect_verdict="$3" expect_color="$4"
  step "scenario: $mode"

  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  # Prepend stub to PATH so `kit` resolves to it.
  cp "$root/test/stubs/kit" "$tmp/kit"
  chmod +x "$tmp/kit"
  export PATH="$tmp:$PATH"
  export KIT_STUB_MODE="$mode"
  export INPUT_COMMAND=all
  export INPUT_PATHS=.
  export INPUT_DIFF=""
  export INPUT_REPORT_PATH="$tmp/report.json"
  export INPUT_BADGE_PATH="$tmp/badge.json"
  export INPUT_MATRIX_PATH="$tmp/matrix.json"
  export INPUT_SARIF_PATH="$tmp/result.sarif"
  export GITHUB_OUTPUT="$tmp/outputs"
  export GITHUB_STEP_SUMMARY="$tmp/summary.md"
  : >"$GITHUB_OUTPUT"
  : >"$GITHUB_STEP_SUMMARY"

  # Capture exit without aborting the harness.
  set +e
  bash "$root/scripts/run.sh" >"$tmp/stdout" 2>"$tmp/stderr"
  rc=$?
  set -e

  assert_eq "$rc" "$expect_exit" "exit code"

  # report.json shape
  if [ ! -f "$tmp/report.json" ]; then
    fail "report.json missing"
    return
  fi
  assert_json_path "$tmp/report.json" "['schemaVersion']" "1" "report.schemaVersion"
  assert_json_path "$tmp/report.json" "['specVersion']" "12fc/v1" "report.specVersion"

  # matrix.json shape: 12 factors
  if [ ! -f "$tmp/matrix.json" ]; then
    fail "matrix.json missing"
    return
  fi
  assert_json_path "$tmp/matrix.json" "['schemaVersion']" "1" "matrix.schemaVersion"
  local factor_count
  factor_count=$(python3 -c "import json;print(len(json.load(open('$tmp/matrix.json'))['factors']))")
  assert_eq "$factor_count" "12" "matrix.factors.length"

  # badge.json color
  if [ ! -f "$tmp/badge.json" ]; then
    fail "badge.json missing"
    return
  fi
  assert_json_path "$tmp/badge.json" "['color']" "$expect_color" "badge.color"

  # SARIF shape
  if [ ! -f "$tmp/result.sarif" ]; then
    fail "result.sarif missing"
    return
  fi
  assert_json_path "$tmp/result.sarif" "['version']" "2.1.0" "sarif.version"

  # GITHUB_OUTPUT carries verdict + exit-code
  if ! grep -q "^verdict=$expect_verdict$" "$tmp/outputs"; then
    fail "outputs.verdict expected '$expect_verdict'"
    sed 's/^/    /' "$tmp/outputs"
  else
    ok "outputs.verdict = $expect_verdict"
  fi
  if ! grep -q "^exit-code=$expect_exit$" "$tmp/outputs"; then
    fail "outputs.exit-code expected '$expect_exit'"
  else
    ok "outputs.exit-code = $expect_exit"
  fi

  # Step summary not empty
  if [ -s "$GITHUB_STEP_SUMMARY" ]; then
    ok "step summary written ($(wc -c <"$GITHUB_STEP_SUMMARY" | tr -d ' ') bytes)"
  else
    fail "step summary empty"
  fi
}

# Scenario 1: clean (no grade leaf wired) → 0 / pass / lightgrey
# Without `grade`, factors F3/F4/F5/F6/F7/F8/F11 stay `skip`; the
# stub renders any non-uniform matrix as lightgrey. This matches the
# "ungradable until full suite runs" badge semantics in kit.
run_scenario clean 0 pass lightgrey

# Scenario 2: leaky → 2 / fail / red
run_scenario leaky 2 fail red

# Scenario 3: broken → 5 / fail / red
run_scenario broken 5 fail red

# Scenario 4: injection attempt via --diff. A malicious branch name like
# `$(touch pwned)` MUST be rejected by is_safe_ref and fall back to a
# full scan rather than execute. Regression guard.
step "scenario: ref-injection attempt"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' RETURN
cp "$root/test/stubs/kit" "$tmp/kit"; chmod +x "$tmp/kit"
export PATH="$tmp:$PATH"
export KIT_STUB_MODE=clean
export INPUT_COMMAND=verify-no-leak
export INPUT_PATHS=.
export INPUT_DIFF='$(touch '"$tmp"'/pwned)'
export INPUT_REPORT_PATH="$tmp/report.json"
export INPUT_BADGE_PATH="$tmp/badge.json"
export INPUT_MATRIX_PATH="$tmp/matrix.json"
export INPUT_SARIF_PATH="$tmp/result.sarif"
export GITHUB_OUTPUT="$tmp/outputs"
export GITHUB_STEP_SUMMARY="$tmp/summary.md"
: >"$GITHUB_OUTPUT"; : >"$GITHUB_STEP_SUMMARY"
set +e; bash "$root/scripts/run.sh" >"$tmp/stdout" 2>"$tmp/stderr"; rc=$?; set -e
assert_eq "$rc" "0" "injection scenario exit"
if [ -e "$tmp/pwned" ]; then fail "injection executed — pwned file created"
else ok "injection rejected; no pwned file"; fi
if grep -q "rejected unsafe --diff" "$tmp/stderr"; then ok "warning surfaced"
else fail "expected rejection warning on stderr"; fi

# Scenario 5: kit-version=preinstalled uses the kit already on PATH and
# installs nothing; without a kit on PATH it is a usage error (3).
step "scenario: preinstalled kit"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' RETURN
mkdir -p "$tmp/pre" "$tmp/action" "$tmp/nokit"
cp "$root/test/stubs/kit" "$tmp/pre/kit"; chmod +x "$tmp/pre/kit"
: >"$tmp/gh_path"
set +e
PATH="$tmp/pre:$PATH" INPUT_KIT_VERSION=preinstalled GITHUB_ACTION_PATH="$tmp/action" \
  GITHUB_PATH="$tmp/gh_path" bash "$root/scripts/install-kit.sh" >"$tmp/stdout" 2>&1
rc=$?
set -e
assert_eq "$rc" "0" "preinstalled exit"
if grep -q "kit stub v0.0.0-smoke" "$tmp/stdout"; then ok "preinstalled kit version printed"
else fail "expected the preinstalled kit's version in the log"; fi
if [ -s "$tmp/gh_path" ] || [ -e "$tmp/action/bin" ]; then fail "preinstalled mode installed kit or edited PATH"
else ok "nothing installed, PATH untouched"; fi
# a PATH holding only bash: no kit to find
ln -s "$(command -v bash)" "$tmp/nokit/bash"
set +e
PATH="$tmp/nokit" INPUT_KIT_VERSION=preinstalled GITHUB_ACTION_PATH="$tmp/action" \
  GITHUB_PATH="$tmp/gh_path" "$tmp/nokit/bash" "$root/scripts/install-kit.sh" >"$tmp/stdout" 2>&1
rc=$?
set -e
assert_eq "$rc" "3" "preinstalled without kit exit"

# --- install-kit: `latest` resolves to the newest release incl. pre-releases ---
step "install-kit: latest includes pre-releases"
install_latest() {
  # $1 = kit-version input, $2 = release fixture; prints tag used for download
  local tmp; tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/action"
  cp "$root/test/stubs/gh" "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
  printf '%s' "$2" >"$tmp/releases.json"
  : >"$tmp/gh_path"; : >"$tmp/dl.log"
  set +e
  PATH="$tmp/bin:$PATH" GH_STUB_RELEASES="$tmp/releases.json" GH_STUB_LOG="$tmp/dl.log" \
    INPUT_KIT_VERSION="$1" GITHUB_ACTION_PATH="$tmp/action" GITHUB_PATH="$tmp/gh_path" \
    bash "$root/scripts/install-kit.sh" >"$tmp/stdout" 2>&1
  install_rc=$?
  set -e
  install_tag=$(cut -d' ' -f1 "$tmp/dl.log" | head -1)
  install_asset=$(cut -d' ' -f2 "$tmp/dl.log" | head -1)
  install_out=$(cat "$tmp/stdout")
  rm -rf "$tmp"
}

# Mixed families, drafts-free list, stale stable-looking alpha, interleaved order.
releases='[
 {"tagName":"kit-ts/v9.9.9","isPrerelease":false},
 {"tagName":"kit/v0.5.0-alpha.1","isPrerelease":true},
 {"tagName":"kit/v0.5.0-beta.9","isPrerelease":true},
 {"tagName":"kit/v0.5.0-beta.21","isPrerelease":true},
 {"tagName":"kit/v0.5.0-beta.3","isPrerelease":true},
 {"tagName":"kit/v0.4.9","isPrerelease":false}
]'
install_latest latest "$releases"
assert_eq "$install_rc" "0" "latest exit"
assert_eq "$install_tag" "kit/v0.5.0-beta.21" "latest picks newest pre-release by semver"
case "$install_asset" in kit_*_*.tar.gz|kit_*_*.zip) ok "asset has no version in name ($install_asset)" ;;
  *) fail "unexpected asset name '$install_asset'" ;; esac

install_latest latest-stable "$releases"
assert_eq "$install_tag" "kit/v0.4.9" "latest-stable skips pre-releases"

# stable release outranks its own pre-releases; rc outranks beta
install_latest latest '[{"tagName":"kit/v1.0.0-rc.1","isPrerelease":true},{"tagName":"kit/v1.0.0","isPrerelease":false},{"tagName":"kit/v1.0.0-beta.5","isPrerelease":true}]'
assert_eq "$install_tag" "kit/v1.0.0" "stable outranks its pre-releases"
install_latest latest '[{"tagName":"kit/v1.0.0-beta.5","isPrerelease":true},{"tagName":"kit/v1.0.0-rc.1","isPrerelease":true},{"tagName":"kit/v1.0.0-alpha.9","isPrerelease":true}]'
assert_eq "$install_tag" "kit/v1.0.0-rc.1" "rc outranks beta and alpha"

# explicit tag maps to the kit/ release tag
install_latest v0.5.0-beta.20 "$releases"
assert_eq "$install_tag" "kit/v0.5.0-beta.20" "explicit vX tag maps to kit/vX release"

# nothing matching: clear error, exit 4
install_latest latest '[{"tagName":"kit-ts/v1.0.0","isPrerelease":false}]'
assert_eq "$install_rc" "4" "no kit release exit"

printf "\n\033[1m── summary ──\033[0m\n"
printf "  pass: \033[1;32m%d\033[0m\n" "$pass_count"
printf "  fail: \033[1;31m%d\033[0m\n" "$fail_count"

if [ "$fail_count" -gt 0 ]; then exit 1; fi
echo "all smoke tests passed"
