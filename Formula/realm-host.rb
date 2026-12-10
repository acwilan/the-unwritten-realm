class RealmHost < Formula
  desc "Dedicated macOS campaign host for The Unwritten Realm"
  homepage "https://github.com/acwilan/the-unwritten-realm"
  url "https://github.com/acwilan/the-unwritten-realm/releases/download/realm-host-v0.1.0/realm-host-0.1.0-macos-universal.tar.gz"
  version "0.1.0"
  sha256 "0f3553bb29be457049c043d4293a283667bd76be18e1402569908b520bbc9bb2"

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
