# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require "json"
require "yaml"
require "rbconfig"

class ArcanaTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "scripts", "arcana")
  TAP = "fixture/tools"

  def setup
    @dir = Dir.mktmpdir("arcana-test-")
    @bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(@bin)
    File.write(File.join(@bin, "brew"), "#!#{RbConfig.ruby} --disable=gems\n" + File.read(File.join(__dir__, "fixtures", "bin", "brew")))
    File.chmod(0o755, File.join(@bin, "brew"))
    File.symlink(RbConfig.ruby, File.join(@bin, "ruby"))
    uname = %w[/usr/bin/uname /bin/uname].find { |path| File.executable?(path) }
    File.symlink(uname, File.join(@bin, "uname")) if uname
    @manifest = { "tap" => TAP, "formulae" => [], "casks" => [] }
    @state = { "formula" => [], "cask" => [], "repo" => @dir, "prefix" => @dir, "failures" => [], "metadata" => {} }
    @env = {
      "PATH" => @bin, "HOME" => @dir, "ARCANA_PLATFORM" => "macos",
      "ARCANA_TOOLS_YAML" => File.join(@dir, "tools.yaml"),
      "ARCANA_UPDATE_REEXECED" => nil, "RUBYOPT" => nil, "RUBYLIB" => nil,
      "HOMEBREW_NO_AUTO_UPDATE" => nil, "HOMEBREW_NO_INSTALL_CLEANUP" => nil,
      "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" => nil,
      "FAKE_BREW_STATE" => File.join(@dir, "state.json"),
      "FAKE_BREW_LOG" => File.join(@dir, "brew.jsonl"),
      "FAKE_BREW_ENV_LOG" => File.join(@dir, "env.jsonl")
    }
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def formula(name, **attributes)
    { "name" => name }.merge(attributes.transform_keys(&:to_s))
  end

  def managed(name, **attributes)
    formula(name, update_channel: "head", **attributes)
  end

  def package(name)
    "#{TAP}/#{name}"
  end

  def info(*versions, linked: versions.first, head: "HEAD")
    { "installed" => versions.map { |version| { "version" => version } },
      "linked_keg" => linked, "versions" => { "head" => head } }
  end

  def invoke(*args, script: SCRIPT)
    File.write(@env.fetch("ARCANA_TOOLS_YAML"), YAML.dump(@manifest))
    File.write(@env.fetch("FAKE_BREW_STATE"), JSON.generate(@state))
    @output, @status = Open3.capture2e(@env, RbConfig.ruby, "--disable=gems", "-x", script, *args)
    @calls = File.exist?(@env.fetch("FAKE_BREW_LOG")) ? File.readlines(@env.fetch("FAKE_BREW_LOG")).map { |line| JSON.parse(line) } : []
    @after = JSON.parse(File.read(@env.fetch("FAKE_BREW_STATE")))
  end

  def mutations
    @calls.select { |args| %w[update tap install reinstall uninstall upgrade unlink link].include?(args.first) }
  end

  def assert_exit(code)
    assert_equal code, @status.exitstatus, @output
  end

  def test_missing_head_install_and_linked_head_check_even_when_outdated_is_empty
    @manifest["formulae"] = [managed("new"), managed("existing")]
    @state["metadata"]["existing"] = info("HEAD-old")
    @state["formula"] = ["existing"]
    invoke("update")
    assert_exit 0
    assert_includes mutations, ["install", "--HEAD", package("new")]
    assert_includes mutations, ["upgrade", "--fetch-HEAD", package("existing")]
    assert_equal 2, @calls.count(["info", "--json=v2", "--formula", package("new")])
    refute mutations.any? { |args| args.first == "uninstall" }
  end

  def test_single_stable_migration_retains_keg_and_verifies_head
    @manifest["formulae"] = [managed("tool")]
    @state["formula"] = ["tool"]
    @state["metadata"]["tool"] = info("1.0")
    invoke("update")
    assert_exit 0
    assert_equal [["update"], ["tap", TAP], ["unlink", package("tool")], ["install", "--HEAD", package("tool")]], mutations
    assert_equal %w[1.0 HEAD-fixture], @after["metadata"]["tool"]["installed"].map { |keg| keg["version"] }
    assert_equal "HEAD-fixture", @after["metadata"]["tool"]["linked_keg"]
    assert_includes @output, "migration is not atomic"
  end

  def test_failed_migration_rolls_back_without_removing_stable_or_partial_head
    @manifest["formulae"] = [managed("tool"), managed("later")]
    @state["formula"] = ["tool"]
    @state["metadata"]["tool"] = info("1.0")
    args = ["install", "--HEAD", package("tool")]
    @state["failures"] = [args]
    @state["effects"] = { JSON.generate(args) => info("1.0", "HEAD-partial", linked: "HEAD-partial") }
    invoke("update")
    assert_exit 1
    assert_equal "1.0", @after["metadata"]["tool"]["linked_keg"]
    assert_equal 2, @after["metadata"]["tool"]["installed"].size
    assert_includes mutations, ["link", package("tool")]
    assert_includes mutations, ["install", "--HEAD", package("later")]
    assert_includes @output, "original stable keg retained and relinked"
  end

  def test_successful_install_with_wrong_link_is_failure_and_rolls_back
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    @state["effects"] = { JSON.generate(["install", "--HEAD", package("tool")]) => info("1.0", "HEAD-new", linked: nil) }
    invoke("update")
    assert_exit 1
    assert_equal "1.0", @after["metadata"]["tool"]["linked_keg"]
    assert_includes @output, "head/verify"
  end

  def test_rollback_failure_is_reported_honestly
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    @state["failures"] = [["install", "--HEAD", package("tool")], ["link", package("tool")]]
    invoke("update")
    assert_exit 1
    assert_includes @output, "rollback command failed"
    assert_nil @after["metadata"]["tool"]["linked_keg"]
    assert_equal [{ "version" => "1.0" }], @after["metadata"]["tool"]["installed"]
  end

  def test_unlink_failure_stops_migration
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    @state["failures"] = [["unlink", package("tool")]]
    invoke("update")
    assert_exit 1
    refute_includes mutations, ["install", "--HEAD", package("tool")]
    assert_equal "1.0", @after["metadata"]["tool"]["linked_keg"]
  end

  def test_unusual_link_states_fail_closed_but_linked_head_with_stable_is_supported
    @manifest["formulae"] = [managed("tool")]
    [info("1.0", linked: nil), info("1.0", "HEAD-a"), info("HEAD-a", "HEAD-b", linked: "HEAD-missing"), info("1.0", "2.0"), info("HEAD-a", linked: nil)].each do |metadata|
      @state["metadata"]["tool"] = metadata
      FileUtils.rm_f(@env.fetch("FAKE_BREW_LOG"))
      invoke("update")
      assert_exit 1
      assert_equal %w[update tap], mutations.map(&:first)
      assert_includes @output, "ambiguous or unlinked"
    end
    @state["metadata"]["tool"] = info("1.0", "HEAD-a", linked: "HEAD-a")
    invoke("update")
    assert_exit 0
    assert_includes mutations, ["upgrade", "--fetch-HEAD", package("tool")]
  end

  def test_head_upgrades_retain_prior_kegs_and_follow_explicit_link_on_next_update
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0", "HEAD-old", linked: "HEAD-old")
    @state["head_upgrades"] = { "tool" => ["HEAD-new", "HEAD-next"] }
    invoke("update")
    assert_exit 0
    assert_equal "HEAD-new", @after["metadata"]["tool"]["linked_keg"]
    assert_equal %w[1.0 HEAD-old HEAD-new], @after["metadata"]["tool"]["installed"].map { |keg| keg["version"] }
    @state = @after
    FileUtils.rm_f(@env.fetch("FAKE_BREW_LOG"))
    invoke("update")
    assert_exit 0
    assert_equal "HEAD-next", @after["metadata"]["tool"]["linked_keg"]
    assert_equal %w[1.0 HEAD-old HEAD-new HEAD-next], @after["metadata"]["tool"]["installed"].map { |keg| keg["version"] }
    assert_equal 1, mutations.count(["upgrade", "--fetch-HEAD", package("tool")])
    refute mutations.any? { |args| %w[uninstall unlink link reinstall].include?(args.first) }
  end

  def test_metadata_failures_are_not_missing_and_are_aggregated_once
    @manifest["formulae"] = [managed("bad"), managed("bad"), managed("good")]
    @state["metadata"]["bad"] = "malformed"
    invoke("update")
    assert_exit 1
    assert_includes @output, "malformed brew info JSON for #{package('bad')}"
    assert_equal 1, @calls.count(["info", "--json=v2", "--formula", package("bad")])
    refute_includes mutations, ["install", "--HEAD", package("bad")]
    assert_includes mutations, ["install", "--HEAD", package("good")]
  end

  def test_query_failure_and_no_head_fail_closed
    @manifest["formulae"] = [managed("query"), managed("stable-only")]
    @state["failures"] = [["info", "--json=v2", "--formula", package("query")]]
    @state["metadata"]["stable-only"] = info(head: nil)
    invoke("update")
    assert_exit 1
    assert_includes @output, "brew info query failed for #{package('query')}"
    assert_includes @output, "HEAD unavailable"
    assert_equal %w[update tap], mutations.map(&:first)
  end

  def test_head_availability_alone_is_not_an_installed_receipt
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info
    invoke("update")
    assert_exit 0
    assert_includes mutations, ["install", "--HEAD", package("tool")]
    refute_includes mutations, ["upgrade", "--fetch-HEAD", package("tool")]
  end

  def test_rollback_refuses_when_original_stable_is_not_retained
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    @state["effects"] = { JSON.generate(["install", "--HEAD", package("tool")]) => info("HEAD-new") }
    invoke("update")
    assert_exit 1
    assert_includes @output, "original stable keg was not retained"
    assert_includes @output, "rollback refused or unverified"
    refute_includes mutations, ["link", package("tool")]
  end

  def test_rollback_refuses_when_second_stable_appears_after_failed_install
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    args = ["install", "--HEAD", package("tool")]
    retained = info("1.0", "2.0", "HEAD-partial", linked: "HEAD-partial")
    @state["failures"] = [args]
    @state["effects"] = { JSON.generate(args) => retained }
    invoke("update")
    assert_exit 1
    assert_includes @output, "rollback refused or unverified"
    assert_equal retained, @after["metadata"]["tool"]
    assert_equal 1, mutations.count(["unlink", package("tool")])
    refute_includes mutations, ["link", package("tool")]
    refute mutations.any? { |command| %w[uninstall reinstall].include?(command.first) }
  end

  def test_initial_install_verification_and_standalone_failure_are_fail_fast
    @manifest["formulae"] = [managed("bad"), managed("later")]
    @state["effects"] = { JSON.generate(["install", "--HEAD", package("bad")]) => info }
    invoke("install")
    assert_exit 1
    refute_includes mutations, ["install", "--HEAD", package("later")]
    refute_includes mutations, ["link", package("bad")]
  end

  def test_package_environment_is_scoped_and_update_is_deliberate
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    invoke("update")
    assert_exit 0
    entries = File.readlines(@env.fetch("FAKE_BREW_ENV_LOG")).map { |line| JSON.parse(line) }
    entries.each do |entry|
      if %w[install upgrade unlink link].include?(entry["args"].first)
        %w[HOMEBREW_NO_INSTALL_CLEANUP HOMEBREW_NO_AUTO_UPDATE HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK].each do |key|
          assert_equal "1", entry["env"][key]
        end
      else
        assert_empty entry["env"]
      end
    end
  end

  def prepare_self
    @manifest["formulae"] = [managed("arcana"), managed("later")]
    @state["formula"] = ["arcana"]
    @state["metadata"]["arcana"] = info("HEAD-manager")
    FileUtils.cp(SCRIPT, File.join(@bin, "arcana"))
    File.chmod(0o755, File.join(@bin, "arcana"))
    share = File.join(@dir, "share", "arcana")
    FileUtils.mkdir_p(share)
    share
  end

  def test_self_head_is_checked_once_even_when_unchanged
    prepare_self
    invoke("update")
    assert_exit 0
    assert_equal 1, mutations.count(["upgrade", "--fetch-HEAD", package("arcana")])
    assert_operator mutations.index(["upgrade", "--fetch-HEAD", package("arcana")]), :<, mutations.index(["install", "--HEAD", package("later")])
    refute_includes @output, "restarting update"
  end

  def test_self_failure_stops_before_other_packages
    prepare_self
    @state["failures"] = [["upgrade", "--fetch-HEAD", package("arcana")]]
    invoke("update")
    assert_exit 1
    refute_includes mutations, ["install", "--HEAD", package("later")]
    refute_includes @output, "Update summary:"
  end

  def test_missing_self_installs_head_before_other_packages
    prepare_self
    @state["formula"] = []
    @state["metadata"]["arcana"] = info
    invoke("update")
    assert_exit 0
    assert_equal 1, mutations.count(["install", "--HEAD", package("arcana")])
    assert_operator mutations.index(["install", "--HEAD", package("arcana")]), :<, mutations.index(["install", "--HEAD", package("later")])
    refute mutations.any? { |args| args.first == "reinstall" }
  end

  def test_stable_self_migrates_safely_before_other_packages
    prepare_self
    @state["metadata"]["arcana"] = info("1.0")
    invoke("update")
    assert_exit 0
    assert_includes mutations, ["unlink", package("arcana")]
    assert_includes mutations, ["install", "--HEAD", package("arcana")]
    assert_includes @after["metadata"]["arcana"]["installed"], { "version" => "1.0" }
    refute mutations.any? { |args| %w[uninstall reinstall].include?(args.first) }
  end

  def test_module_only_self_change_reexecs_stable_entrypoint_once_and_preserves_flags
    share = prepare_self
    target = File.join(share, "arcana-source.rb")
    fresh = File.join(@dir, "fresh-module.rb")
    File.write(target, "# original\n")
    File.write(fresh, "# changed\n")
    @state["refresh_files"] = { target => fresh }
    @manifest["optional"] = { "formulae" => [formula("optional", package: "optional")] }
    @manifest["casks"] = [{ "name" => "app" }]
    invoke("update", "--include-optional", "--no-casks")
    assert_exit 0
    assert_equal 1, mutations.count(["upgrade", "--fetch-HEAD", package("arcana")])
    assert_equal 1, @output.scan("restarting update").size
    assert_equal 1, @output.scan("Update summary:").size
    assert_includes mutations, ["install", "optional"]
    refute mutations.any? { |args| args.include?("--cask") }
  end

  def test_self_upgrade_moves_opt_to_new_cellar_and_executes_new_entrypoint_once
    @manifest["formulae"] = [managed("arcana"), managed("later")]
    @manifest["optional"] = { "formulae" => [formula("optional", package: "optional")] }
    @manifest["casks"] = [{ "name" => "app" }]
    @state["formula"] = ["arcana"]
    @state["metadata"]["arcana"] = info("HEAD-old")
    @state["head_upgrades"] = { "arcana" => ["HEAD-new"] }
    source = File.read(SCRIPT)
    roots = %w[old new].map do |version|
      root = File.join(@dir, "Cellar", "arcana", "HEAD-#{version}")
      FileUtils.mkdir_p(File.join(root, "bin"))
      share = File.join(root, "share", "arcana")
      FileUtils.mkdir_p(share)
      marker = "ARCANA_FIXTURE_ENTRYPOINT:#{version}"
      script = source.sub("#!ruby\n", "#!ruby\n$stdout.sync = true\nputs #{marker.inspect}\n")
      File.write(File.join(root, "bin", "arcana"), script)
      File.chmod(0o755, File.join(root, "bin", "arcana"))
      File.write(File.join(share, "tools.yaml"), YAML.dump(@manifest))
      File.write(File.join(share, "arcana-source.rb"), "# packaged #{version} module\n")
      root
    end
    old_root, new_root = roots
    opt = File.join(@dir, "opt", "arcana")
    FileUtils.mkdir_p(File.dirname(opt))
    File.symlink(old_root, opt)
    @state["prefix"] = opt
    @state["refresh_opt"] = { opt => new_root }
    old_entrypoint = File.join(old_root, "bin", "arcana")
    old_script = File.read(old_entrypoint)
    assert_equal old_root, File.readlink(opt)

    invoke("update", "--include-optional", "--no-casks", script: old_entrypoint)

    assert_exit 0
    assert_equal opt, @after["prefix"]
    assert_equal new_root, File.readlink(opt)
    assert_equal File.join(new_root, "bin", "arcana"), File.realpath(File.join(opt, "bin", "arcana"))
    assert_equal old_script, File.read(old_entrypoint)
    assert_equal 1, @output.lines.count { |line| line.strip == "ARCANA_FIXTURE_ENTRYPOINT:old" }
    assert_equal 1, @output.lines.count { |line| line.strip == "ARCANA_FIXTURE_ENTRYPOINT:new" }
    assert_equal 1, @output.scan("restarting update").size
    assert_equal 1, @output.scan("Update summary:").size
    assert_operator @calls.count(["--prefix", "arcana"]), :>=, 2
    assert_equal 1, mutations.count(["upgrade", "--fetch-HEAD", package("arcana")])
    assert_equal 1, mutations.count(["install", "--HEAD", package("later")])
    assert_equal 1, mutations.count(["install", "optional"])
    refute @calls.any? { |args| args.include?("--cask") }
    assert_equal "HEAD-new", @after["metadata"]["arcana"]["linked_keg"]
    assert_equal %w[HEAD-old HEAD-new], @after["metadata"]["arcana"]["installed"].map { |keg| keg["version"] }
    assert_empty @after["head_upgrades"]["arcana"]
    refute mutations.any? { |args| %w[uninstall reinstall unlink link].include?(args.first) }
  end

  def test_reexec_loads_new_manifest_and_does_not_execute_old_cellar_entrypoint
    prepare_self
    fresh = File.join(@dir, "new-tools.yaml")
    replacement = @manifest.merge("formulae" => [managed("arcana"), managed("replacement")])
    File.write(fresh, YAML.dump(replacement))
    @state["refresh_files"] = { @env.fetch("ARCANA_TOOLS_YAML") => fresh }
    # Include the bundled manifest in the fingerprint while retaining the override.
    bundled = File.join(@dir, "share", "arcana", "tools.yaml")
    File.write(bundled, "old\n")
    @state["refresh_files"][bundled] = fresh
    old = File.join(@dir, "old-cellar-arcana")
    FileUtils.cp(SCRIPT, old)
    invoke("update", script: old)
    assert_exit 0
    assert_includes mutations, ["install", "--HEAD", package("replacement")]
    refute_includes mutations, ["install", "--HEAD", package("later")]
    assert_equal 1, mutations.count(["upgrade", "--fetch-HEAD", package("arcana")])
  end

  def test_standalone_self_update_does_not_reexec
    share = prepare_self
    target = File.join(share, "module.rb")
    fresh = File.join(@dir, "fresh.rb")
    File.write(target, "old")
    File.write(fresh, "new")
    @state["refresh_files"] = { target => fresh }
    invoke("self-update")
    assert_exit 0
    refute_includes @output, "restarting update"
    refute_includes mutations, ["install", "--HEAD", package("later")]
  end

  def test_reexec_failure_stops_before_other_packages
    prepare_self
    fresh = File.join(@dir, "broken-entrypoint")
    File.write(fresh, "#!/nonexistent-fixture-interpreter\n")
    @state["refresh_files"] = { File.join(@bin, "arcana") => fresh }
    invoke("update")
    assert_exit 1
    assert_includes @output, "cannot restart installed arcana"
    refute_includes mutations, ["install", "--HEAD", package("later")]
  end

  def test_legacy_manager_bootstrap_is_separate_from_head_policy
    prepare_self
    @manifest["formulae"][0] = formula("arcana")
    invoke("self-update")
    assert_exit 0
    assert_includes mutations, ["reinstall", package("arcana")]
    refute_includes mutations, ["upgrade", "--fetch-HEAD", package("arcana")]
    refute mutations.any? { |args| args.first == "uninstall" }
  end

  def test_prerequisite_failures_stop_before_package_commands
    [["--version"], ["update"], ["tap", TAP]].each do |failure|
      @manifest["formulae"] = [managed("tool")]
      @state["failures"] = [failure]
      FileUtils.rm_f(@env.fetch("FAKE_BREW_LOG"))
      invoke("update")
      assert_exit 1
      refute mutations.any? { |args| %w[install upgrade unlink link].include?(args.first) }
      refute_includes @output, "Update summary:"
    end
  end

  def test_reexec_guard_skips_completed_self_stage
    prepare_self
    @env["ARCANA_UPDATE_REEXECED"] = "1"
    invoke("update")
    assert_exit 0
    refute_includes mutations, ["upgrade", "--fetch-HEAD", package("arcana")]
    assert_includes mutations, ["install", "--HEAD", package("later")]
  end

  def test_legacy_manifest_ordinary_upgrades_and_optional_casks_keep_behavior
    @manifest["formulae"] = [formula("old"), formula("missing"), formula("old")]
    @manifest["casks"] = [{ "name" => "app" }]
    @manifest["optional"] = { "formulae" => [formula("third-party", package: "third-party")] }
    @state.merge!("formula" => ["old"], "cask" => ["app"], "outdated_formula" => ["old"], "outdated_cask" => ["app"])
    @state["failures"] = [["install", package("missing")], ["upgrade", package("old")]]
    invoke("update", "--include-optional")
    assert_exit 1
    assert_equal 1, mutations.count(["upgrade", package("old")])
    assert_includes mutations, ["install", "third-party"]
    assert_includes mutations, ["upgrade", "--cask", package("app")]
    assert_includes @output, "2 failed"
    refute mutations.any? { |args| args.first == "uninstall" }
  end

  def test_platform_and_optional_filters
    @manifest["formulae"] = [managed("linux", platforms: ["linuxbrew"]), managed("mac", platforms: ["darwin"])]
    @manifest["casks"] = [{ "name" => "app" }]
    @manifest["optional"] = { "formulae" => [managed("optional")] }
    @env["ARCANA_PLATFORM"] = "linux"
    invoke("update")
    assert_exit 0
    assert_includes mutations, ["install", "--HEAD", package("linux")]
    refute mutations.any? { |args| args.include?("--cask") || args.last == package("mac") || args.last == package("optional") }
  end

  def test_dry_run_plans_without_mutation_and_without_claiming_success
    @manifest["formulae"] = [managed("stable"), managed("head"), managed("missing")]
    @state["metadata"] = { "stable" => info("1.0"), "head" => info("HEAD-current") }
    invoke("update", "--dry-run")
    assert_exit 0
    assert_empty mutations
    assert_equal @state, @after
    assert_includes @output, "brew unlink #{package('stable')}"
    assert_includes @output, "brew upgrade --fetch-HEAD #{package('head')}"
    assert_includes @output, "0 succeeded, 0 failed, 4 planned steps"
  end

  def test_dry_run_without_brew_reports_unknown_state
    FileUtils.rm(File.join(@bin, "brew"))
    @manifest["formulae"] = [managed("arcana"), managed("tool")]
    invoke("update", "--dry-run")
    assert_exit 0
    assert_empty @calls
    assert_includes @output, "installed state unknown"
    refute_includes @output, "already installed"
  end

  def test_doctor_reports_head_and_stable_needing_migration
    @manifest["formulae"] = [managed("head"), managed("stable")]
    @state["metadata"] = { "head" => info("HEAD-current"), "stable" => info("1.0") }
    invoke("doctor")
    assert_exit 0
    assert_includes @output, "HEAD tracking"
    assert_includes @output, "stable needs migration"
    assert_empty mutations
  end

  def test_source_state_and_dev_payloads_are_not_touched
    paths = %w[.config/arcana/sources.json dev/tool/bin/tool .local/bin/tool]
    paths.each do |relative|
      path = File.join(@dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "sentinel #{relative}\n")
    end
    @manifest["formulae"] = [managed("tool")]
    @state["metadata"]["tool"] = info("1.0")
    invoke("update")
    assert_exit 0
    paths.each { |relative| assert_equal "sentinel #{relative}\n", File.read(File.join(@dir, relative)) }
  end
end
