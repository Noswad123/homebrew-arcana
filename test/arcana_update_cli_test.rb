# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "json"
require "yaml"
require "digest"

class ArcanaUpdateCliTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "scripts", "arcana")
  CANONICAL = "noswad123/arcana"
  LEGACY = "noswad123/jamal-arcana"
  MODULES = %w[arcana-update.rb arcana-brew-helper.rb arcana-source.rb arcana-dispatch.rb
               arcana-watch.rb arcana-collect.rb arcana-collect-state.rb arcana-collect-adapters.rb
               arcana-archive.rb arcana-archive-destination.rb arcana-export.rb].freeze

  # Implements the wire protocol, not the helper's Homebrew-private Ruby APIs.
  # Every invocation is logged before dispatch; mutations and unknown calls abort.
  FAKE_BREW = <<~'RUBY'
    require "json"
    fixture = JSON.parse(File.read(ENV.fetch("FAKE_BREW_FIXTURE")))
    request = ARGV.first == "ruby" ? JSON.parse(STDIN.read) : nil
    File.open(ENV.fetch("FAKE_BREW_LOG"), "a") do |file|
      file.puts JSON.generate("args" => ARGV, "request" => request,
        "env" => ENV.to_h.select { |key, _| key.start_with?("HOMEBREW_NO_") })
    end
    case ARGV
    when ["--version"]
      puts "Homebrew fixture"
    when ["list", "--formula", "-1"]
      puts fixture.fetch("inventory").fetch("kegs").select { |_, state| !state.fetch("versions").empty? }.keys
    when ["outdated", "--formula", "--json=v2"]
      puts JSON.generate("formulae" => [])
    when ["outdated", "--formula"]
      puts ""
    else
      if ARGV.size == 3 && ARGV[0, 2] == ["ruby", "--"] &&
         ARGV.last.start_with?("/") && File.file?(ARGV.last) &&
         request.is_a?(Hash) && request["protocol"] == 1 && request["operation"] == "inventory"
        inventory = fixture.fetch("inventory")
        names = request.fetch("names")
        abort "unexpected inventory names" unless names.is_a?(Array) && (names - inventory.fetch("kegs").keys).empty?
        puts JSON.generate(inventory.merge("kegs" => inventory.fetch("kegs").slice(*names)))
      elsif ARGV.size == 4 && ARGV[0, 3] == ["info", "--json=v2", "--formula"]
        name = File.basename(ARGV.last, ".rb")
        puts JSON.generate("formulae" => [fixture.fetch("metadata").fetch(name)])
      elsif ARGV.size == 3 && ARGV[0, 2] == ["list", "--formula"]
        exit(fixture.fetch("inventory").fetch("kegs").fetch(ARGV.last).fetch("versions").empty? ? 1 : 0)
      else
        abort "FORBIDDEN mutation or unexpected brew call: #{ARGV.inspect}; #{request.inspect}"
      end
    end
  RUBY

  def setup
    # The runner supplies a unique disk-backed TMPDIR; each test owns its child.
    @dir = Dir.mktmpdir("arcana-update-cli-", ENV.fetch("TMPDIR"))
    @bin = File.join(@dir, "fake-bin")
    FileUtils.mkdir_p(@bin)
    File.symlink(RbConfig.ruby, File.join(@bin, "ruby"))
    uname = %w[/usr/bin/uname /bin/uname].find { |path| File.executable?(path) }
    File.symlink(uname, File.join(@bin, "uname")) if uname
    File.write(File.join(@bin, "brew"), "#!#{RbConfig.ruby} --disable=gems\n#{FAKE_BREW}")
    File.chmod(0o755, File.join(@bin, "brew"))
    @guard = File.join(@dir, "network-guard.rb")
    @network_log = File.join(@dir, "network.log")
    File.write(@guard, <<~'RUBY')
      require "net/http"
      Net::HTTP.singleton_class.prepend(Module.new do
        def new(*)
          File.write(ENV.fetch("NETWORK_TRAP_LOG"), "forbidden network operation")
          raise "network is forbidden in CLI tests"
        end
      end)
    RUBY
    FileUtils.cp_r(File.join(ROOT, "Formula"), File.join(@dir, "Formula"))
    @manifest = { "tap" => "Noswad123/arcana", "formulae" => %w[arcana tool].map do |name|
      { "name" => name, "update_channel" => "head" }
    end, "casks" => [] }
    @env = {
      "PATH" => @bin, "HOME" => @dir, "TMPDIR" => @dir,
      "XDG_STATE_HOME" => File.join(@dir, "state"),
      "XDG_CONFIG_HOME" => File.join(@dir, "config"),
      "XDG_CACHE_HOME" => File.join(@dir, "cache"),
      "ARCANA_PLATFORM" => "linux", "ARCANA_TOOLS_YAML" => File.join(@dir, "tools.yaml"),
      "ARCANA_UPDATE_REEXECED" => nil, "ARCANA_UPDATE_HANDOFF_TOKEN" => nil,
      "RUBYOPT" => nil, "RUBYLIB" => nil,
      "FAKE_BREW_FIXTURE" => File.join(@dir, "fixture.json"),
      "FAKE_BREW_LOG" => File.join(@dir, "brew.jsonl")
    }
    @env["NETWORK_TRAP_LOG"] = @network_log
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
  end

  def write_fixture(stable: "tool")
    prefix = File.join(@dir, "prefix")
    cellar = File.join(prefix, "Cellar")
    repository = File.join(@dir, "repository")
    taps = [CANONICAL, LEGACY].to_h do |name|
      user, repo = name.split("/")
      [name, { "installed" => false, "path" => File.join(repository, "Library/Taps", user, "homebrew-#{repo}") }]
    end
    receipts = []
    metadata = {}
    formulae = @manifest.fetch("formulae").reject { |item| item["platforms"] && !item["platforms"].include?("linux") }
    kegs = formulae.to_h do |item|
      name = item.fetch("name")
      versions = name == stable ? ["1.0"] : (name == "arcana" ? ["HEAD-manager"] : [])
      records = versions.map do |version|
        source = { "tap" => CANONICAL, "path" => File.join(taps.fetch(CANONICAL).fetch("path"), "Formula", "#{name}.rb"),
                   "spec" => version.start_with?("HEAD-") ? "head" : "stable" }
        bytes = JSON.generate("source" => source, "built_as_bottle" => false)
        { "id" => "formula/#{name}/#{version}", "kind" => "formula", "name" => name, "version" => version,
          "metadata" => nil, "tap" => source.fetch("tap"), "source_path" => source.fetch("path"),
          "bytes" => bytes, "sha256" => Digest::SHA256.hexdigest(bytes) }
      end
      receipts.concat(records)
      linked = versions.first
      opt_links = linked ? %w[opt var/homebrew/linked].to_h do |relative|
        [File.join(prefix, relative, name), File.join(cellar, name, linked)]
      end : {}
      state = { "versions" => versions, "linked" => linked, "opt" => linked,
                "receipts" => records.to_h { |record| [record.fetch("version"), record.fetch("sha256")] },
                "links" => {}, "link_state" => {}, "opt_links" => opt_links }
      state["fingerprint"] = Digest::SHA256.hexdigest(JSON.generate(state))
      metadata[name] = { "name" => name, "tap" => CANONICAL,
                         "installed" => versions.map { |version| { "version" => version } },
                         "linked_keg" => linked, "versions" => { "head" => "HEAD" },
                         "urls" => { "head" => { "url" => "https://example.invalid/#{name}.git", "branch" => "main" } },
                         "dependencies" => [], "build_dependencies" => [], "requirements" => [] }
      [name, state]
    end
    @fixture = { "inventory" => { "protocol" => 1, "prefix" => prefix, "cellar" => cellar,
      "repository" => repository, "brew_version" => "fixture-4.0", "taps" => taps,
      "receipts" => receipts, "kegs" => kegs, "blockers" => [],
      "capabilities" => { "receipt_api" => true, "exact_links" => true } }, "metadata" => metadata }
    File.write(@env.fetch("FAKE_BREW_FIXTURE"), JSON.generate(@fixture))
  end

  def invoke(*args, script: SCRIPT)
    File.write(@env.fetch("ARCANA_TOOLS_YAML"), YAML.dump(@manifest)) if @env["ARCANA_TOOLS_YAML"]
    write_fixture unless @fixture
    FileUtils.rm_f(@env.fetch("FAKE_BREW_LOG"))
    before = File.binread(@env.fetch("FAKE_BREW_FIXTURE"))
    @output, @status = Open3.capture2e(@env, RbConfig.ruby, "--disable=gems", "-r", @guard, "-x", script, *args,
                                     chdir: @dir, unsetenv_others: true, stdin_data: "")
    @calls = File.exist?(@env.fetch("FAKE_BREW_LOG")) ? File.readlines(@env.fetch("FAKE_BREW_LOG")).map { |line| JSON.parse(line) } : []
    assert_equal before, File.binread(@env.fetch("FAKE_BREW_FIXTURE")), "fixture was mutated"
    refute_path_exists @network_log, "CLI attempted network access"
  end

  def assert_exit(code)
    assert_equal code, @status.exitstatus, @output
    refute_match(/Traceback|\.rb:\d+:in|\(LoadError\)|\(OptionParser::/, @output)
  end

  def assert_read_only
    @calls.each do |call|
      args = call.fetch("args")
      if args.first == "ruby"
        assert_equal "inventory", call.fetch("request").fetch("operation"), call.inspect
      else
        assert_includes %w[info list outdated --version], args.first, call.inspect
      end
    end
    refute_includes @output, "FORBIDDEN"
    refute_path_exists @env.fetch("XDG_STATE_HOME")
    refute_path_exists @env.fetch("XDG_CONFIG_HOME")
    refute_path_exists @fixture.fetch("inventory").fetch("prefix")
    refute_path_exists @fixture.fetch("inventory").fetch("repository")
  end

  def assert_guided_plan(helper: File.join(ROOT, "scripts", "arcana-brew-helper.rb"))
    assert_includes @output, "Arcana update plan (global read-only preflight passed)"
    helpers = @calls.select { |call| call.fetch("args").first == "ruby" }
    assert_operator helpers.size, :>=, 2
    helpers.each do |call|
      assert_equal ["ruby", "--", helper], call.fetch("args")
      assert_equal({ "protocol" => 1, "operation" => "inventory", "names" => @fixture.fetch("inventory").fetch("kegs").keys }, call.fetch("request"))
      %w[HOMEBREW_NO_AUTO_UPDATE HOMEBREW_NO_INSTALL_CLEANUP HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK HOMEBREW_NO_ANALYTICS].each do |key|
        assert_equal "1", call.fetch("env")[key]
      end
    end
    assert_read_only
  end

  def test_canonical_dry_run_uses_global_helper_and_displays_repairs_without_writes
    # An absent canonical tap makes metadata resolution use the bundled Formula/.
    @manifest["formulae"].last["name"] = "coven"
    write_fixture(stable: "coven")
    invoke("update", "--dry-run")
    assert_exit 0
    assert_guided_plan
    assert_includes @output, "#{CANONICAL}/arcana: head -> refresh HEAD"
    assert_includes @output, "#{CANONICAL}/coven: stable -> install HEAD [REPAIR: explicit approval required]"
    assert_includes @output, "Retain versions: 1.0; original linked: 1.0"
    assert_includes @calls.map { |call| call.fetch("args") }, ["info", "--json=v2", "--formula", File.join(@dir, "Formula", "coven.rb")]
  end

  def test_noninteractive_stable_repair_requires_both_flags_before_any_writes
    @manifest["formulae"].last["name"] = "coven"
    write_fixture(stable: "coven")
    [[], ["--yes"], ["--repair"]].each do |flags|
      invoke("update", *flags)
      assert_exit 1
      assert_guided_plan
      assert_includes @output, "noninteractive repairs require BOTH --repair and --yes"
    end
  end

  def test_authorized_repair_dry_run_is_still_read_only
    @manifest["formulae"].last["name"] = "coven"
    write_fixture(stable: "coven")
    invoke("update", "--repair", "--yes", "--dry-run")
    assert_exit 0
    assert_guided_plan
    refute_includes @output, "Arcana update complete"
  end

  def test_update_help_describes_guided_flags_without_querying_brew
    File.unlink(File.join(@bin, "brew"))
    invoke("update", "--help")
    assert_exit 0
    assert_match(/--repair\s+Authorize/, @output)
    assert_match(/--yes\s+Approve repairs noninteractively \(also requires --repair\)/, @output)
    assert_match(/--resume\s+Verify and resume/, @output)
    assert_includes @output, "unattended repairs require both --repair and --yes"
    assert_empty @calls
    assert_read_only
  end

  def test_parser_rejects_trailing_arguments_and_guided_flags_on_read_only_commands
    %w[update list doctor].each do |command|
      invoke(command, "unexpected")
      assert_exit 2
      assert_includes @output, "unexpected arguments: unexpected"
      assert_empty @calls
      assert_read_only
    end
    %w[list doctor].product(%w[--repair --yes --resume]).each do |command, flag|
      invoke(command, flag)
      assert_exit 2
      assert_includes @output, "repair/approval/resume options require install, update or self-update"
      assert_empty @calls
      assert_read_only
    end
  end

  def test_unknown_flag_is_a_usage_error_without_traceback
    invoke("update", "--not-an-arcana-option")
    assert_exit 2
    assert_includes @output, "invalid option: --not-an-arcana-option"
    assert_empty @calls
    assert_read_only
  end

  def test_custom_manifest_explicitly_rejects_guided_flags_but_keeps_legacy_dry_run
    @manifest["tap"] = "fixture/tools"
    @manifest["formulae"] = [{ "name" => "tool", "update_channel" => "head" }]
    %w[install update self-update].product(%w[--repair --yes --resume]).each do |command, flag|
      invoke(command, flag)
      assert_exit 1
      assert_includes @output, "Guided repair is only supported for the canonical Noswad123/arcana manifest"
      assert_empty @calls
      assert_read_only
    end
    invoke("update", "--dry-run")
    assert_exit 0
    assert_includes @output, "$ brew update"
    assert_includes @output, "$ brew unlink fixture/tools/tool"
    assert_includes @output, "$ brew install --HEAD fixture/tools/tool"
    assert_includes @output, "Update summary: 0 succeeded, 0 failed, 2 planned steps."
    refute @calls.any? { |call| call.fetch("args").first == "ruby" }
    assert_read_only
  end

  def test_canonical_dry_run_without_brew_fails_clearly_instead_of_legacy_unknown_state
    File.unlink(File.join(@bin, "brew"))
    invoke("update", "--dry-run")
    assert_exit 1
    assert_includes @output, "arcana update: brew executable not found on PATH"
    refute_includes @output, "installed state unknown"
    assert_empty @calls
    assert_read_only
  end

  def install_package
    destination = File.join(@dir, "Cellar", "arcana", "HEAD-packaged")
    bin = File.join(destination, "bin")
    share = File.join(destination, "share", "arcana")
    # Execute the actual formula's install recipe, with only its path DSL replaced.
    paths = [bin, share].map do |directory|
      FileUtils.mkdir_p(directory)
      Object.new.tap do |path|
        path.define_singleton_method(:install) do |*sources|
          sources.each { |source| FileUtils.cp_r(File.join(ROOT, source), directory) }
        end
      end
    end
    formula = Class.new
    %i[desc homepage url version license head on_linux test].each do |method|
      formula.define_singleton_method(method) { |*_, &block| }
    end
    formula.define_method(:bin) { paths.first }
    formula.define_method(:pkgshare) { paths.last }
    sandbox = Module.new
    sandbox.const_set(:Formula, formula)
    sandbox.module_eval(File.read(File.join(ROOT, "Formula", "arcana.rb")), File.join(ROOT, "Formula", "arcana.rb"))
    sandbox.const_get(:Arcana).new.install
    [File.join(bin, "arcana"), share]
  end

  def test_installed_layout_and_public_symlink_resolve_packaged_modules_and_helper
    entrypoint, share = install_package
    MODULES.each do |name|
      assert_equal File.binread(File.join(ROOT, "scripts", name)), File.binread(File.join(share, name))
    end
    %w[tools.yaml Formula/arcana.rb Casks/mind-weaver.rb].each do |relative|
      assert_path_exists File.join(share, relative)
    end
    @manifest = YAML.safe_load(File.read(File.join(share, "tools.yaml")))
    relationships = @manifest.fetch("watch").fetch("relationships")
    refute_empty relationships
    # Exercise disabled/offline dispatch without changing the shipped registry's
    # enabled relationships or ever pointing archives at the caller's notes.
    relationships.each { |item| item["enabled"] = false }
    File.write(File.join(share, "tools.yaml"), YAML.dump(@manifest))
    @env["NOTES_DIR"] = File.join(@dir, "fixture-notes")
    write_fixture(stable: "coven")
    @env["ARCANA_TOOLS_YAML"] = nil
    public_bin = File.join(@dir, "public", "bin")
    FileUtils.mkdir_p(public_bin)
    public_entrypoint = File.join(public_bin, "arcana")
    File.symlink(entrypoint, public_entrypoint)

    [entrypoint, public_entrypoint].each do |script|
      invoke("update", "--dry-run", script: script)
      assert_exit 0
      assert_guided_plan(helper: File.join(share, "arcana-brew-helper.rb"))
      info_calls = @calls.map { |call| call.fetch("args") }.select { |args| args.first == "info" }
      assert_operator info_calls.size, :>, 1
      info_calls.each do |args|
        assert args.last.start_with?(File.join(share, "Formula") + "/"), args.inspect
        refute_includes args.last, ROOT
      end

      invoke("doctor", "--watch", "--format", "json", script: script)
      assert_exit 0
      watch = JSON.parse(@output)
      assert_equal relationships.size, watch.fetch("relationships").size
      watch.fetch("relationships").each { |item| assert_equal false, item.fetch("enabled") }
      assert_empty @calls
      assert_read_only

      invoke("check", "--all", "--format", "json", script: script)
      assert_exit 0
      result = JSON.parse(@output)
      assert_equal "disabled", result.fetch("status")
      assert_empty result.fetch("sources")
      result.fetch("apps").each_value { |item| assert_equal "disabled", item.fetch("status") }
      assert_empty @calls
      assert_read_only
      refute_path_exists @env.fetch("NOTES_DIR")
    end

    # Source help must load source + dispatch without depending on updater/brew.
    File.unlink(File.join(@bin, "brew"))
    File.unlink(File.join(share, "arcana-update.rb"))
    [SCRIPT, entrypoint, public_entrypoint].each do |script|
      invoke("source", "--help", script: script)
      assert_exit 0
      assert_includes @output, "Usage: arcana source <command>"
      assert_empty @calls
      assert_read_only
    end
  end
end
