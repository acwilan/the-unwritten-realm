#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: $0 VERSION OUTPUT_DIRECTORY" >&2
    exit 2
fi

version=$1
mkdir -p "$2"
output=$(cd "$2" && pwd)
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
package="realm-player-$version-macos-universal"
stage="$work/$package"

xcodebuild -project "$root/TheUnwrittenRealm.xcodeproj" \
    -scheme realm-player -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$work/build" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build

mkdir -p "$stage"
install -m 755 "$work/build/Build/Products/Release/realm-player" "$stage/realm-player"
for architecture in arm64 x86_64; do
    lipo "$stage/realm-player" -verify_arch "$architecture"
done
codesign --force --sign - "$stage/realm-player"
codesign --verify --all-architectures "$stage/realm-player"
"$stage/realm-player" --help >/dev/null

COPYFILE_DISABLE=1 tar -czf "$output/$package.tar.gz" -C "$work" "$package"
(
    cd "$output"
    shasum -a 256 "$package.tar.gz" > "$package.tar.gz.sha256"
)
checksum=$(cut -d ' ' -f 1 "$output/$package.tar.gz.sha256")

cat > "$output/realm-player.rb" <<FORMULA
class RealmPlayer < Formula
  desc "Terminal campaign player for The Unwritten Realm"
  homepage "https://github.com/acwilan/the-unwritten-realm"
  url "https://github.com/acwilan/the-unwritten-realm/releases/download/realm-player-v$version/$package.tar.gz"
  version "$version"
  sha256 "$checksum"

  depends_on macos: :tahoe

  def install
    bin.install "realm-player"
  end

  test do
    assert_match "realm-player join", shell_output("#{bin}/realm-player --help")
  end
end
FORMULA

printf 'Package, checksum, and Homebrew formula: %s\n' "$output"
