class RealmHost < Formula
  desc "Dedicated macOS campaign host for The Unwritten Realm"
  homepage "https://github.com/acwilan/the-unwritten-realm"
  url "https://github.com/acwilan/the-unwritten-realm/releases/download/realm-host-v0.1.0/realm-host-0.1.0-macos-universal.tar.gz"
  version "0.1.0"
  sha256 "b0809ed3b946435463eac7956d11ddb566c4340a40f80cd26ca8c087a9da2c38"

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
