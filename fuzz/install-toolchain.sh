#!/usr/bin/env bash
# Installs the swift.org release toolchain (x86_64 or aarch64) without sudo: the Ubuntu 24.04 build on a 24.04 host,
# the Ubuntu 26.04 build everywhere else.
# Idempotent: does nothing when $ROOT/$VER/usr/bin/swiftc already exists.
#   FUZZ_SWIFT_ROOT  install root          (default ~/.cache/fuzz-swift-toolchain)
#   SWIFT_VERSION    release to install    (default 6.4.4)
# The tarball signature is verified against the swift.org PGP keys; the install aborts if it does not verify.
set -euo pipefail

VER="${SWIFT_VERSION:-6.4.4}"
ROOT="${FUZZ_SWIFT_ROOT:-$HOME/.cache/fuzz-swift-toolchain}"
DEST="$ROOT/$VER"

if [ -x "$DEST/usr/bin/swiftc" ]; then
  echo "toolchain $VER already installed in $DEST"
  ln -sfn "$DEST" "$ROOT/current"
  exit 0
fi

# A toolchain built for a newer Ubuntu does not run on an older one.
OS=26.04
if [ "$(. /etc/os-release && echo "${VERSION_ID:-}")" = 24.04 ]; then OS=24.04; fi

case "$(uname -m)" in
  x86_64)  DIR="ubuntu${OS/./}";         SUFFIX="ubuntu$OS" ;;
  aarch64) DIR="ubuntu${OS/./}-aarch64"; SUFFIX="ubuntu$OS-aarch64" ;;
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
