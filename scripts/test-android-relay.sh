#!/usr/bin/env bash
# Called by test-relay.sh only. Stage a disposable emulator APK with a private test CA.
# No test certificate, DNS mapping or fixture configuration is included in the production project.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${ANDROID_SERIAL:-}" =~ ^emulator-[0-9]+$ && -f "${FOLDREACH_TEST_CERT:-}" ]]
[[ "$(adb -s "$ANDROID_SERIAL" emu avd name | tr -d '\r' | head -n 1)" == FoldreachQA ]]
package=org.foldreach.controller.relayqa
if adb -s "$ANDROID_SERIAL" shell pm path "$package" | grep -q '^package:'; then
    echo 'The dedicated relay fixture package already exists. Use a fresh QA emulator.' >&2
    exit 1
fi
mkdir -p .build/cross
work="$(mktemp -d "$PWD/.build/cross/test-android-XXXXXX")"
installed=0
cleanup() {
    if [[ "$installed" == 1 ]]; then adb -s "$ANDROID_SERIAL" uninstall "$package" >/dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
ln -s "$PWD/web" "$work/web"
ln -s "$PWD/Apps" "$work/Apps"
mkdir -p "$work/android/app"
cp -R android/{gradle,gradlew,gradle.properties,build.gradle,settings.gradle} "$work/android/"
cp -R android/app/{build.gradle,proguard-rules.pro,src} "$work/android/app/"
res="$work/android/app/src/main/res"
mkdir -p "$res/raw"
cp "$FOLDREACH_TEST_CERT" "$res/raw/relay_ca.der"
cat > "$res/xml/relay_fixture.xml" <<'XML'
<network-security-config>
    <domain-config>
        <domain includeSubdomains="false">desk.example.org</domain>
        <trust-anchors><certificates src="@raw/relay_ca"/></trust-anchors>
    </domain-config>
</network-security-config>
XML
(
    cd "$work/android"
    python3 - <<'PY'
from pathlib import Path
def replace(path, old, new):
    file = Path('app') / path
    text = file.read_text()
    assert text.count(old) == 1
    file.write_text(text.replace(old,new))
replace('build.gradle', "applicationId 'org.foldreach.controller'", "applicationId 'org.foldreach.controller.relayqa'")
replace('src/main/AndroidManifest.xml', '<application ', '<application android:networkSecurityConfig="@xml/relay_fixture" ')
replace('src/main/AndroidManifest.xml', 'android:name=".MainActivity"', 'android:name="org.foldreach.controller.MainActivity"')
# Only map the test coordinator's DNS lookup. Keep TLS SNI, trust checks and hostname verification unchanged.
replace('src/main/java/org/foldreach/controller/Transport.java', 'new InetSocketAddress(target,port())',
        'new InetSocketAddress(target.equals("desk.example.org") ? "10.0.2.2" : target,port())')
PY
    ./gradlew --offline assembleDebug
)
adb -s "$ANDROID_SERIAL" install "$work/android/app/build/outputs/apk/debug/app-debug.apk"
installed=1
adb -s "$ANDROID_SERIAL" shell am start -W "$package/org.foldreach.controller.MainActivity" >/dev/null
(cd web && FOLDREACH_ANDROID=1 node tests/interop.mjs)
