"""Offline packaging regressions; never build, install, or run the release CLI."""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
FORMULA = ROOT / "Formula" / "mw.rb"
PIN = "bd5c44065058ea73d3ca9886c4c7bb28c910e7b5"
CHECKSUM = "0f47f6d884441b992c48394cffded844359a3813a0dd12e002fa781c45df87d6"

loader = importlib.machinery.SourceFileLoader("arcana_release_test", str(ROOT / "scripts" / "release"))
spec = importlib.util.spec_from_loader(loader.name, loader)
release = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = release  # dataclasses resolves annotations through sys.modules.
loader.exec_module(release)


class MwPackagingTests(unittest.TestCase):
    def test_pinned_rust_formula(self):
        text = FORMULA.read_text()
        self.assertIn(f'url "https://github.com/Noswad123/mind-weaver/archive/{PIN}.tar.gz"', text)
        self.assertIn(f'sha256 "{CHECKSUM}"', text)
        self.assertRegex(text, r'(?m)^  version "0\.1\.3"$')
        self.assertRegex(text, r'(?m)^  revision 3$')
        self.assertRegex(text, r'depends_on "rust"\s*=>\s*:build')
        self.assertRegex(text, r'system "cargo", "install", \*std_cargo_args\(path:\s*["\x27]crates/mw["\x27]\)')
        self.assertNotRegex(text, r'depends_on "go"|system "go"|std_go_args|ldflags')
        self.assertIn(PIN, (ROOT / "README.md").read_text())

    def test_formula_smoke_checks_task_safety_in_isolated_fixtures(self):
        text = FORMULA.read_text()
        smoke = text.split("  test do\n", 1)[1]
        self.assertIn('assert_match "--require-task-safety-v1", shell_output("#{bin}/mw todos sync --help")', smoke)
        self.assertIn('shell_output("#{bin}/mw todos snapshot --json")', smoke)
        self.assertIn('assert_equal "1", snapshot.fetch("schemaVersion")', smoke)
        self.assertIn('assert_equal "saved-markdown", snapshot.fetch("source")', smoke)
        self.assertIn('assert_equal [], snapshot.fetch("items")', smoke)
        self.assertIn('assert_empty (testpath/"notes").children', smoke)
        self.assertIn('ENV["COMMANDS_DB_PATH"] = testpath/"must-not-create/commands.db"', smoke)
        self.assertLess(smoke.index('ENV["MW_CONFIG"]'),
                        smoke.index('shell_output("#{bin}/mw todos sync --require-task-safety-v1")'))
        self.assertIn('shell_output("#{bin}/mw todos dashboard plan --json")', smoke)
        self.assertIn('assert_equal "dashboard-format-plan", plan.fetch("kind")', smoke)
        self.assertIn('refute_match "<!-- mw-dashboard", dashboard.read', smoke)
        self.assertIn('JSON.parse((testpath/"notes/.dashboard.md.mw.json").read)', smoke)
        self.assertIn('assert_match "- [x] Package test task", source.read', smoke)

    def test_clean_dashboard_caveats_preserve_explicit_conversion_boundary(self):
        for path in (FORMULA, ROOT / "README.md"):
            text = path.read_text()
            self.assertIn("mw todos dashboard plan --json", text)
            self.assertIn("sidecar", text)
            self.assertIn("V2", text)
            self.assertIn("not converted automatically", text)

    def test_formula_isolates_all_subprocesses_before_config_loading(self):
        smoke = FORMULA.read_text().split("  test do\n", 1)[1]
        first_command = smoke.index("shell_output(")
        for key in ("MW_CONFIG", "NOTES_DIR", "NOTES_DB_PATH", "COMMANDS_DB_PATH",
                    "INBOX_PATH", "MW_INBOX_PATH", "DASHBOARD_PATH"):
            self.assertLess(smoke.index(f'ENV["{key}"] ='), first_command)
        for key in ("SCHEMA_PATH", "NOTES_SCHEMA_PATH"):
            self.assertLess(smoke.index(f'ENV.delete("{key}")'), first_command)
        self.assertLess(smoke.index('(testpath/"config.toml").write <<~TOML'),
                        smoke.index("    TOML\n"))
        self.assertLess(smoke.index("    TOML\n"), first_command)
        self.assertIn('db_path = #{ENV.fetch("NOTES_DB_PATH").to_json}', smoke)
        self.assertIn('File.write(dashboard, dashboard.read.sub(', smoke)
        self.assertNotRegex(smoke, r"\bdashboard\.write\b")

    def test_formula_discovers_ticket_schema_by_baseline_membership(self):
        smoke = FORMULA.read_text().split("  test do\n", 1)[1]
        self.assertIn('assert_includes schemas.fetch("schemas").map { |schema| schema.fetch("domain") }, "ticket"', smoke)
        self.assertIn('JSON.parse(shell_output("#{bin}/mw schema show ticket --json"))', smoke)
        self.assertIn('assert_equal "1", ticket_schema.fetch("schemaVersion")', smoke)
        self.assertIn('assert_equal "ticket", ticket_schema.fetch("domain")', smoke)
        self.assertIn('assert_equal "ticket", ticket_schema.fetch("schema").fetch("domain")', smoke)
        self.assertIn('required = ticket_schema.fetch("schema").fetch("meta").fetch("required")', smoke)
        self.assertIn('assert_kind_of Array, required', smoke)
        self.assertIn('%w[id domains status apps].each { |field| assert_includes required, field }', smoke)
        self.assertNotRegex(smoke, r'assert_equal\s+\d+,\s*schemas\.fetch\("schemas"\)\.(?:size|length)')
        self.assertNotRegex(smoke, r'assert_equal\s+%w\[.*?\],\s*required')

    def test_formula_ingests_ticket_fixtures_before_each_validation(self):
        smoke = FORMULA.read_text().split("  test do\n", 1)[1]
        db_switch = 'ENV["NOTES_DB_PATH"] = testpath/"fixture-db/notes.db"'
        before, phase = smoke.split(db_switch, 1)
        self.assertIn('ENV["NOTES_DB_PATH"] = testpath/"must-not-create/notes.db"', before)
        self.assertIn('ENV["COMMANDS_DB_PATH"] = testpath/"must-not-create/commands.db"', before)
        self.assertEqual(smoke.count('ENV["COMMANDS_DB_PATH"] ='), 1)
        self.assertEqual(before.count('refute_path_exists testpath/"must-not-create"'), 3)
        self.assertIn('assert_match "- [x] Package test task", source.read', before)
        self.assertNotIn("notes ingest", before)
        fixture = phase.split("ticket.write <<~MARKDOWN\n", 1)[1].split("    MARKDOWN\n", 1)[0]
        for field in ("id: formula-ticket-valid", "domains: [ticket]", "status: backlog",
                      "apps: [mind-weaver]", "## Summary", "## Acceptance Criteria",
                      "## Dependencies", "## Verification", "## Implementation Notes"):
            self.assertIn(field, fixture)
        self.assertRegex(fixture, r"## Acceptance Criteria\n\s+- \S")
        calls = re.findall(r'shell_output\("#\{bin\}/mw notes ([^"\n]+)"(, 1)?\)', phase)
        self.assertEqual(calls, [("ingest", ""), ("validate --domain ticket", ""),
                                 ("ingest", ""), ("validate --domain ticket", ", 1")])
        good, bad = phase.split('(testpath/"notes/bad-ticket.md").write', 1)
        self.assertIn('assert_match "1 note(s) checked for ticket", validation', good)
        self.assertIn('assert_match "Validation passed", validation', good)
        self.assertIn('ticket.read.sub("formula-ticket-valid", "formula-ticket-invalid")', bad)
        self.assertIn('.sub("status: backlog\\n", "")', bad)
        for evidence in ("2 note(s) checked for ticket", "bad-ticket.md", "missing meta.status"):
            self.assertIn(f'assert_match "{evidence}", validation', bad)
        for section in (good, bad):
            self.assertIn('assert_path_exists testpath/"fixture-db/notes.db"', section)
            self.assertIn('refute_path_exists testpath/"must-not-create"', section)

    def test_release_rewrite_resets_packaging_revision(self):
        original = FORMULA.read_text()
        self.assertEqual(release.formula_version(original, None), "0.1.3")
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "mw.rb"
            path.write_text(original)
            formula = release.load_formula(path, Path(directory))
            self.assertEqual(formula.current_version, "0.1.3")
            self.assertEqual(formula.repo_slug, "Noswad123/mind-weaver")
            self.assertEqual(release.bump_version(formula.current_version, "patch"), "0.1.4")
            with mock.patch.object(release, "run", side_effect=AssertionError("external command")):
                with contextlib.redirect_stdout(io.StringIO()):
                    release.update_formula_file(formula, "v0.1.4", "a" * 64, dry_run=False)
            rewritten = path.read_text()
            self.assertEqual(release.formula_version(rewritten, None), "0.1.4")
            self.assertNotRegex(rewritten, r"(?m)^\s*(version|revision)\s+")
            expected = []
            for line in original.splitlines():
                if line.strip().startswith(("version ", "revision ")):
                    continue
                if line.strip().startswith("url "):
                    line = '  url "https://github.com/Noswad123/mind-weaver/archive/refs/tags/v0.1.4.tar.gz"'
                elif line.strip().startswith("sha256 "):
                    line = f'  sha256 "{"a" * 64}"'
                expected.append(line)
            # Exact comparison also preserves the Rust build, test block, and head.
            self.assertEqual(rewritten, "\n".join(expected) + "\n")

    def test_migration_caveats_disclose_compatibility_limits(self):
        formula = FORMULA.read_text()
        readme = (ROOT / "README.md").read_text()
        self.assertIn("def caveats", formula)
        self.assertNotIn('desc "Local-first notes, todos, and optional Hive Mind sync CLI"', formula)
        for text in (formula, readme):
            self.assertIn("migration preview", text)
            self.assertIn("Hive Sync", text)
            self.assertIn("mw sync", text)
            self.assertIn("mw todos snapshot --json", text)
            self.assertIn("task-safety-v1", text)
            self.assertIn("--require-task-safety-v1", text)
            self.assertNotIn("task-safety-v1 are also not implemented", text)

    def test_release_rewrite_dry_run_preserves_bytes(self):
        original = FORMULA.read_bytes()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "mw.rb"
            path.write_bytes(original)
            formula = release.load_formula(path, Path(directory))
            with mock.patch.object(release, "run", side_effect=AssertionError("external command")):
                with contextlib.redirect_stdout(io.StringIO()):
                    release.update_formula_file(formula, "v0.1.4", "a" * 64, dry_run=True)
            self.assertEqual(path.read_bytes(), original)

    def test_all_required_formulae_have_main_head_and_matching_manifest_policy(self):
        ruby = shutil.which("ruby")
        if ruby is None:
            self.skipTest("Ruby is required to parse the YAML manifest")
        result = subprocess.run(
            [ruby, "--disable=gems", "-rjson", "-ryaml", "-e",
             "puts JSON.generate(YAML.load_file(ARGV.fetch(0)))", str(ROOT / "tools.yaml")],
            capture_output=True, text=True, check=True,
        )
        manifest = json.loads(result.stdout)
        self.assertEqual(manifest["tap"], "Noswad123/arcana")
        names = {"arcana", "coven", "djinn", "kitsune", "mw", "numen",
                 "waystone", "wisp", "wyrm", "yggdrasil"}
        paths = sorted((ROOT / "Formula").glob("*.rb"))
        self.assertEqual({path.stem for path in paths}, names)
        self.assertEqual(len(manifest["formulae"]), len(names))
        self.assertEqual({item["name"] for item in manifest["formulae"]}, names)
        for item in manifest["formulae"]:
            with self.subTest(name=item["name"]):
                self.assertEqual(item["update_channel"], "head")
                self.assertNotIn("reinstall_on_update", item)
        mw = next(item for item in manifest["formulae"] if item["name"] == "mw")
        self.assertIn("HEAD", mw["description"])
        self.assertIn("stable remains a migration snapshot", mw["description"])
        for item in (manifest["casks"] + manifest["optional"]["formulae"]
                     + manifest["optional"]["casks"]):
            self.assertNotIn("update_channel", item)
        for path in paths:
            with self.subTest(formula=path.stem):
                text = path.read_text()
                slug = release.formula_repo_slug(text)
                self.assertEqual(re.findall(r"(?m)^  head .+$", text), [
                    f'  head "https://github.com/{slug}.git", branch: "main"'
                ])

    def test_arcana_self_identity_and_release_aliases(self):
        path = ROOT / "Formula" / "arcana.rb"
        text = path.read_text()
        self.assertEqual(re.findall(r"(?m)^  (?:homepage|url|head) .+$", text), [
            '  homepage "https://github.com/Noswad123/homebrew-arcana"',
            '  url "https://github.com/Noswad123/homebrew-arcana.git", branch: "main"',
            '  head "https://github.com/Noswad123/homebrew-arcana.git", branch: "main"',
        ])
        self.assertIn('assert_match "Tap: Noswad123/arcana", shell_output("#{bin}/arcana list")', text)
        with mock.patch.object(release, "run", side_effect=AssertionError("external command")):
            formula = release.load_formula(path, ROOT.parent)
            self.assertEqual(formula.repo_slug, "Noswad123/homebrew-arcana")
            self.assertEqual(formula.repo_name, "homebrew-arcana")
            for alias in ("arcana", "homebrew-arcana"):
                self.assertEqual(release.selected_formulae([formula], [alias]), [formula])
            with self.assertRaisesRegex(SystemExit, "unknown tool"):
                release.selected_formulae([formula], ["homebrew-jamal-arcana"])
        self.assertIn("arcana", release.NON_RELEASE_FORMULAE)
        self.assertIn('ensure_clean(tap_dir, "homebrew-arcana", allow_dirty=args.allow_dirty)',
                      (ROOT / "scripts" / "release").read_text())

    def test_tap_rename_does_not_rewrite_upstream_or_app_identity(self):
        # Parsing old upstream content must not silently canonicalize repository names.
        old = '  homepage "https://github.com/Noswad123/homebrew-jamal-arcana"\n'
        self.assertEqual(release.formula_repo_slug(old), "Noswad123/homebrew-jamal-arcana")
        self.assertEqual(release.formula_repo_slug(FORMULA.read_text()), "Noswad123/mind-weaver")
        cask = (ROOT / "Casks" / "mind-weaver.rb").read_text()
        self.assertIn('url "https://github.com/Noswad123/mind-weaver-swift/releases/', cask)
        for suffix in ("", ".plist", ".savedState"):
            self.assertIn(f"jamal-arcana.MindWeaver{suffix}\"", cask)
        self.assertFalse((ROOT / "tap_migrations.json").exists(),
                         "A repository rename uses Homebrew's GitHub redirect handling, not a self-loop map")

    def test_release_preserves_all_formula_bodies_and_exactly_one_head(self):
        for source in sorted((ROOT / "Formula").glob("*.rb")):
            with self.subTest(name=source.stem), tempfile.TemporaryDirectory() as directory:
                original = source.read_text()
                path = Path(directory) / source.name
                path.write_text(original)
                formula = release.load_formula(path, Path(directory))
                with mock.patch.object(release, "run", side_effect=AssertionError("external command")):
                    with contextlib.redirect_stdout(io.StringIO()):
                        release.update_formula_file(formula, "v9.0.0", "a" * 64, dry_run=False)
                        first = path.read_text()
                        release.update_formula_file(formula, "v9.0.0", "a" * 64, dry_run=False)
                self.assertEqual(path.read_text(), first)
                self.assertEqual(re.findall(r"(?m)^  head .+$", first),
                                 re.findall(r"(?m)^  head .+$", original))
                self.assertEqual(re.findall(r"(?m)^  sha256 .+$", first),
                                 [f'  sha256 "{"a" * 64}"'])
                self.assertIn(f'  url "https://github.com/{formula.repo_slug}/archive/refs/tags/v9.0.0.tar.gz"', first)
                self.assertNotRegex(first, r"(?m)^  (version|revision) ")
                # Everything except stable version metadata must survive byte-for-byte.
                metadata = r"(?m)^  (?:url|sha256|version|revision) [^\n]*\n"
                self.assertEqual(re.sub(metadata, "", original), re.sub(metadata, "", first))

    def test_release_insertion_without_license_preserves_nested_resources(self):
        resource = '''  resource "assets" do
    url "https://example.com/assets.tar.gz"
    version "2.0.0"
    sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  end
'''
        original = '''class Example < Formula
  homepage "https://github.com/Noswad123/example"
  url "https://github.com/Noswad123/example.git", branch: "main"
  version "0.1.0-dev"
  revision 7
  # A comment mentioning head must not suppress insertion.
''' + resource + "end\n"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "example.rb"
            path.write_text(original)
            formula = release.load_formula(path, Path(directory))
            with mock.patch.object(release, "run", side_effect=AssertionError("external command")):
                with contextlib.redirect_stdout(io.StringIO()):
                    release.update_formula_file(formula, "v0.1.1", "a" * 64, dry_run=False)
            rewritten = path.read_text()
            self.assertIn(resource, rewritten)
            self.assertIn(
                '  url "https://github.com/Noswad123/example/archive/refs/tags/v0.1.1.tar.gz"\n'
                f'  sha256 "{"a" * 64}"\n'
                '  head "https://github.com/Noswad123/example.git", branch: "main"\n',
                rewritten,
            )
            self.assertEqual(len(re.findall(r"(?m)^  head ", rewritten)), 1)
            self.assertNotRegex(rewritten, r"(?m)^  (version|revision|license) ")


if __name__ == "__main__":
    unittest.main()
