#!/bin/sh

set -eu

FLUTTER_VERSION="3.50.0"
FLUTTER_ROOT="$HOME/flutter"

cd "$CI_PRIMARY_REPOSITORY_PATH"

if [ ! -x "$FLUTTER_ROOT/bin/flutter" ]; then
  git clone https://github.com/flutter/flutter.git --depth 1 -b "$FLUTTER_VERSION" "$FLUTTER_ROOT"
fi

export PATH="$HOME/.cargo/bin:$FLUTTER_ROOT/bin:$PATH"

if [ ! -x "$HOME/.cargo/bin/rustup" ]; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable
fi

# Cargokit builds the Rust plugins in parallel, and each one adds the target it
# needs; concurrent rustup downloads of the same component race on the same
# file. Add the targets once here so the builds find them installed.
rustup target add aarch64-apple-darwin x86_64-apple-darwin

flutter --version
flutter precache --macos
flutter pub get

if [ -n "${MIXIN_GIPHY_KEY:-}" ]; then
  flutter build macos --config-only --release --dart-define="MIXIN_GIPHY_KEY=$MIXIN_GIPHY_KEY"
else
  flutter build macos --config-only --release
fi

cd macos
pod install --repo-update
