#!/usr/bin/env bash
# Builds a signed apt repository (channel "beta") from .deb files, ready to serve from any static web host.
#
#   linux/packaging/build-apt-repo.sh <out-dir> <deb>...
#
# apt doesn't check a signature on each .deb. It checks the signature on the repository's Release file, which
# lists the checksum of the Packages index, which lists the checksum of every .deb. So signing the one file
# covers everything, and that is the only place the key is used.
#
# The signing key comes from the gpg keyring of whoever runs this (CI imports it from a secret for the length of
# the run). APT_KEY_ID picks the key when there is more than one; APT_SIGNING_PASSPHRASE is its passphrase, if it
# has one. The private key is never written into the repository: only its public half is, as
# boostbar-archive-keyring.gpg (and .asc), which is what users install to trust the repository.
# Needs apt-ftparchive (Debian/Ubuntu package apt-utils) and gpg.
set -euo pipefail
OUT="$1"; shift
SUITE=beta
[[ $# -gt 0 ]] || { echo "no .deb files given" >&2; exit 2; }
KEY="${APT_KEY_ID:-$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }')}"
[[ -n "$KEY" ]] || { echo "no signing key in the gpg keyring" >&2; exit 1; }

ARCHES="amd64 arm64"
mkdir -p "$OUT/pool/main/b/boostbar"
for d in "$@"; do [[ -e "$OUT/pool/main/b/boostbar/$(basename "$d")" ]] || cp "$d" "$OUT/pool/main/b/boostbar/"; done
cd "$OUT"

# the list of packages for each kind of PC, with each one's size and checksums
for a in $ARCHES; do
  mkdir -p "dists/$SUITE/main/binary-$a"
  apt-ftparchive --arch "$a" packages pool > "dists/$SUITE/main/binary-$a/Packages"
  gzip -9nk -f "dists/$SUITE/main/binary-$a/Packages"
done

# the Release file: checksums of the lists above (written outside dists/ first, so it doesn't list itself)
rm -f "dists/$SUITE/Release" "dists/$SUITE/InRelease" "dists/$SUITE/Release.gpg"
apt-ftparchive \
  -o APT::FTPArchive::Release::Origin="BoostBar" \
  -o APT::FTPArchive::Release::Label="BoostBar (beta)" \
  -o APT::FTPArchive::Release::Suite="$SUITE" \
  -o APT::FTPArchive::Release::Codename="$SUITE" \
  -o APT::FTPArchive::Release::Architectures="$ARCHES" \
  -o APT::FTPArchive::Release::Components="main" \
  -o APT::FTPArchive::Release::Description="BoostBar for Linux, beta channel" \
  release "dists/$SUITE" > Release.tmp
mv Release.tmp "dists/$SUITE/Release"

# sign it: InRelease (the signature inside the file) is what apt reads; Release.gpg is the older detached form
SIGN=(gpg --batch --yes --local-user "$KEY" --digest-algo SHA512)
[[ -n "${APT_SIGNING_PASSPHRASE:-}" ]] && SIGN+=(--pinentry-mode loopback --passphrase "$APT_SIGNING_PASSPHRASE")
"${SIGN[@]}" --clearsign -o "dists/$SUITE/InRelease" "dists/$SUITE/Release"
"${SIGN[@]}" --armor --detach-sign -o "dists/$SUITE/Release.gpg" "dists/$SUITE/Release"

# the public key, for users
gpg --batch --yes --export "$KEY" > boostbar-archive-keyring.gpg
gpg --batch --yes --armor --export "$KEY" > boostbar-archive-keyring.asc

echo "apt repository in $OUT, signed by $KEY:"
grep -h -E "^(Version|Filename):" dists/$SUITE/main/binary-*/Packages
