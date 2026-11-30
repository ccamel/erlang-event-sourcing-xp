#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
output="$PWD/_build/browser-demo"
tag=v0.2.0-261128-df6d726
relay_tag=v0.1.0-261125-0023837
satellite=xwayland-satellite-0.8.3-1.fc43.aarch64.rpm
satellite_url=https://kojipkgs.fedoraproject.org/packages/xwayland-satellite/0.8.3/1.fc43/data/signed/31645531/aarch64
base=${DEMO_BASE_PATH:-/}

mkdir -p _build
work=$(mktemp -d "$PWD/_build/browser-demo.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/upstream" "$work/relay" "$work/guest"

fetch() {
    curl --fail --location --silent --show-error --retry 3 "$1" --output "$2"
    printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
}

fetch "https://codeload.github.com/pithings/unkernel/tar.gz/refs/tags/$tag" "$work/desktop.tar.gz" \
    63241c444a3ef9f66247c794d882f237d4a843be5cdd123d33d1885223a39890
fetch "https://github.com/pithings/unkernel/releases/download/$tag/unkernel.wasm" "$work/unkernel.wasm" \
    820bc1d4e6d38f09b4e258de42278f5e02d3bb4ab694961163f8dffc9e4e9f12
fetch "https://github.com/pithings/wland/releases/download/$relay_tag/wlandr-link-linux-arm64.tar.gz" "$work/relay.tar.gz" \
    135b4cc69996a9ee443ceda8b7122c2d9ede9101ef38c8db61a94775636baadd
fetch "$satellite_url/$satellite" "$work/$satellite" \
    e721c1efd1dee42f25763c3a132fc8d063cc3ae41c9ad6208683b30a19efb986

tar -xzf "$work/desktop.tar.gz" -C "$work/upstream" --strip-components=1
tar -xzf "$work/relay.tar.gz" -C "$work/relay" wlandr
bsdtar -xOf "$work/$satellite" ./usr/bin/xwayland-satellite > "$work/relay/xwayland-satellite"
patch -d "$work/upstream" -p1 --fuzz=0 < demo/unkernel-pages.patch

docker build --platform linux/arm64 --file demo/Dockerfile \
    --build-context "relay=$work/relay" --output "type=local,dest=$work/guest" .
(
    cd "$work/upstream"
    corepack pnpm install --frozen-lockfile
    KW_KERNEL="$work/unkernel.wasm" KW_DISTROS="$work/guest" corepack pnpm -C web build "--base=$base"
)

site="$work/upstream/web/.output/public"
test -s "$site/index.html"
mkdir "$site/guest-notices"
cp "$work/guest/notices/"* "$site/guest-notices/"
cp demo/guest-notices.html "$site/guest-notices/index.html"
cp LICENSE "$site/guest-notices/project.txt"
cp "$work/upstream/LICENSE" "$site/guest-notices/unkernel-gpl.txt"
cp "$work/upstream/LICENSE-MIT" "$site/guest-notices/unkernel-mit.txt"
rm -rf "$output"
mv "$site" "$output"
printf 'Playground built in %s\n' "$output"
