# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "json"
require "timeout"

# These are simulated runtime-selection regressions, not Ruby 2.6 syntax tests.
# The runner must supply a private, disk-backed TMPDIR. No real brew is exposed.
class ArcanaLauncherTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "scripts", "arcana")

  RUBY_SHIM = <<~'RUBY'
    require "json"
    File.open(ENV.fetch("RUBY_LOG"), "a") { |file| file.puts JSON.generate(ARGV) }
    if ENV.fetch("PATH_RUBY") == "old"
      # An old interpreter must only parse the small version probe, never main.
      exit(ARGV.include?("-e") && ARGV.any? { |arg| arg.start_with?("--disable") } ? 1 : 91)
    end
    exec REAL_RUBY, *ARGV
  RUBY

  BREW_SHIM = <<~'RUBY'
    require "json"
    require "rbconfig"
    File.open(ENV.fetch("BREW_LOG"), "a") do |file|
      file.puts JSON.generate("args" => ARGV,
        "no_auto_update" => ENV["HOMEBREW_NO_AUTO_UPDATE"])
    end
    abort "FORBIDDEN brew command: #{ARGV.inspect}" unless
      ARGV[0, 3] == ["ruby", "--", "-e"] && ARGV.size == 4
    ARGV.shift(3)
    driver = ARGV.shift
    old = ENV["BREW_RUBY"] == "old"
    response = ENV["BREW_RESPONSE"]
    failed = ENV["BREW_QUERY_FAIL"] == "1"
    empty_path = ENV.fetch("EMPTY_PATH")
    prefix = ENV.fetch("FAKE_PREFIX")
    # Model Homebrew's globals and environment filtering, not just its PATH
    # rewriting. Keep fixture controls in locals, never in the child's ENV.
    Options = Class.new
    ENV.clear
    ENV["PATH"] = empty_path
    ENV["HOMEBREW_PREFIX"] = prefix
    if old
      Object.send(:remove_const, :RUBY_VERSION)
      RUBY_VERSION = "2.6.10"
    end
    RbConfig.define_singleton_method(:ruby) { response } unless response.nil?
    if failed
      puts REAL_RUBY
      exit 72
    end
    eval(driver, TOPLEVEL_BINDING, "fake-homebrew-driver", 1)
    exit 0
  RUBY

  # RUBYOPT is part of the caller environment that must survive the fallback.
  # A preload observes only main, not the PATH probe or fake Brew process, and
  # leaves the real launcher and CLI body completely unchanged.
  MAIN_OBSERVER = <<~'RUBY'
    if File.basename($PROGRAM_NAME) == "arcana"
      require "json"
      File.open(ENV.fetch("MAIN_LOG"), "a") do |file|
        file.puts JSON.generate("env" => ENV.to_h, "args" => ARGV,
          "program" => $PROGRAM_NAME, "options_defined" => Object.const_defined?(:Options),
          "gems_enabled" => Object.const_defined?(:Gem))
      end
    end
  RUBY

  def setup
    @dir = Dir.mktmpdir("arcana-launcher-", ENV.fetch("TMPDIR"))
    @bin = File.join(@dir, "fake path")
    @prefix = File.join(@dir, "brew prefix")
    @empty = File.join(@dir, "empty path")
    [@bin, File.join(@prefix, "bin"), @empty].each { |path| FileUtils.mkdir_p(path) }
    @env = {
      "PATH" => @bin, "HOME" => @dir, "TMPDIR" => @dir,
      "XDG_STATE_HOME" => File.join(@dir, "state"),
      "XDG_CONFIG_HOME" => File.join(@dir, "config"),
      "XDG_CACHE_HOME" => File.join(@dir, "cache"),
      "ARCANA_BIN_DIR" => File.join(@dir, "public bin"),
      "ARCANA_TOOLS_YAML" => File.join(@dir, "tools.yaml"),
      "ARCANA_PLATFORM" => "linux", "PATH_RUBY" => "modern",
      "FAKE_PREFIX" => @prefix, "EMPTY_PATH" => @empty,
      "RUBY_LOG" => File.join(@dir, "ruby.jsonl"),
      "BREW_LOG" => File.join(@dir, "brew.jsonl"),
      "MAIN_LOG" => File.join(@dir, "main.jsonl")
    }
    observer = File.join(@dir, "observe-main.rb")
    File.write(observer, MAIN_OBSERVER)
    @env["RUBYOPT"] = "-r#{observer}"
    File.write(@env.fetch("ARCANA_TOOLS_YAML"), <<~YAML)
      tap: fixture/arcana
      formulae:
        - name: alpha
        - name: beta
      casks: []
    YAML
    install_ruby
    install_brew
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
  end

  def executable(path, body)
    File.write(path, "#!#{RbConfig.ruby} --disable=gems\nREAL_RUBY = #{RbConfig.ruby.dump}\n#{body}")
    File.chmod(0o755, path)
  end

  def install_ruby
    executable(File.join(@bin, "ruby"), RUBY_SHIM)
  end

  def install_brew
    executable(File.join(@prefix, "bin", "brew"), BREW_SHIM)
    File.symlink(File.join(@prefix, "bin", "brew"), File.join(@bin, "brew"))
  end

  def calls(key)
    path = @env.fetch(key)
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  def capture(env, *command)
    Open3.popen2e(env, *command, chdir: @dir, unsetenv_others: true, pgroup: true) do |input, output, wait|
      input.close
      reader = Thread.new { output.read }
      begin
        Timeout.timeout(15) { [reader.value, wait.value] }
      ensure
        # Kill the owned process group even if a looping descendant outlives its
        # parent. Reap children before teardown removes their fixture directory.
        begin
          Process.kill("KILL", -wait.pid)
        rescue Errno::ESRCH
          nil
        end
        wait.value
        reader.join
      end
    end
  end

  def invoke(*args, script: SCRIPT)
    # PATH isolation cannot hide absolute fallbacks. Fail closed before spawning
    # if production adds one; never create or replace anything in real prefixes.
    header = File.read(script).split(/^#!ruby\s*$/, 2).first
    refute_match(%r{/(?:opt/homebrew|usr/local|home/linuxbrew/\.linuxbrew)}, header,
                 "absolute Brew fallback needs explicit isolation before these tests can run")
    @output, @status = capture(@env, "/bin/sh", script, *args)
  end

  def assert_success
    assert @status.success?, "exit #{@status.exitstatus}: #{@output}"
    refute_match(/already initialized constant|previous definition|FORBIDDEN|\.rb:\d+:in/, @output)
    refute_path_exists @env.fetch("XDG_STATE_HOME")
    refute_path_exists @env.fetch("XDG_CONFIG_HOME")
    refute_path_exists @env.fetch("ARCANA_BIN_DIR")
  end

  def assert_friendly_runtime_error
    refute @status.success?, @output
    refute_equal 91, @status.exitstatus, "old PATH Ruby attempted to execute main"
    assert_match(/ruby/i, @output)
    assert_match(/3\.1/, @output)
    refute_match(/FORBIDDEN|NoMethodError|NameError|LoadError|SyntaxError|\.rb:\d+:in|fake-homebrew-driver:\d+:in/, @output)
  end

  def assert_fallback(args, script: SCRIPT, exit_code: 0)
    invoke(*args, script: script)
    assert_equal exit_code, @status.exitstatus, @output
    assert_success if exit_code.zero?
    refute_match(/already initialized constant|previous definition|FORBIDDEN|\.rb:\d+:in/, @output)
    brew = calls("BREW_LOG")
    assert_equal 1, brew.size, brew.inspect
    assert_equal ["ruby", "--", "-e"], brew.first.fetch("args").first(3)
    assert_equal 4, brew.first.fetch("args").size, "Brew query must not receive main or its arguments"
    assert_equal "1", brew.first.fetch("no_auto_update")
    main = calls("MAIN_LOG")
    assert_equal 1, main.size, "main must run exactly once in the caller environment"
    assert_equal args, main.first.fetch("args")
    assert_equal script, main.first.fetch("program")
    refute main.first.fetch("options_defined"), "main inherited Homebrew's Options global"
    refute main.first.fetch("gems_enabled"), "main was not launched with gems disabled"
    original = main.first.fetch("env")
    @env.each do |key, value|
      if value.nil?
        refute original.key?(key), "#{key} must remain unset"
      else
        assert_equal value, original[key], "caller environment changed: #{key}"
      end
    end
    unless @env.key?("HOMEBREW_NO_AUTO_UPDATE")
      refute original.key?("HOMEBREW_NO_AUTO_UPDATE"), "query-only setting leaked into main"
    end
    # Exercise the real updater's PATH-based discovery without any brew calls.
    output, status = capture(@env.merge("PATH" => original.fetch("PATH")),
      RbConfig.ruby, "--disable=gems", "-r", File.join(ROOT, "scripts", "arcana-update.rb"),
      "-e", "puts ArcanaUpdate::Backend.new.brew")
    assert status.success?, output
    assert_equal File.join(@bin, "brew"), output.strip
  end

  def test_modern_path_ruby_probes_then_execs_without_brew
    invoke("list", "--include-optional", "--no-casks")
    assert_success
    assert_includes @output, "alpha"
    assert_empty calls("BREW_LOG")
    ruby = calls("RUBY_LOG")
    assert_equal 2, ruby.size, ruby.inspect
    assert_includes ruby.first, "-e"
    assert ruby.first.any? { |arg| arg.start_with?("--disable") }, ruby.inspect
    assert_equal ["--disable=gems", "-x", SCRIPT, "list", "--include-optional", "--no-casks"], ruby.last
  end

  def test_modern_path_preserves_spaces_and_shell_metacharacters
    arguments = ["list", "space separated", "$(touch sentinel)", "; echo unsafe", "*", ""]
    invoke(*arguments)
    assert_equal 2, @status.exitstatus, @output
    assert_equal ["--disable=gems", "-x", SCRIPT, *arguments], calls("RUBY_LOG").last
    assert_empty calls("BREW_LOG")
    refute_path_exists File.join(@dir, "sentinel")
  end

  def test_old_path_ruby_uses_clean_homebrew_runtime
    @env["PATH_RUBY"] = "old"
    assert_fallback(["list", "--include-optional", "--no-casks"])
    assert_includes @output, "alpha"
    assert_equal 1, calls("RUBY_LOG").size, "old Ruby must only run the probe"
  end

  def test_missing_path_ruby_uses_homebrew_runtime
    File.unlink(File.join(@bin, "ruby"))
    assert_fallback(["list", "--no-casks"])
    assert_empty calls("RUBY_LOG")
  end

  def test_fallback_preserves_custom_manifest_roots_and_original_path
    @env["PATH_RUBY"] = "old"
    manifest = File.join(@dir, "custom manifest with spaces.yaml")
    File.write(manifest, "tap: caller/manifest\nformulae:\n  - name: caller-only-tool\ncasks: []\n")
    @env["ARCANA_TOOLS_YAML"] = manifest
    @env["ARCANA_BIN_DIR"] = File.join(@dir, "custom launcher root")
    @env["XDG_STATE_HOME"] = File.join(@dir, "custom state root")
    @env["XDG_CONFIG_HOME"] = File.join(@dir, "custom config root")
    @env["XDG_CACHE_HOME"] = File.join(@dir, "custom cache root")
    @env["PATH"] = [@bin, @empty].join(File::PATH_SEPARATOR)
    assert_fallback(["list", "--no-casks"])
    assert_includes @output, "Tap: caller/manifest"
    assert_includes @output, "caller-only-tool"
  end

  def test_fallback_preserves_unset_empty_and_multiline_environment_values
    @env["PATH_RUBY"] = "old"
    @env["CALLER_UNSET"] = nil
    @env["CALLER_EMPTY"] = ""
    @env["CALLER_VALUE"] = "first line\nsecond line 'quoted' $literal; *\n\n"
    @env["ARCANA_CALLER_EMPTY"] = ""
    @env["ARCANA_CALLER_UNSET"] = nil
    @env["ARCANA_CALLER_VALUE"] = "arcana\nvalue\n"
    @env["HOMEBREW_NO_AUTO_UPDATE"] = ""
    @env["HOMEBREW_PREFIX"] = File.join(@dir, "caller prefix")
    @env["RUBYLIB"] = ""
    @env["ENV"] = "caller shell value\nnot a file"
    assert_fallback(["source", "status"])
  end

  def test_fallback_reads_invalid_state_at_the_callers_configured_location
    @env["PATH_RUBY"] = "old"
    @env["XDG_STATE_HOME"] = File.join(@dir, "caller state with spaces")
    state = File.join(@env.fetch("XDG_STATE_HOME"), "arcana", "sources.json")
    FileUtils.mkdir_p(File.dirname(state))
    File.write(state, "{invalid caller state\n")
    before = File.binread(state)
    assert_fallback(["source", "status"], exit_code: 1)
    assert_match(/invalid source state JSON/i, @output)
    assert_equal before, File.binread(state), "read-only status mutated caller state"
    refute_path_exists @env.fetch("ARCANA_BIN_DIR")
    refute_path_exists @env.fetch("XDG_CONFIG_HOME")
  end

  def test_fallback_preserves_metacharacters_empty_arguments_and_main_exit_status
    @env["PATH_RUBY"] = "old"
    arguments = ["list", "space separated", "$(touch sentinel)", "; echo unsafe", "*", "", "line\nbreak"]
    assert_fallback(arguments, exit_code: 2)
    refute_path_exists File.join(@dir, "sentinel")
  end

  def test_unusable_homebrew_runtime_paths_fail_before_main
    @env["PATH_RUBY"] = "old"
    nonexecutable = File.join(@dir, "nonexecutable ruby")
    File.write(nonexecutable, "not executable\n")
    File.chmod(0o600, nonexecutable)
    ["", "relative/ruby", File.join(@dir, "missing ruby"), nonexecutable,
     "#{RbConfig.ruby}\n#{RbConfig.ruby}"].each do |response|
      @env["BREW_RESPONSE"] = response
      FileUtils.rm_f(@env.fetch("BREW_LOG"))
      invoke("source", "status")
      assert_friendly_runtime_error
      assert_equal 1, calls("BREW_LOG").size, response.inspect
      assert_empty calls("MAIN_LOG"), "main ran with an unusable query result: #{response.inspect}"
    end
  end

  def test_failed_homebrew_query_is_not_accepted_even_with_a_valid_path_on_stdout
    @env["PATH_RUBY"] = "old"
    @env["BREW_QUERY_FAIL"] = "1"
    invoke("source", "status")
    assert_friendly_runtime_error
    assert_equal 1, calls("BREW_LOG").size
    assert_empty calls("MAIN_LOG")
  end

  def test_homebrew_runtime_below_minimum_fails_clearly
    @env["PATH_RUBY"] = "old"
    @env["BREW_RUBY"] = "old"
    invoke("source", "status")
    assert_friendly_runtime_error
    assert_equal 1, calls("BREW_LOG").size
    assert_empty calls("MAIN_LOG")
  end

  def test_old_ruby_without_brew_fails_clearly
    @env["PATH_RUBY"] = "old"
    File.unlink(File.join(@bin, "brew"))
    invoke("list")
    assert_friendly_runtime_error
    assert_empty calls("BREW_LOG")
  end

  def test_missing_ruby_and_brew_fails_clearly
    File.unlink(File.join(@bin, "ruby"))
    File.unlink(File.join(@bin, "brew"))
    invoke("list")
    assert_friendly_runtime_error
    assert_empty calls("BREW_LOG")
  end

  def test_offline_subcommand_help_preserves_commands_and_flags
    [["source", "--help"], ["source", "status", "-h"], ["source", "doctor", "--help"],
     ["doctor", "--watch", "--help"], ["check", "-h"], ["export", "--help"]].each do |args|
      invoke(*args)
      assert_success
      assert_match(/Usage: arcana/, @output)
      assert_equal ["--disable=gems", "-x", SCRIPT, *args], calls("RUBY_LOG").last
    end
    assert_empty calls("BREW_LOG")
  end

  def test_source_status_and_doctor_never_query_brew_with_modern_ruby
    %w[status doctor].each do |command|
      invoke("source", command)
      assert_success
    end
    assert_empty calls("BREW_LOG")
  end

  def test_installed_layout_and_public_symlink_do_not_loop_in_fallback
    @env["PATH_RUBY"] = "old"
    keg = File.join(@dir, "Cellar", "arcana", "HEAD-fixture")
    bin = File.join(keg, "bin")
    share = File.join(keg, "share", "arcana")
    public_bin = File.join(@dir, "public prefix", "bin")
    [bin, share, public_bin].each { |path| FileUtils.mkdir_p(path) }
    FileUtils.cp(SCRIPT, File.join(bin, "arcana"))
    Dir.glob(File.join(ROOT, "scripts", "arcana-*.rb")).each { |path| FileUtils.cp(path, share) }
    FileUtils.cp(@env.fetch("ARCANA_TOOLS_YAML"), share)
    entrypoint = File.join(public_bin, "arcana")
    File.symlink(File.join(bin, "arcana"), entrypoint)
    @env.delete("ARCANA_TOOLS_YAML")
    assert_fallback(["check", "--help"], script: entrypoint)
    assert_match(/Usage: arcana check/, @output)
    assert_equal 1, calls("RUBY_LOG").size
  end

  def test_direct_ruby_x_old_version_guard_runs_before_requires_or_mutations
    preload = File.join(@dir, "simulate-old-ruby.rb")
    File.write(preload, <<~'RUBY')
      Object.send(:remove_const, :RUBY_VERSION)
      RUBY_VERSION = "2.6.10"
      module Kernel
        def require(name)
          File.write(ENV.fetch("REQUIRE_LOG"), name)
          abort "FORBIDDEN require before version guard: #{name}"
        end
      end
    RUBY
    log = File.join(@dir, "required-before-guard")
    @output, @status = capture(@env.merge("REQUIRE_LOG" => log, "RUBYOPT" => nil),
      RbConfig.ruby, "--disable=gems", "-r", preload, "-x", SCRIPT, "source", "status")
    assert_friendly_runtime_error
    refute_path_exists log
    assert_empty calls("BREW_LOG")
    refute_path_exists @env.fetch("XDG_STATE_HOME")
    refute_path_exists @env.fetch("XDG_CONFIG_HOME")
  end
end
