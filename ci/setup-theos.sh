#!/usr/bin/env bash
# Richtet Theos unter Linux ein (kein Mac noetig).
# Nutzung: THEOS=$HOME/theos ci/setup-theos.sh
set -euo pipefail
THEOS="${THEOS:-$HOME/theos}"
SDK="${SDK:-iPhoneOS16.5.sdk}"

if [ ! -d "$THEOS/.git" ]; then
  git clone --recursive --depth 1 https://github.com/theos/theos.git "$THEOS"
fi

if [ ! -x "$THEOS/toolchain/linux/iphone/bin/clang" ]; then
  mkdir -p "$THEOS/toolchain"
  curl -sSL --fail "https://github.com/L1ghtmann/llvm-project/releases/latest/download/iOSToolchain-$(uname -m).tar.xz" \
    | tar -xJf - -C "$THEOS/toolchain/"
fi

if [ ! -d "$THEOS/sdks/$SDK" ]; then
  tmp="$(mktemp -d)"
  git clone --depth 1 --filter=blob:none --no-checkout https://github.com/theos/sdks.git "$tmp/sdks"
  git -C "$tmp/sdks" sparse-checkout set "$SDK"
  git -C "$tmp/sdks" checkout
  mkdir -p "$THEOS/sdks"
  mv "$tmp/sdks/$SDK" "$THEOS/sdks/"
  rm -rf "$tmp"
fi

echo "Theos bereit: $THEOS (SDK $SDK)"
