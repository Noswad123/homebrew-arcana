"""Offline Wisp packaging checks; never build or launch a native helper."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]


class WispPackagingTests(unittest.TestCase):
    def test_platform_helpers_are_packaged_without_python_rewriting(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        install = formula.split("  def install\n", 1)[1].split("  def caveats\n", 1)[0]
        self.assertIn('system "go", "build", "-o", bin/"wisp", "./cmd/wisp"', install)
        self.assertIn('if OS.mac?\n      system "swiftc", "-O", "-o", '
                      'bin/"wisp-hint-macos", "cmd/wisp-hint-macos/main.swift"', install)
        self.assertIn('else\n      bin.install "cmd/wisp-hint-linux/main.py" => "wisp-hint-linux"', install)
        self.assertIn('(bin/"wisp-hint-linux").chmod 0755', install)
        self.assertIn('zsh_completion.install', install)
        self.assertIn('bash_completion.install', install)
        for forbidden in ("rewrite_shebang", "inreplace", 'depends_on "python',
                          "service do", "launchctl", 'depends_on xcode:',
                          'system "wisp', 'system bin/', '"bindings"'):
            self.assertNotIn(forbidden, formula)

    def test_formula_tests_only_inspect_help_doctor_and_helper_executable(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        test = formula.split("  test do\n", 1)[1]
        self.assertIn('shell_output("#{bin}/wisp --help")', test)
        self.assertIn('shell_output("#{bin}/wisp doctor")', test)
        self.assertEqual(test.count("shell_output("), 2)
        self.assertIn('helper = OS.mac? ? "wisp-hint-macos" : "wisp-hint-linux"', test)
        self.assertIn('assert_predicate bin/helper, :executable?', test)

    def test_doctor_uses_isolated_socket_and_packaged_helper(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        test = formula.split("  test do\n", 1)[1]
        doctor = test.index('shell_output("#{bin}/wisp doctor")')
        for setup in ('helper = OS.mac? ? "wisp-hint-macos" : "wisp-hint-linux"',
                      'ENV["WISP_SOCKET_PATH"] = (testpath/"wispd.sock").to_s',
                      'ENV["WISP_HINT_HELPER"] = (bin/helper).to_s'):
            self.assertLess(test.index(setup), doctor)
        self.assertLess(test.index('helper = OS.mac?'),
                        test.index('ENV["WISP_HINT_HELPER"]'))
        self.assertNotIn('assert_match "  native hint: dependencies ok', test)
        self.assertNotIn('shell_output("#{bin}/#{helper}', test)

    def test_linux_caveats_keep_distro_gtk3_dependencies_conditional(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        caveats = formula.split("  def caveats\n", 1)[1].split("  test do\n", 1)[0]
        linux = caveats.split("#{if OS.linux?\n", 1)[1].split("end}", 1)[0]
        for expected in ("/usr/bin/python3", "distro-provided", "PyGObject", "Pycairo",
                         "GTK 3 (Gtk/Gdk 3.0)", "gtk-layer-shell (GtkLayerShell 0.1)",
                         "not Homebrew Python packages",
                         "pacman -S python-gobject python-cairo gtk3 gtk-layer-shell"):
            self.assertIn(expected, linux)
        for forbidden in ("GTK4", "GTK 4", 'depends_on "pygobject',
                          'depends_on "py3cairo', 'depends_on "gtk',
                          'depends_on "python'):
            self.assertNotIn(forbidden, formula)

    def test_doctor_caveats_distinguish_imports_from_display_validation(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        caveats = formula.split("  def caveats\n", 1)[1].split("  test do\n", 1)[0]
        self.assertIn("A platform-native helper is bundled; use wisp doctor for diagnostics.",
                      caveats)
        linux = caveats.split("#{if OS.linux?\n", 1)[1].split("end}", 1)[0]
        for expected in ("wisp doctor runs the helper with --check for imports only",
                         "without opening a panel", "display not checked",
                         "does not validate a Wayland session or compositor support"):
            self.assertIn(expected, linux)

    def test_caveats_and_readme_explain_passive_palette_and_optional_menu(self):
        formula = (ROOT / "Formula" / "wisp.rb").read_text()
        readme = (ROOT / "README.md").read_text()
        for text in (formula, readme):
            for expected in ("wisp palette [show|close|text]", "native passive Palette",
                             "Option+Space (Alt+Space)", "prefix mode",
                             "wisp menu", "Kitty/fzf", "~/.config/wisp/actions.toml",
                             "Installation does not modify", "launch the native helper",
                             "/usr/bin/python3", "PyGObject", "Pycairo", "GTK 3",
                             "gtk-layer-shell"):
                self.assertIn(expected, text)
            self.assertNotIn("fzf powers `wisp palette`", text)
        self.assertIn("if OS.linux?", formula)
        self.assertIn('depends_on "fzf"', formula)


if __name__ == "__main__":
    unittest.main()
