#!/usr/bin/env bash
# Build the three packages and assemble the opkg feed (the GitHub Pages site).
#
#   tools/build.sh        -> _site/
#
# Needs go, python3 and patch. There is no OpenWrt SDK involved: dnstt-client
# is pure Go (cross-compiled, statically linked) and the other two packages
# hold only scripts.
#
# Feed layout, one directory per opkg architecture:
#   <site>/<arch>/Packages(.gz)
#   <site>/<arch>/dnstt-client_<version>_<arch>.ipk
#   <site>/<arch>/gl-sdk4-dnstt_<version>_all.ipk
#   <site>/<arch>/gl-sdk4-ui-dnsttview_<version>_all.ipk
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SITE="$ROOT/_site"
WORK="$ROOT/build"

# "<opkg architecture> <GOARCH>", one feed directory each. The opkg name is
# what `opkg print-architecture` shows on the router.
TARGETS=(
  "aarch64_cortex-a53 arm64"
)

DNSTT_MODULE="www.bamsoftware.com/git/dnstt.git"
# The package version names the upstream release: 1.20260501.0-1 -> v1.20260501.0
DNSTT_PKG_VERSION="$(sed -n 's/^Version:[[:space:]]*//p' "$ROOT/packages/dnstt-client/control")"
DNSTT_VERSION="v${DNSTT_PKG_VERSION%-*}"

# File timestamps inside the packages: the commit being built, not "now".
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || date +%s)}"
export SOURCE_DATE_EPOCH

rm -rf "$WORK" "$SITE"
mkdir -p "$WORK" "$SITE"

echo "== dnstt $DNSTT_VERSION source"
# Through the Go module proxy, so the download is checked against the public
# checksum database (and dnstt's own go.sum covers its dependencies).
moddir="$(go mod download -json "$DNSTT_MODULE@$DNSTT_VERSION" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["Dir"])')"
src="$WORK/dnstt"
cp -R "$moddir" "$src"
chmod -R u+w "$src"
for p in "$ROOT"/patches/*.patch; do
  echo "applying ${p#"$ROOT"/}"
  patch -d "$src" -p1 <"$p"
done

echo "== panel packages (Architecture: all)"
stage="$WORK/stage"
mkdir -p "$stage"
cp -R "$ROOT/packages/gl-sdk4-dnstt" "$ROOT/packages/gl-sdk4-ui-dnsttview" "$stage/"
python3 "$ROOT/tools/bundle_view.py" "$stage/gl-sdk4-ui-dnsttview"
python3 "$ROOT/tools/ipk.py" pack "$stage/gl-sdk4-dnstt" "$WORK/all"
python3 "$ROOT/tools/ipk.py" pack "$stage/gl-sdk4-ui-dnsttview" "$WORK/all"

for target in "${TARGETS[@]}"; do
  read -r arch goarch <<<"$target"
  echo "== dnstt-client for $arch (GOARCH=$goarch)"
  pkg="$stage/$arch/dnstt-client"
  mkdir -p "$pkg"
  cp -R "$ROOT/packages/dnstt-client/." "$pkg/"
  mkdir -p "$pkg/data/usr/bin"
  (cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" \
    go build -trimpath -buildvcs=false -ldflags="-s -w -buildid=" \
    -o "$pkg/data/usr/bin/dnstt-client" ./dnstt-client)
  python3 "$ROOT/tools/ipk.py" pack "$pkg" "$SITE/$arch" --arch "$arch"
  cp "$WORK"/all/*.ipk "$SITE/$arch/"
  python3 "$ROOT/tools/ipk.py" index "$SITE/$arch"
done

cp "$ROOT/index.html" "$ROOT/setup.sh" "$SITE/"

echo "== feed"
(cd "$SITE" && find . -type f | sort)
