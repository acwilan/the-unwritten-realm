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
package="realm-host-$version-macos-universal"
stage="$work/$package"
products="$work/build/Build/Products/Release"

xcodebuild -project "$root/TheUnwrittenRealm.xcodeproj" \
    -scheme realm-host -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$work/build" -disableAutomaticPackageResolution ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build

mkdir -p "$stage"
install -m 755 "$products/realm-host" "$stage/realm-host"
cp -R "$products/realm-host-localization" "$stage/"
test -s "$stage/realm-host-localization/bell-beneath-the-inn.json"
for language in en es pt fr de it; do
    test -s "$stage/realm-host-localization/$language.lproj/Localizable.strings"
done
for architecture in arm64 x86_64; do
    lipo "$stage/realm-host" -verify_arch "$architecture"
done
codesign --force --sign - "$stage/realm-host"
codesign --verify --all-architectures "$stage/realm-host"
"$stage/realm-host" --help >/dev/null
"$stage/realm-host" campaigns list --data-dir "$work/empty-data" | grep -q "bell-beneath-the-inn"

COPYFILE_DISABLE=1 tar -czf "$output/$package.tar.gz" -C "$work" "$package"
(
    cd "$output"
    shasum -a 256 "$package.tar.gz" > "$package.tar.gz.sha256"
)
checksum=$(cut -d ' ' -f 1 "$output/$package.tar.gz.sha256")

cat > "$output/realm-host.rb" <<FORMULA
class RealmHost < Formula
  desc "Dedicated macOS campaign host for The Unwritten Realm"
  homepage "https://github.com/acwilan/the-unwritten-realm"
  url "https://github.com/acwilan/the-unwritten-realm/releases/download/realm-host-v$version/$package.tar.gz"
  version "$version"
  sha256 "$checksum"

  depends_on macos: :tahoe

  def install
    libexec.install "realm-host", "realm-host-localization"
    bin.install_symlink libexec/"realm-host"
  end

  test do
    assert_match "realm-host resume", shell_output("#{bin}/realm-host --help")
    assert_match "bell-beneath-the-inn", shell_output("#{bin}/realm-host campaigns list --data-dir #{testpath}")
  end
end
FORMULA

printf 'Package, checksum, and Homebrew formula: %s\n' "$output"
