#!/usr/bin/env bash
# Installs the swift.org release toolchain for Ubuntu 24.04 (x86_64 or aarch64) without sudo.
# Idempotent: does nothing when $ROOT/$VER/usr/bin/swiftc already exists.
#   FUZZ_SWIFT_ROOT  install root          (default /work/fuzz-swift-toolchain)
#   SWIFT_VERSION    release to install    (default 6.4.3)
# The tarball signature is verified against the swift.org PGP keys; the install aborts if it does not verify.
# Shared by the termex and nodex fuzz campaigns (same file in both repos).
set -euo pipefail

VER="${SWIFT_VERSION:-6.4.3}"
ROOT="${FUZZ_SWIFT_ROOT:-/work/fuzz-swift-toolchain}"
DEST="$ROOT/$VER"

if [ -x "$DEST/usr/bin/swiftc" ]; then
  echo "toolchain $VER already installed in $DEST"
  exit 0
fi

case "$(uname -m)" in
  x86_64)  DIR=ubuntu2404;         SUFFIX="ubuntu24.04" ;;
  aarch64) DIR=ubuntu2404-aarch64; SUFFIX="ubuntu24.04-aarch64" ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

BASE="https://download.swift.org/swift-$VER-release/$DIR/swift-$VER-RELEASE"
TARBALL="swift-$VER-RELEASE-$SUFFIX.tar.gz"
mkdir -p "$ROOT"
WORK="$(mktemp -d "$ROOT/.install.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

echo "downloading $TARBALL"
curl -fsSL --retry 3 -o "$WORK/$TARBALL" "$BASE/$TARBALL"
curl -fsSL --retry 3 -o "$WORK/$TARBALL.sig" "$BASE/$TARBALL.sig"
curl -fsSL --compressed --retry 3 -o "$WORK/all-keys.asc" https://www.swift.org/keys/all-keys.asc

export GNUPGHOME="$WORK/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --import "$WORK/all-keys.asc"
gpg --batch --verify "$WORK/$TARBALL.sig" "$WORK/$TARBALL"
sha256sum "$WORK/$TARBALL" | tee "$ROOT/$TARBALL.sha256"

mkdir -p "$WORK/x"
tar -xzf "$WORK/$TARBALL" -C "$WORK/x" --strip-components=1
rm -rf "$DEST"
mv "$WORK/x" "$DEST"
ln -sfn "$DEST" "$ROOT/current"
echo "installed $("$DEST/usr/bin/swiftc" --version 2>&1 | head -1) in $DEST"
