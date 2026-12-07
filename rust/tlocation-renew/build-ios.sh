#!/bin/sh
# Builds the renew bridge for devices and copies it next to its header.
# Needs rustup's aarch64-apple-ios target: rustup target add aarch64-apple-ios
set -eu
cd "$(dirname "$0")"
export IPHONEOS_DEPLOYMENT_TARGET=17.4
# Homebrew rust has no iOS std; rustup (~/.cargo/bin) does.
export PATH="$HOME/.cargo/bin:$PATH"
cargo build --release --target aarch64-apple-ios
cp target/aarch64-apple-ios/release/libtlocation_renew.a ../../TLocation/renew/
ls -lh ../../TLocation/renew/libtlocation_renew.a
