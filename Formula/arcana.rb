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
    pkgshare.install "scripts/arcana-source.rb", "scripts/arcana-dispatch.rb", "scripts/arcana-watch.rb"
  end

  test do
    assert_match "Tap: Noswad123/arcana", shell_output("#{bin}/arcana list")
    assert_match "Usage: arcana source", shell_output("#{bin}/arcana source --help")
    assert_match '"version":1', shell_output("#{bin}/arcana doctor --watch --format json")
  end
end
