#!/usr/bin/env bash
set -euo pipefail

version="${FOLDREACH_FREERDP_VERSION:-3.35.0}"
commit="${FOLDREACH_FREERDP_COMMIT:-61927fa6a2a2176434cf9135bb70a0081da05e48}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
root="${FOLDREACH_FREERDP_ROOT:-$PWD/.build/freerdp}"
source="$root/source"
generator="${FOLDREACH_FREERDP_GENERATOR:-Unix Makefiles}"
build="${FOLDREACH_FREERDP_BUILD:-$root/build-unix}"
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

# Keep the macOS text system in the helper. Cocoa IME composition is committed
# through NSTextInputClient and forwarded as RDP Unicode keyboard events, which
# avoids corrupting ordinary Chinese text when the remote input method is active.
unicode_patch="$repo_root/scripts/patches/freerdp-macos-unicode-input.patch"
if [[ ! -f "$unicode_patch" ]]; then
    echo "FreeRDP Unicode input patch is missing: $unicode_patch" >&2
    exit 1
fi
if git -C "$source" apply --check "$unicode_patch" >/dev/null 2>&1; then
    git -C "$source" apply "$unicode_patch"
elif ! git -C "$source" apply --reverse --check "$unicode_patch" >/dev/null 2>&1; then
    echo "FreeRDP Unicode input patch does not match the pinned source." >&2
    exit 1
fi

# Build FreeRDP with a standalone CMake generator. Invoking the Xcode
# generator from an Xcode Run Script creates a nested xcodebuild process, and
# recent Xcode releases can crash while that nested build probes `ld`. A make
# based build keeps the outer Foldreach build single-level while producing the
# same Cocoa helper bundle.
"$cmake" -S "$source" -B "$build" -G "$generator" \
    -DCMAKE_OSX_ARCHITECTURES="${FOLDREACH_MAC_ARCHITECTURES:-$(uname -m)}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DWITH_CLIENT=ON \
    -DWITH_CLIENT_MAC=ON \
    -DWITH_CLIENT_SDL=OFF \
    -DWITH_X11=OFF \
    -DWITH_SERVER=OFF \
    -DWITH_FFMPEG=OFF \
    -DWITH_DSP_FFMPEG=OFF \
    -DWITH_VIDEO_FFMPEG=OFF \
    -DWITH_SWSCALE=OFF \
    -DCHANNEL_URBDRC=OFF \
    -DWITH_MANPAGES=OFF \
    -DBUILD_TESTING=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DWITH_LIBRARY_VERSIONING=OFF \
    -DMAC_BUNDLE=ON \
    -DWITH_ABSOLUTE_PLUGIN_LOAD_PATHS=OFF >&2
"$cmake" --build "$build" --config Release --target MacFreeRDP >&2

# Xcode generators place the target under a configuration directory. Makefile
# generators place it directly in the target directory.
executable="$build/client/Mac/cli/Release/MacFreeRDP"
if [[ ! -x "$executable" ]]; then
    executable="$build/client/Mac/cli/MacFreeRDP"
fi
if [[ ! -x "$executable" ]]; then
    echo 'FreeRDP native macOS executable was not produced.' >&2
    exit 1
fi
app="${executable%/MacFreeRDP}/MacFreeRDP.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
ditto --norsrc "$executable" "$app/Contents/MacOS/MacFreeRDP"
ditto --norsrc "$build/client/Mac/cli/Info.plist" "$app/Contents/Info.plist"
ditto --norsrc "$build/client/Mac/cli/PkgInfo" "$app/Contents/PkgInfo"
if ! /usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$app/Contents/Info.plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Add :CFBundleDisplayName string MacFreeRDP' "$app/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy \
    -c 'Set :CFBundleExecutable MacFreeRDP' \
    -c 'Set :CFBundleName MacFreeRDP' \
    -c 'Set :CFBundleDisplayName MacFreeRDP' \
    -c 'Set :CFBundleIdentifier com.foldreach.embedded.freerdp' \
    -c "Set :CFBundleShortVersionString $version" \
    -c "Set :CFBundleVersion $version" \
    "$app/Contents/Info.plist"
/usr/bin/ibtool --compile "$app/Contents/Resources/MainMenu.nib" \
    "$source/client/Mac/cli/MainMenu.xib"
/usr/bin/ibtool --compile "$app/Contents/Resources/PasswordDialog.nib" \
    "$source/client/Mac/PasswordDialog.xib"
/usr/bin/ibtool --compile "$app/Contents/Resources/CertificateDialog.nib" \
    "$source/client/Mac/CertificateDialog.xib"
ditto --norsrc "$source/client/Mac/cli/FreeRDP.icns" "$app/Contents/Resources/FreeRDP.icns"
codesign --force --sign - --timestamp=none "$app"
printf '%s\n' "$app"
