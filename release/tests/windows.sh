#!/usr/bin/env bash
# Run under xvfb-run in an offline throwaway Wine container, as a regular user.
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 && -n "$DISPLAY" && $# -ge 1 && $# -le 2 ]] || exit 2
temporary="$(mktemp -d)"
export HOME="$temporary" WINEPREFIX="$temporary/wine" WINEDEBUG=-all
export WINEDLLOVERRIDES='mscoree,mshtml=' PATH="/usr/lib/wine:$PATH"
trap 'wineserver64 -k || :; rm -rf -- "$temporary"' EXIT
wine64 wineboot --init
drive="$WINEPREFIX/drive_c"
app="$drive/Program Files/Foldreach"
marker="$drive/users/qa-profile/untouched"
mkdir -p "$(dirname "$marker")"
echo synthetic > "$marker"
installer() {
    local mode="$1" file="$2" log="$drive/setup.log" status=0
    [[ "$file" = /* && -f "$file" ]] || return 2
    wine64 msiexec "$mode" "Z:$file" /qn /norestart /l*v 'C:\setup.log' || status=$?
    if [[ "$status" != 0 ]]; then
        tr -d '\000' < "$log" > "$temporary/diagnostics"
        grep -aiE 'LaunchConditions|version of Foldreach|WIX_DOWNGRADE_DETECTED|Return value 3' "$temporary/diagnostics" | tail -12 || tail -15 "$temporary/diagnostics"
        return "$status"
    fi
}
check_install() {
    local version="${1##*/Foldreach-}"
    version="${version%-windows-*}"
    test -s "$app/Foldreach.exe"
    test -s "$app/resources/app/native/foldreach-input.exe"
    grep -Fq "\"version\": \"$version\"" "$app/resources/app/package.json"
    test -n "$(find "$drive" -name Foldreach.lnk -print -quit)"
    grep -q synthetic "$marker"
}
if [[ $# == 2 ]]; then
    installer /i "$2"
    check_install "$2"
fi
installer /i "$1"
check_install "$1"
if [[ $# == 2 ]]; then
    if installer /i "$2"; then
        echo 'Downgrade was unexpectedly accepted' >&2
        exit 1
    fi
    grep -aiEq 'version of Foldreach is installed|WIX_DOWNGRADE_DETECTED = [{]' "$temporary/diagnostics"
    check_install "$1"
    echo 'PASS upgrade and downgrade rejection'
fi
installer /x "$1"
test ! -e "$app/Foldreach.exe"
test -z "$(find "$drive" -name Foldreach.lnk -print -quit)"
grep -q synthetic "$marker"
echo 'PASS MSI installation, Start menu, uninstall and preservation of unrelated user data'
