class RealmHost < Formula
  desc "Dedicated macOS campaign host for The Unwritten Realm"
  homepage "https://github.com/acwilan/the-unwritten-realm"
  url "https://github.com/acwilan/the-unwritten-realm/releases/download/realm-host-v0.2.0/realm-host-0.2.0-macos-universal.tar.gz"
  version "0.2.0"
  sha256 "a91056ad673b893beffb770e89ee1ba2ab61b0835bbbbb80d8b3c0bcd2ee7f59"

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
