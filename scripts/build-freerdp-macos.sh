#!/usr/bin/env bash
set -euo pipefail

version="${FOLDREACH_FREERDP_VERSION:-3.35.0}"
commit="${FOLDREACH_FREERDP_COMMIT:-61927fa6a2a2176434cf9135bb70a0081da05e48}"
root="${FOLDREACH_FREERDP_ROOT:-$PWD/.build/freerdp}"
source="$root/source"
build="$root/build"
cmake="${CMAKE:-$(command -v cmake || true)}"

if [[ -z "$cmake" ]]; then
    echo 'FreeRDP 构建需要 CMake。请在构建机准备 CMake，不会安装到最终 Foldreach 用户环境。' >&2
    exit 2
fi

mkdir -p "$root"
if [[ ! -d "$source/.git" ]]; then
    git clone --branch "$version" --depth 1 https://github.com/FreeRDP/FreeRDP.git "$source"
fi
actual="$(git -C "$source" rev-parse HEAD)"
if [[ "$actual" != "$commit" ]]; then
    echo "FreeRDP source commit mismatch: expected $commit, got $actual" >&2
    exit 1
fi

"$cmake" -S "$source" -B "$build" -G Xcode \
    -DCMAKE_OSX_ARCHITECTURES="${FOLDREACH_MAC_ARCHITECTURES:-$(uname -m)}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DWITH_CLIENT=ON \
    -DWITH_CLIENT_MAC=ON \
    -DWITH_CLIENT_SDL=OFF \
    -DWITH_X11=OFF \
    -DWITH_SERVER=OFF \
    -DWITH_MANPAGES=OFF \
    -DBUILD_TESTING=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DWITH_LIBRARY_VERSIONING=OFF \
    -DMAC_BUNDLE=ON \
    -DWITH_ABSOLUTE_PLUGIN_LOAD_PATHS=OFF
"$cmake" --build "$build" --config Release --target MacFreeRDP

app="$(find "$build" -type d -name 'MacFreeRDP.app' -print -quit)"
if [[ -z "$app" || ! -x "$app/Contents/MacOS/MacFreeRDP" ]]; then
    echo 'FreeRDP native macOS app was not produced.' >&2
    exit 1
fi
printf '%s\n' "$app"
