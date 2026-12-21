class Arcana < Formula
  desc "Install and update the Jamal Arcana Homebrew ecosystem"
  homepage "https://github.com/Noswad123/homebrew-arcana"
  url "https://github.com/Noswad123/homebrew-arcana.git", branch: "main"
  version "0.1.0-dev"
  license "MIT"
  head "https://github.com/Noswad123/homebrew-arcana.git", branch: "main"

  on_linux do
    depends_on "ruby"
  end

  def install
    bin.install "scripts/arcana"
    pkgshare.install "tools.yaml", "Formula", "Casks"
    pkgshare.install "scripts/arcana-source.rb", "scripts/arcana-dispatch.rb"
    pkgshare.install "scripts/arcana-update.rb", "scripts/arcana-brew-helper.rb"
  end

  test do
    assert_match "Tap: Noswad123/arcana", shell_output("#{bin}/arcana list")
    assert_match "Usage: arcana source", shell_output("#{bin}/arcana source --help")
    assert_match "--repair", shell_output("#{bin}/arcana update --help")
    assert_path_exists pkgshare/"arcana-update.rb"
    assert_path_exists pkgshare/"arcana-brew-helper.rb"
  end
end
