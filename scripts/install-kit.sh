#!/usr/bin/env bash
# Install the kit binary into $GITHUB_ACTION_PATH/bin and prepend it to PATH.
# Source of truth: GitHub releases on hop-top/poly-kit, tagged `kit/vX.Y.Z`
# (the hop-top/kit mirror carries tags but no release assets). Falls back to
# `go install hop.top/kit/cmd/kit@vX.Y.Z` when a prebuilt asset is unavailable
# for the runner triple.
# `preinstalled` installs nothing: the caller put kit on PATH in an earlier
# step (e.g. built from source, or the same build that serves `grade`).
set -euo pipefail

VERSION="${INPUT_KIT_VERSION:-main}"
REPO="${KIT_RELEASE_REPO:-hop-top/poly-kit}"
TAG_PREFIX="kit/"

if [ "$VERSION" = "preinstalled" ]; then
  if ! command -v kit >/dev/null 2>&1; then
    echo "::error::kit-version is 'preinstalled' but no kit binary is on PATH"
    exit 3
  fi
  echo "::group::Using preinstalled kit ($(command -v kit))"
  kit --version || true
  echo "::endgroup::"
  exit 0
fi

ACTION_BIN_DIR="${GITHUB_ACTION_PATH:-$(pwd)}/bin"
mkdir -p "$ACTION_BIN_DIR"

uname_s=$(uname -s)
uname_m=$(uname -m)

case "$uname_s" in
  Linux)   os=linux ;;
  Darwin)  os=darwin ;;
  MINGW*|MSYS*|CYGWIN*) os=windows ;;
  *) echo "::error::unsupported OS: $uname_s"; exit 3 ;;
esac

case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  arm64|aarch64) arch=arm64 ;;
  *) echo "::error::unsupported arch: $uname_m"; exit 3 ;;
esac

ext=tar.gz
[ "$os" = "windows" ] && ext=zip

# Newest kit release tag by semver, pre-releases included (drafts excluded).
# `gh release view` with no tag returns GitHub's "latest" release, which skips
# pre-releases and goes stale while kit ships only pre-releases. Pass
# `true` to drop pre-releases. Prints the bare version (vX.Y.Z[-pre]).
# Ordering: numeric core, then any pre-release before its stable release,
# pre-release identifiers compared per semver (numeric < alphanumeric).
resolve_latest() {
  local stable_only="$1"
  gh release list --repo "$REPO" --exclude-drafts --limit 500 \
      --json tagName,isPrerelease \
    | jq -r --arg prefix "$TAG_PREFIX" --argjson stable "$stable_only" '
        def key:
          capture("^v(?<core>[0-9]+\\.[0-9]+\\.[0-9]+)(?:-(?<pre>[0-9A-Za-z.-]+))?$")
          | ([.core | split(".")[] | tonumber]) as $c
          | ((.pre // "") | split(".") | map(select(. != ""))
             | map(if test("^[0-9]+$") then [0, tonumber, ""] else [1, 0, .] end)) as $p
          | [$c, (if .pre then 0 else 1 end), $p];
        [ .[]
          | select(.tagName | startswith($prefix + "v"))
          | select(($stable | not) or (.isPrerelease | not))
          | (.tagName | ltrimstr($prefix)) as $v
          | select($v | test("^v[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?$"))
          | {v: $v, k: ($v | key)} ]
        | sort_by(.k) | last | .v // empty'
}

# Resolve "latest" to a concrete tag so the asset path can run. A branch ref
# (e.g. "main") skips the asset path entirely — there's no prebuilt to fetch,
# go install pulls the ref directly.
is_tag=false
if [ "$VERSION" = "latest" ] || [ "$VERSION" = "latest-stable" ]; then
  stable=false
  [ "$VERSION" = "latest-stable" ] && stable=true
  VERSION=$(resolve_latest "$stable")
  if [ -z "$VERSION" ]; then
    echo "::error::no kit release found in ${REPO} (tags ${TAG_PREFIX}v*)"
    exit 4
  fi
  is_tag=true
elif [[ "$VERSION" =~ ^v[0-9] ]]; then
  is_tag=true
fi

echo "::group::Installing kit ${VERSION} (${os}/${arch})"

tmp=$(mktemp -d)
installed=false
if $is_tag; then
  asset="kit_${os}_${arch}.${ext}"
  echo "asset=${asset} (release ${TAG_PREFIX}${VERSION})"
  if gh release download "${TAG_PREFIX}${VERSION}" --repo "$REPO" --pattern "$asset" --dir "$tmp" 2>/dev/null; then
    case "$ext" in
      tar.gz) tar -xzf "$tmp/$asset" -C "$tmp" ;;
      zip)    unzip -q "$tmp/$asset" -d "$tmp" ;;
    esac
    install -m 0755 "$tmp/kit" "$ACTION_BIN_DIR/kit" 2>/dev/null \
      || install -m 0755 "$tmp/kit.exe" "$ACTION_BIN_DIR/kit.exe"
    installed=true
  else
    echo "::warning::no prebuilt asset $asset; falling back to 'go install'"
  fi
fi

if ! $installed; then
  if ! command -v go >/dev/null 2>&1; then
    echo "::error::go toolchain not available and no prebuilt asset found"
    exit 4
  fi
  GOBIN="$ACTION_BIN_DIR" go install "hop.top/kit/cmd/kit@${VERSION}"
fi

echo "${ACTION_BIN_DIR}" >> "$GITHUB_PATH"
"$ACTION_BIN_DIR/kit" --version || true
echo "::endgroup::"
