class Numen < Formula
  desc "Event-driven desktop familiar for the Arcana ecosystem"
  homepage "https://github.com/Noswad123/numen"
  url "https://github.com/Noswad123/numen.git", branch: "main"
  version "0.1.0-dev"
  head "https://github.com/Noswad123/numen.git", branch: "main"

  depends_on "rust" => :build

  def install
    system "cargo", "install", *std_cargo_args
  end

  def caveats
    <<~EOS
      Open one unattached familiar with:
        numen

      Bare numen reuses the graphical runtime service or bootstraps it detached.
      For the foreground alternative, use:
        numen run

      A graphical desktop is required. Installation does not launch Numen or
      register OS services/autostart; the runtime service is separate.
      Validate the embedded artwork without opening a window with:
        numen check-assets

      On Linux, auto mode prefers supported Wayland layer-shell, with ordinary
      Wayland/X11 windows as fallback. Desktop runtime libraries are required;
      ordinary windows also need a working graphics stack. See upstream Linux
      guide for prerequisites and backend limitations.
    EOS
  end

  test do
    assert_match "numen", shell_output("#{bin}/numen --version")
    output = shell_output("#{bin}/numen check-assets")
    assert_match "validated embedded RGBA atlas", output
    assert_match "running-right", output
  end
end
