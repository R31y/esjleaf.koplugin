#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
version=v2026.07.1
sha=299aadb28147a25e9432ced1214ea444a4184393b5ae97cf42402c8a61b1a1b0
destination=${1:-"${HOME}/.local/share/esjzone-dev"}
if (( EUID == 0 )); then elevate=(); else elevate=(sudo); fi
"${elevate[@]}" apt-get update
"${elevate[@]}" apt-get install -y --no-install-recommends ca-certificates git curl unzip xz-utils python3 luajit lua-filesystem lua-check shellcheck shfmt ripgrep xvfb xauth libasound2t64 libxkbcommon0 libwayland-client0 libwayland-cursor0 libwayland-egl1 libegl1 libgl1 libdbus-1-3 fontconfig fonts-noto-cjk
mkdir -p "$destination"
archive="$destination/koreader-linux-x86_64-$version.tar.xz"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 2 --output "$archive.tmp" "https://github.com/koreader/koreader/releases/download/$version/koreader-linux-x86_64-$version.tar.xz"
    mv -- "$archive.tmp" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | sha256sum --check -
runtime="$destination/koreader-$version"
if [[ ! -d "$runtime" ]]; then mkdir "$runtime"; tar -xJf "$archive" -C "$runtime"; fi
test "$(cat "$runtime/lib/koreader/git-rev")" = "$version"
printf 'KOREADER_DIR=%s/lib/koreader\n' "$runtime"
echo 'Prebuilt runtime installed. Source build is optional; see docs/environment.md.'
