#!/usr/bin/env bash
# Run inside the disposable release container, with no network and only the Linux packages mounted.
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" == 0 && $# == 1 ]] || exit 2
release="$(cd "$(dirname "$0")/.." && pwd)"
packages="$(cd "$1" && pwd)"
work="$(mktemp -d)"
export GNUPGHOME="$work/gpg"
trap 'gpgconf --kill gpg-agent || :; rm -rf -- "$work"' EXIT
mkdir -m 700 "$GNUPGHOME"
chmod 755 "$work"
cd "$work"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'Foldreach QA <qa@foldreach.invalid>' ed25519 sign 1d
fingerprint="$(gpg --batch --with-colons --list-secret-keys | awk -F: '$1=="fpr" {print $10;exit}')"
python3 -B "$release/apt.py" "$packages" "$work/repo" --fingerprint "$fingerprint"
version="$(python3 -B "$release/version.py" --print version)"
mkdir lists
cat > qa.sources <<SOURCES
Types: deb
URIs: file:$work/repo
Suites: stable
Components: main
Architectures: amd64 arm64
Signed-By: $work/repo/foldreach-archive-keyring.gpg
SOURCES
args=(-o "Dir::Etc::sourcelist=$work/qa.sources" -o 'Dir::Etc::sourceparts=-' -o "Dir::State::lists=$work/lists"
    -o 'APT::Architectures::=amd64' -o 'APT::Architectures::=arm64' -o 'APT::Get::List-Cleanup=0')
apt-get "${args[@]}" update --error-on=any
mkdir downloads
chown _apt downloads
for arch in amd64 arm64; do
    apt-cache "${args[@]}" policy "foldreach:$arch" | grep -F "Candidate: $version"
    (cd downloads && apt-get "${args[@]}" download "foldreach:$arch=$version")
    file="foldreach_${version}_$arch.deb"
    cmp "downloads/$file" "$packages/$file"
done
# A valid, signed index must not allow a different package at the expected URL.
file="foldreach_${version}_arm64.deb"
rm "downloads/$file"
printf 'X' | dd of="repo/pool/main/f/foldreach/$file" bs=1 count=1 conv=notrunc 2>/dev/null
if (cd downloads && apt-get "${args[@]}" download "foldreach:arm64=$version") > package.log 2>&1; then
    echo "APT accepted a tampered package" >&2
    exit 1
fi
grep -Eqi 'Hash Sum mismatch|Hashes of expected file' package.log
# Flip one signed byte, rather than appending to an ASCII-armored block which some GPG versions ignore.
sed -i 's/Origin: Foldreach/Origin: Altered/' repo/dists/stable/InRelease
if apt-get "${args[@]}" update --error-on=any > failure.log 2>&1; then
    echo "APT accepted a tampered release" >&2
    exit 1
fi
grep -Eqi 'signature|OpenPGP|BADSIG' failure.log
echo 'PASS APT resolved and downloaded both exact packages and rejected both a changed deb and a forged InRelease'
