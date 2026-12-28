#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "$(uname -m)" in
  x86_64) arch=x64 ;;
  aarch64) arch=arm64 ;;
  *) echo "Unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
version=$(awk -F '[ +]' '/^version:/ {print $2; exit}' pubspec.yaml)
flutter build linux --release --dart-define=JELLYBOX_SIDELOAD=true "$@"
bundle="build/linux/$arch/release/bundle"
out="$PWD/dist/linux/JellyBox-$(uname -m).AppImage"
mkdir -p dist/linux
bash linux/packaging/bundle-libs.sh "$bundle"
bash linux/packaging/make-appimage.sh "$bundle" "$out" "$version"
chmod +x "$out"
echo "Built $out"
