#!/usr/bin/env bash
# Build one Unix-side QA library. Never copy this library or test flags into Foldreach packages.
set -euo pipefail
[[ "$(dpkg --print-architecture)" == arm64 ]]
[[ "$(dpkg-query -W -f='${Version}' libwine)" == '12.0~rc2~repack-2' ]]
curl --retry 3 -fsSL https://codeload.github.com/wine-mirror/wine/tar.gz/refs/tags/wine-12.0-rc2 -o wine.tgz
curl --retry 3 -fsSL 'https://deb.debian.org/debian/pool/main/w/wine/wine_12.0~rc2~repack-2.debian.tar.xz' -o debian.tar.xz
sha256sum -c - <<'CHECK'
fc6fba63849797a88bde7511ac840fc289e3c104a2866167a7b9625680abe2b5  wine.tgz
15b9e0498873edb7b7bb0cc451a804bec53b70c59f621856c12bebd706ccc2f6  debian.tar.xz
CHECK
tar xf wine.tgz --strip-components=1
# Match Debian's private server directory and regenerated request headers.
tar xOf debian.tar.xz debian/patches/fixes/temporary-directory.patch |
    sed -n '/^--- a\/dlls\/ntdll\/unix\/server.c/,$p' | patch -p1
sed -i '/wine\/afd.h/i\    wine/server_tmpdir.h \\' include/Makefile.in
mv include/wine/server_protocol.h upstream.h
./tools/make_requests
grep -qx '#define SERVER_PROTOCOL_VERSION 1' include/wine/server_protocol.h
diff -I '^#define SERVER_PROTOCOL_VERSION ' upstream.h include/wine/server_protocol.h

# usr1_handler can resume after the entry BTI while the interrupted BLR
# still has BTYPE set. Provide a valid landing instruction at both labels.
# Keep branch protection enabled on the entire shared object.
sed -i '/ASM_LOCAL_LABEL("__wine_.*dispatcher_kernel_stack") ":/a\                   "hint 34\\n\\t" /* bti c on resume */' dlls/ntdll/unix/signal_arm64.c
export CFLAGS="-O2 -mbranch-protection=standard -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=2"
export LDFLAGS="-Wl,-z,relro -Wl,-z,now -Wl,-z,force-bti"
./configure --prefix=/usr --libdir=/usr/lib/aarch64-linux-gnu --bindir=/usr/lib/aarch64-linux-gnu/wine \
    --enable-win64 --disable-tests --without-freetype --without-x
make -j4 dlls/ntdll/ntdll.so
readelf -n dlls/ntdll/ntdll.so | grep 'BTI'
python3 -B check-wine-dispatch.py dlls/ntdll/ntdll.so
