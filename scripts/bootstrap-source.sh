#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
destination=${1:?Pass a new or existing official KOReader checkout path on the Linux filesystem}
commit=9192014d8bd82a91dc1012473be0f238dedfdb54
if (( EUID == 0 )); then elevate=(); else elevate=(sudo); fi
"${elevate[@]}" apt-get update
"${elevate[@]}" apt-get install -y --no-install-recommends autoconf automake build-essential ca-certificates cmake gcc-multilib gettext git libtool libtool-bin meson nasm ninja-build patch pkg-config unzip wget curl python3 ccache luajit libluajit-5.1-dev lua-check shellcheck shfmt libegl-dev libwayland-dev libxkbcommon-dev libx11-dev libxcursor-dev libxext-dev libxi-dev libxrandr-dev libxss-dev libxtst-dev
if [[ -e "$destination" ]]; then
    test -d "$destination/.git" || { echo 'Refusing to overwrite non-Git destination'; exit 1; }
    test "$(git -C "$destination" remote get-url origin)" = https://github.com/koreader/koreader.git || { echo 'Wrong repository'; exit 1; }
    test -z "$(git -C "$destination" status --porcelain)" || { echo 'Refusing dirty checkout'; exit 1; }
else
    git clone https://github.com/koreader/koreader.git "$destination"
fi
git -C "$destination" checkout --detach "$commit"
cd "$destination"
./kodev fetch-thirdparty
git submodule status --recursive
./kodev build
echo "Built $(git rev-parse HEAD); runtime expected at $destination/install/koreader"
