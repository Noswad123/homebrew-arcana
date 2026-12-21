# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require "timeout"
require "yaml"
require_relative "support/method_stub"
require_relative "../scripts/arcana-collect"
require_relative "../scripts/arcana-export"

class ArcanaExportTest < Minitest::Test
  include ArcanaTestMethodStub

  ROOT = File.expand_path("..", __dir__)
  SCRIPTS = File.join(ROOT, "scripts")
  DAY = 86_400

  class CollectorFakeAdapters
    attr_reader :calls
    attr_accessor :entries, :failures

    def initialize
      @calls, @entries, @failures = [], {}, {}
    end

    def collect(project, retain_from:, known_ids:, cached_pages:)
      @calls << [project["id"], retain_from, known_ids, cached_pages]
      raise ArcanaCollect::Error, @failures[project["id"]] if @failures.key?(project["id"])

      { "entries" => ArcanaCollect::Store.copy(@entries.fetch(project["id"], [])),
        "pages" => {}, "notes" => [ArcanaCollect::Adapters::GITHUB_NOTE] }
    end
  end

  def setup
    @previous_archive_override = ENV.delete("ARCANA_CHANGELOG_DIR")
    # The runner supplies a disk-backed TMPDIR; never fall back to the OS temp root.
    @tmp = Dir.mktmpdir("arcana-export-", ENV.fetch("TMPDIR"))
    @state_home = File.join(@tmp, "state")
    @path = File.join(@state_home, "arcana", "updates", "state.json")
    @archive = File.join(File.dirname(@path), "changelogs")
    @store = ArcanaCollect::Store.new(@path, lock_timeout: 0.1)
    @now = Time.utc(2026, 6, 1, 12)
    @adapters = CollectorFakeAdapters.new
    @data = {
      "formulae" => [{ "name" => "alpha", "command" => "alpha-command",
                       "sources" => { "aliases" => ["alpha-alias"] } }, { "name" => "beta" }],
      "watch" => {
        "version" => 1,
        "projects" => [{ "id" => "github", "adapter" => "github-releases", "url" => "https://github.com/owner/repo" }],
        "relationships" => [relationship("alpha-github", "alpha", "github")]
      }
    }
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  ensure
    @previous_archive_override.nil? ? ENV.delete("ARCANA_CHANGELOG_DIR") : ENV["ARCANA_CHANGELOG_DIR"] = @previous_archive_override
  end

  def relationship(id, app, source, enabled = true)
    { "id" => id, "app" => app, "source" => source, "type" => "upstream",
      "rationale" => "private relationship rationale", "enabled" => enabled }
  end

  def registry
    ArcanaWatch.registry(@data)
  end

  def stamp(time = @now)
    time.utc.iso8601(6)
  end

  def entry(id = "1", extra = {})
    { "external_id" => id, "url" => "https://github.com/owner/repo/releases/tag/v#{id}",
      "title" => "Release #{id}", "body" => "Source facts #{id}", "version" => "v#{id}",
      "published_at" => stamp(@now - DAY), "updated_at" => stamp(@now - DAY),
      "platform" => nil, "prerelease" => false }.merge(extra)
  end

  def check(apps: ["alpha"], archiver: nil, since: nil)
    ArcanaCollect::Collector.new(registry: registry, store: @store, adapters: @adapters,
                                 clock: -> { @now }, archiver: archiver).check(apps: apps, since: since)
  end

  def exporter
    ArcanaArchive::Exporter.new(registry: registry, store: @store)
  end

  def seed(apps: ["alpha"], since: nil)
    @adapters.entries["github"] = [entry]
    result = check(apps: apps, since: since)
    assert_equal "success", result["status"]
    assert_equal "success", result.fetch("archive")["status"]
    result
  end

  def persist(state)
    @store.locked { @store.write(state) }
  end

  def daily(app = "alpha", day = "2026-06-01")
    File.join(@archive, app, "#{day}.md")
  end

  def file_snapshot(path)
    stat = File.lstat(path)
    [File.binread(path), stat.mode, stat.ino, stat.mtime]
  end

  def filesystem_snapshot
    Dir.glob(File.join(@tmp, "**", "*"), File::FNM_DOTMATCH).sort.each_with_object({}) do |path, result|
      next if %w[. ..].include?(File.basename(path))
      stat = File.lstat(path)
      result[path] = [stat.ftype, stat.mode, stat.ino, stat.mtime,
                      stat.symlink? ? File.readlink(path) : (File.binread(path) if stat.file?)]
    end
  end

  def test_check_automatically_archives_cumulative_same_day_and_next_day_revisions
    first = seed
    assert_equal [1, 0], first["archive"].values_at("written", "unchanged")
    assert_equal daily, first["archive"]["files"].first["path"]
    @now += 3600
    @adapters.entries["github"] = [entry("1", "body" => "Corrected source facts"), entry("2")]
    result = check
    assert_equal [1, 0], result["archive"].values_at("written", "unchanged")
    text = File.binread(daily)
    assert_equal 3, text.scan("## Source Observation").length
    ["Source facts 1", "Corrected source facts", "Source facts 2"].each { |body| assert_includes text, body }
    old = Time.at(1_000_000_000)
    File.utime(old, old, daily)
    previous = file_snapshot(daily)
    @now += DAY
    result = check
    assert_equal [0, 1], result["archive"].values_at("written", "unchanged")
    assert_equal previous, file_snapshot(daily)
    refute File.exist?(daily("alpha", "2026-06-02"))
    @adapters.entries["github"][0]["body"] = "Next day source revision"
    result = check
    assert_equal [1, 1], result["archive"].values_at("written", "unchanged")
    assert_equal previous, file_snapshot(daily)
    assert_includes File.binread(daily("alpha", "2026-06-02")), "Next day source revision"
    assert_equal 1, File.binread(daily("alpha", "2026-06-02")).scan("## Source Observation").length
    assert_equal 3, @store.read["observations"]["github:1"]["revisions"].length
    assert_equal 0o600, File.stat(daily).mode & 0o777
    assert_equal 0o700, File.stat(@archive).mode & 0o777
    assert_equal %w[changelogs state.json write.lock], Dir.children(File.dirname(@path)).sort
  end

  def test_partial_source_failure_archives_successful_facts_and_preserves_checkpoints
    @data["watch"]["projects"] << { "id" => "other", "adapter" => "github-releases", "url" => "https://github.com/owner/other" }
    @data["watch"]["relationships"] << relationship("alpha-other", "alpha", "other")
    seed
    before = @store.read
    @now += DAY
    @adapters.entries["github"] = [entry("2")]
    @adapters.failures["other"] = "transport https://secret:credential@example.invalid"
    result = check
    assert_equal "partial", result["status"]
    assert_equal "partial", result["apps"]["alpha"]["status"]
    assert_equal "success", result["sources"]["github"]["status"]
    assert_equal "failed", result["sources"]["other"]["status"]
    assert_equal "success", result["archive"]["status"]
    assert_includes File.binread(daily("alpha", "2026-06-02")), "Source facts 2"
    state = @store.read
    assert_equal before["sources"]["other"]["successful_at"], state["sources"]["other"]["successful_at"]
    assert_equal before["sources"]["other"]["intervals"], state["sources"]["other"]["intervals"]
    assert_equal before["apps"]["alpha"]["successful_at"], state["apps"]["alpha"]["successful_at"]
    assert_equal stamp, state["sources"]["github"]["successful_at"]
    assert_equal %w[github:1 github:2], state["observations"].keys.sort
    refute_includes JSON.generate(result) + File.binread(@path), "credential"
  end

  def test_archive_failure_is_after_final_commit_and_retry_needs_no_collection
    seed
    @now += DAY
    @adapters.entries["github"][0]["body"] = "Evidence committed before archive failure"
    archiver = exporter
    committed = nil
    failure = lambda do |state, apps:|
      assert_equal ["alpha"], apps
      assert_equal state, @store.read
      assert_equal "success", state["apps"]["alpha"]["attempt"]["status"]
      assert_equal stamp, state["sources"]["github"]["successful_at"]
      assert_equal 2, state["observations"]["github:1"]["revisions"].length
      committed = file_snapshot(@path)
      raise ArcanaArchive::Error, "private archive failure credential"
    end
    result = with_stub(archiver, :write_snapshot, failure) { check(archiver: archiver) }
    assert_equal "success", result["status"]
    assert_equal "success", result["sources"]["github"]["status"]
    assert_equal "success", result["apps"]["alpha"]["status"]
    assert_equal "failed", result["archive"]["status"]
    assert_match(/preserved.*arcana export/, result["archive"]["error"])
    refute_includes JSON.generate(result), "credential"
    assert_equal committed, file_snapshot(@path)
    calls = @adapters.calls.length
    with_stub(@adapters, :collect, ->(*) { flunk("export refetched a source") }) do
      with_stub(@store, :write, ->(*) { flunk("export rewrote canonical state") }) do
        assert_equal [1, 1], exporter.export(apps: ["alpha"]).values_at("written", "unchanged")
      end
    end
    assert_equal calls, @adapters.calls.length
    assert_equal committed, file_snapshot(@path)
    assert_includes File.binread(daily("alpha", "2026-06-02")), "Evidence committed before archive failure"
  end

  def test_collector_archives_under_its_single_lock_and_export_uses_the_same_lock
    @adapters.entries["github"] = [entry]
    archiver = exporter
    original_lock = @store.method(:locked)
    original_snapshot = archiver.method(:write_snapshot)
    locks, snapshots, held = 0, 0, false
    lock = lambda do |&block|
      refute held, "recursive collection lock"
      locks += 1
      original_lock.call do |state|
        held = true
        begin
          block.call(state)
        ensure
          held = false
        end
      end
    end
    snapshot = lambda do |state, apps:|
      snapshots += 1
      assert held, "archive ran outside the collection lock"
      assert_equal state, @store.read
      competitor = ArcanaCollect::Store.new(@path, lock_timeout: 0.05)
      error = assert_raises(ArcanaCollect::StateError) { competitor.locked { flunk("competing writer entered") } }
      assert_match(/busy/, error.message)
      original_snapshot.call(state, apps: apps)
    end
    Timeout.timeout(3) do
      with_stub(@store, :locked, lock) do
        with_stub(archiver, :write_snapshot, snapshot) { assert_equal "success", check(archiver: archiver)["archive"]["status"] }
      end
    end
    assert_equal [1, 1], [locks, snapshots]
    canonical, archived = file_snapshot(@path), file_snapshot(daily)
    File.open(File.join(File.dirname(@path), "write.lock"), "r+") do |file|
      file.flock(File::LOCK_EX)
      Timeout.timeout(2) { assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) } }
    end
    assert_equal canonical, file_snapshot(@path)
    assert_equal archived, file_snapshot(daily)
    assert_equal 1, exporter.export(apps: ["alpha"])["unchanged"]
  end

  def test_legacy_maps_are_opaque_through_store_collection_and_both_export_apis
    seed
    [1, 99].each do |version|
      state = @store.read
      decisions = { "arcana-review" => { "version" => version, "arbitrary" => [nil, true, 7, { "secret" => "private legacy decision" }] },
                    "not-an-observation" => ["opaque", false] }
      opportunities = { "arcana-review" => { "version" => version, "anything" => "private legacy opportunity" }, "manual" => 42 }
      state["decisions"], state["opportunities"] = decisions, opportunities
      persist(state)
      loaded = @store.read
      assert_equal decisions, loaded["decisions"]
      assert_equal opportunities, loaded["opportunities"]
      @now += 60
      assert_equal "success", check["status"]
      assert_equal decisions, @store.read["decisions"]
      assert_equal opportunities, @store.read["opportunities"]
      canonical = file_snapshot(@path)
      with_stub(@store, :write, ->(*) { flunk("archive API wrote collection state") }) do
        assert_equal "success", exporter.export(apps: ["alpha"])["status"]
        assert_equal "success", exporter.write_snapshot(@store.read, apps: ["alpha"])["status"]
      end
      assert_equal canonical, file_snapshot(@path)
      text = File.binread(daily)
      ["arcana-review", "private legacy", "private relationship rationale", "opportunities", "decisions"].each do |value|
        refute_includes text, value
      end
    end
  end

  def test_disabled_collection_and_empty_export_do_not_create_directories_or_lock
    @data["watch"]["relationships"][0]["enabled"] = false
    with_stub(@store, :locked, ->(*) { flunk("disabled or empty operation acquired lock") }) do
      with_stub(@store, :write, ->(*) { flunk("disabled or empty operation wrote state") }) do
        assert_equal "disabled", check["status"]
        result = exporter.export(apps: ["alpha"])
        assert_equal "empty", result["status"]
        assert_equal [], result["files"]
        assert_equal [0, 0], result.values_at("written", "unchanged")
      end
    end
    assert_empty @adapters.calls
    assert_empty Dir.children(@tmp)
    data = YAML.safe_load(File.read(File.join(ROOT, "tools.yaml")))
    data.fetch("watch").fetch("relationships").each { |item| item["enabled"] = false }
    shipped = ArcanaWatch.registry(data)
    refute shipped.relationships.empty?
    assert shipped.relationships.values.all? { |item| !item["enabled"] }
    result = ArcanaCollect::Collector.new(registry: shipped, store: @store, adapters: @adapters,
                                          clock: -> { flunk("disabled check consulted clock") }).check(apps: shipped.app_ids)
    assert_equal "disabled", result["status"]
    assert_empty Dir.children(@tmp)
  end

  def test_active_check_with_no_observations_commits_coverage_but_has_an_empty_archive
    result = check
    assert_equal "success", result["status"]
    assert_equal "empty", result["archive"]["status"]
    assert_equal [], result["archive"]["files"]
    assert_equal [0, 0], result["archive"].values_at("written", "unchanged")
    assert_equal({}, @store.read["observations"])
    assert_equal stamp, @store.read["sources"]["github"]["successful_at"]
    refute File.exist?(@archive)
    assert_equal %w[state.json write.lock], Dir.children(File.dirname(@path)).sort
  end

  def test_historical_collection_dates_and_retired_app_paths_export_offline
    @now = Time.utc(2020, 1, 2, 23, 59)
    seed(since: "2020-01-01T00:00:00.000000Z")
    state = @store.read
    historical = "../retired.app/path"
    state["relationships"]["retired-github"] = ArcanaCollect::Store.copy(state["relationships"]["alpha-github"])
    state["relationships"]["retired-github"]["app"] = historical
    persist(state)
    @data["watch"]["relationships"] = [relationship("beta-github", "beta", "github", false)]
    @data["formulae"].reject! { |item| item["name"] == "alpha" }
    canonical = file_snapshot(@path)
    result = exporter.export(apps: [historical, "alpha", "beta"])
    assert_equal [historical, "alpha", "beta"].sort, result["files"].map { |item| item["app"] }.sort
    escaped = daily("%2E%2E%2Fretired%2Eapp%2Fpath", "2020-01-02")
    assert_includes result["files"].map { |item| item["path"] }, escaped
    assert File.file?(escaped)
    assert_includes File.binread(daily("beta", "2020-01-02")), "Source facts 1"
    assert_equal canonical, file_snapshot(@path)
    assert_equal 1, @adapters.calls.length
    @data["watch"].merge!("projects" => [], "relationships" => [])
    assert_equal 2, exporter.export(apps: [historical, "alpha"])["unchanged"]
    assert_equal canonical, file_snapshot(@path)
    before = filesystem_snapshot
    %w[unknown ../../escape alpha-command alpha-alias].each do |app|
      assert_raises(ArcanaArchive::UsageError) { exporter.export(apps: [app]) }
    end
    assert_equal before, filesystem_snapshot
  end

  def prepare_cli
    @home, @bin, @cwd, @notes = %w[home bin cwd notes].map { |name| File.join(@tmp, name) }
    [@home, @bin, @cwd, @notes].each { |path| FileUtils.mkdir_p(path, mode: 0o700) }
    @manifest = File.join(@tmp, "tools.yaml")
    @guard = File.join(@tmp, "guard.rb")
    @trap_log = File.join(@tmp, "forbidden.log")
    @env = {
      "HOME" => @home, "PATH" => @bin, "TMPDIR" => @tmp, "NOTES_DIR" => @notes,
      "XDG_STATE_HOME" => @state_home, "XDG_CONFIG_HOME" => File.join(@tmp, "config"),
      "XDG_CACHE_HOME" => File.join(@tmp, "cache"), "XDG_DATA_HOME" => File.join(@tmp, "data"),
      "ARCANA_TOOLS_YAML" => @manifest, "ARCANA_BIN_DIR" => File.join(@tmp, "launchers"),
      "ARCANA_PLATFORM" => "linux", "EXPORT_TRAP_LOG" => @trap_log,
      "EXPORT_NO_READ" => JSON.generate([])
    }
    File.write(@manifest, YAML.dump(@data))
    File.write(@guard, <<~'RUBY')
      require "json"
      require "socket"
      require "net/http"
      module ExportGuard
        def self.forbidden
          File.open(ENV.fetch("EXPORT_TRAP_LOG"), "a", 0600) { |file| file.puts("forbidden operation") }
          raise "export integration attempted a forbidden read, command, or network operation"
        end
        def self.read_path(path)
          forbidden if path.is_a?(String) && JSON.parse(ENV.fetch("EXPORT_NO_READ")).include?(File.expand_path(path))
        end
      end
      module ExportNoCommands
        def system(*); ExportGuard.forbidden; end
        def exec(*); ExportGuard.forbidden; end
        def spawn(*); ExportGuard.forbidden; end
        def `(*); ExportGuard.forbidden; end
      end
      Kernel.prepend(ExportNoCommands)
      [Kernel, Process, IO].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def system(*); ExportGuard.forbidden; end
          def exec(*); ExportGuard.forbidden; end
          def spawn(*); ExportGuard.forbidden; end
          def popen(*); ExportGuard.forbidden; end
        end)
      end
      [TCPSocket, UDPSocket, Socket].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def new(*); ExportGuard.forbidden; end
          def open(*); ExportGuard.forbidden; end
          def tcp(*); ExportGuard.forbidden; end
          def getaddrinfo(*); ExportGuard.forbidden; end
        end)
      end
      Addrinfo.singleton_class.prepend(Module.new do
        def getaddrinfo(*); ExportGuard.forbidden; end
      end)
      Socket.prepend(Module.new do
        def connect(*); ExportGuard.forbidden; end
        def connect_nonblock(*); ExportGuard.forbidden; end
      end)
      Net::HTTP.prepend(Module.new do
        def request(*); ExportGuard.forbidden; end
      end)
      File.singleton_class.prepend(Module.new do
        def read(path, *args, **kwargs)
          ExportGuard.read_path(path)
          kwargs.empty? ? super(path, *args) : super(path, *args, **kwargs)
        end
        def binread(path, *args, **kwargs)
          ExportGuard.read_path(path)
          kwargs.empty? ? super(path, *args) : super(path, *args, **kwargs)
        end
        def open(path, *args, **kwargs, &block)
          ExportGuard.read_path(path)
          kwargs.empty? ? super(path, *args, &block) : super(path, *args, **kwargs, &block)
        end
      end)
      if ENV["EXPORT_COLLECT_FIXTURE"]
        require ENV.fetch("EXPORT_COLLECT_MODULE")
        ArcanaCollect::Adapters.class_eval do
          def collect(project, retain_from:, known_ids:, cached_pages:)
            File.open(ENV.fetch("EXPORT_ADAPTER_CALLS"), "a", 0600) { |file| file.puts(project.fetch("id")) }
            JSON.parse(File.read(ENV.fetch("EXPORT_COLLECT_FIXTURE")))
          end
        end
      end
    RUBY
    %w[brew curl wget git open xdg-open alpha alpha-command alpha-alias].each do |name|
      path = File.join(@bin, name)
      File.write(path, "#!#{RbConfig.ruby} --disable=gems\nFile.open(ENV.fetch('EXPORT_TRAP_LOG'), 'a') { |f| f.puts('command') }; exit 97\n")
      File.chmod(0o700, path)
    end
    @private_files = [File.join(@state_home, "arcana", "sources.json"), File.join(@home, ".private-history"),
                      File.join(@tmp, "config", "arcana", "tickets.json")]
    @private_files.each do |path|
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      File.write(path, "private history must not be read or rendered", mode: "w", perm: 0o600)
    end
    @env["EXPORT_NO_READ"] = JSON.generate(@private_files)
  end

  def cli(*args, script: File.join(SCRIPTS, "arcana"), env: {}, readonly: false)
    before = filesystem_snapshot if readonly
    private_before = @private_files.map { |path| file_snapshot(path) }
    result = nil
    Open3.popen3(@env.merge(env), RbConfig.ruby, "--disable=gems", "-r", @guard, "-x", script,
                 *args, chdir: @cwd, unsetenv_others: true) do |input, out, err, child|
      input.close
      stdout, stderr = Thread.new { out.read }, Thread.new { err.read }
      begin
        Timeout.timeout(8) { result = [stdout.value, stderr.value, child.value] }
      ensure
        if child.alive?
          begin
            Process.kill("KILL", child.pid)
          rescue Errno::ESRCH
            nil
          end
        end
        child.join
        stdout.join
        stderr.join
      end
    end
    refute File.exist?(@trap_log), "CLI attempted a forbidden read, command, or network operation"
    assert_equal private_before, @private_files.map { |path| file_snapshot(path) }
    assert_equal before, filesystem_snapshot, "read-only invocation mutated fixture files" if readonly
    result
  end

  def assert_exit(code, result)
    out, err, status = result
    assert_equal code, status.exitstatus, "stdout: #{out}\nstderr: #{err}"
    [out, err]
  end

  def test_cli_export_active_fixture_is_offline_json_summary_and_text_is_readable
    seed
    state = @store.read
    state["decisions"] = { "arcana-review" => { "version" => 99, "arbitrary" => "private legacy decision" } }
    state["opportunities"] = { "arcana-review" => { "version" => 1, "arbitrary" => [false, nil] } }
    persist(state)
    FileUtils.remove_entry(@archive)
    prepare_cli
    canonical = file_snapshot(@path)
    out, err = assert_exit(0, cli("export", "alpha", "--format", "json"))
    assert_equal "", err
    summary = JSON.parse(out)
    assert_equal %w[files root status unchanged version written], summary.keys.sort
    assert_equal 1, summary["version"]
    assert_equal "success", summary["status"]
    assert_equal [1, 0], summary.values_at("written", "unchanged")
    assert_equal daily, summary["files"].first["path"]
    assert_equal canonical, file_snapshot(@path)
    refute_includes out, "Source facts"
    out, err = assert_exit(0, cli("export", "alpha", readonly: true))
    assert_equal "", err
    assert_includes out, "Archive success: #{@archive}"
    assert_includes out, "written=0 unchanged=1"
    assert_includes out, daily
    ["private history", "private legacy", "arcana-review", "opportunities", "decisions"].each do |value|
      refute_includes out + File.binread(daily), value
    end
    assert_equal 1, @adapters.calls.length
  end

  def test_cli_all_and_multiapp_include_disabled_current_and_retired_relationship_apps
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    seed(apps: %w[alpha beta])
    FileUtils.remove_entry(@archive)
    @data["formulae"].reject! { |item| item["name"] == "alpha" }
    @data["formulae"] << { "name" => "gamma" }
    @data["watch"]["relationships"] = [relationship("gamma-github", "gamma", "github", false)]
    prepare_cli
    canonical = file_snapshot(@path)
    out, = assert_exit(0, cli("export", "--all", "--format=json"))
    summary = JSON.parse(out)
    assert_equal %w[alpha beta gamma], summary["files"].map { |item| item["app"] }
    assert_equal 3, summary["written"]
    out, = assert_exit(0, cli("export", "beta", "alpha", "beta", "--format", "json", readonly: true))
    summary = JSON.parse(out)
    assert_equal %w[alpha beta], summary["files"].map { |item| item["app"] }
    assert_equal [0, 2], summary.values_at("written", "unchanged")
    assert_equal canonical, file_snapshot(@path)
  end

  def test_cli_snapshot_absence_is_empty_and_does_not_consult_private_history
    prepare_cli
    out, = assert_exit(0, cli("export", "alpha", "--format=json", readonly: true))
    assert_equal "empty", JSON.parse(out)["status"]
    assert_equal [], JSON.parse(out)["files"]
    assert_exit(0, cli("export", "--all", readonly: true))
    refute File.exist?(File.join(@state_home, "arcana", "updates"))
    @data["watch"]["relationships"][0]["enabled"] = false
    File.write(@manifest, YAML.dump(@data))
    assert_exit(0, cli("check", "alpha", readonly: true))
    refute File.exist?(@archive)
  end

  def test_cli_help_and_removed_commands_never_read_manifest_or_collection_state
    seed
    prepare_cli
    File.write(@manifest, "not: [valid YAML")
    blocked = JSON.generate(@private_files + [@manifest, @path])
    %w[--help -h].each do |flag|
      out, err = assert_exit(0, cli("export", flag, env: { "EXPORT_NO_READ" => blocked }, readonly: true))
      assert_equal "", err
      assert_includes out, "Usage: arcana export"
      refute_includes out, "Tap this repo"
    end
    assert_exit(0, cli("export", "--help", env: { "ARCANA_TOOLS_YAML" => File.join(@tmp, "missing.yaml") }, readonly: true))
    %w[review opportunity].each do |command|
      [[], ["--help"], ["alpha", "--format=json"]].each do |args|
        out, err = assert_exit(2, cli(command, *args, env: { "EXPORT_NO_READ" => blocked }, readonly: true))
        refute_match(/arcana (?:review|opportunity)/, out + err)
      end
    end
  end

  def test_cli_selection_flags_and_abbreviations_are_usage_errors_without_writes
    prepare_cli
    cases = [[], ["--all", "alpha"], ["alpha", "--unknown"], ["--al"], ["alpha", "--fo", "json"],
             ["alpha", "--format"], ["alpha", "--format=yaml"], ["alpha", "--since", "2020-01-01"],
             ["alpha", "--date", "2026-02-30"], ["unknown"], ["../../escape"], ["alpha-command"], ["alpha-alias"],
             ["alpha", "--https://user:export-password-canary@example.invalid"],
             ["alpha", "--format", "export-password-canary"], ["alpha", "-export-password-canary"]]
    cases.each do |args|
      out, err = assert_exit(2, cli("export", *args, readonly: true))
      assert_equal "", out
      refute_includes err, "export-password-canary"
    end
    ["relative", File.join(@tmp, "state", "..", "other")].each do |root|
      assert_exit(2, cli("export", "alpha", env: { "XDG_STATE_HOME" => root }, readonly: true))
    end
  end

  def test_cli_missing_overrides_and_invalid_manifests_do_not_fall_back_or_leak_credentials
    prepare_cli
    ["", File.join(@tmp, "missing.yaml")].each do |path|
      assert_exit(1, cli("export", "alpha", env: { "ARCANA_TOOLS_YAML" => path }, readonly: true))
    end
    invalid = ["", "watch: [https://user:export-password-canary@example.invalid", "--- !ruby/object:Credential {}\n"]
    bad_version = ArcanaCollect::Store.copy(@data)
    bad_version["watch"]["version"] = 99
    invalid << YAML.dump(bad_version)
    bad_app = ArcanaCollect::Store.copy(@data)
    bad_app["watch"]["relationships"][0]["app"] = "alpha-alias"
    invalid << YAML.dump(bad_app)
    bad_url = ArcanaCollect::Store.copy(@data)
    bad_url["watch"]["projects"][0]["url"] = "https://user:export-password-canary@github.com/owner/repo"
    invalid << YAML.dump(bad_url)
    invalid << YAML.dump(@data).sub("version: 1", "version: 1\n  version: 1")
    invalid.each do |text|
      File.write(@manifest, text)
      out, err = assert_exit(2, cli("export", "--all", readonly: true))
      assert_equal "", out
      refute_includes err, "export-password-canary"
      refute_includes err, "https://"
      refute_match(/\.rb:\d+/, err)
    end
  end

  def test_cli_corrupt_state_and_archive_conflicts_fail_without_overwrites
    seed
    prepare_cli
    canonical = File.binread(@path)
    invalid_date = @store.read
    invalid_date["observations"]["github:1"]["revisions"].values.first["collected_at"] = "2020-02-30T12:00:00.000000Z"
    invalid_states = ["{private-credential", JSON.generate(@store.read.merge("version" => 99)),
                      JSON.generate(@store.read.merge("sources" => [])), JSON.generate(invalid_date)]
    invalid_states.each do |text|
      File.binwrite(@path, text)
      out, err = assert_exit(1, cli("export", "alpha", "--format=json", readonly: true))
      assert_equal "", out
      refute_includes err, "private-credential"
    end
    File.binwrite(@path, canonical)
    File.open(daily, "a") { |file| file.puts("private manual edit") }
    out, err = assert_exit(1, cli("export", "alpha", "--format=json", readonly: true))
    assert_equal "", out
    assert_match(/preserved.*conflicts/, err)
    refute_includes err, "private manual edit"
    assert_equal canonical, File.binread(@path)
  end

  def test_actual_check_cli_archive_failure_exits_one_but_export_retry_does_not_refetch
    prepare_cli
    fixture = File.join(@tmp, "adapter.json")
    calls = File.join(@tmp, "adapter-calls")
    File.write(fixture, JSON.generate("entries" => [entry("1", "published_at" => nil, "updated_at" => nil)],
                                      "pages" => {}, "notes" => [ArcanaCollect::Adapters::UNDATED_NOTE]))
    # A regular file at the archive root forces a real post-commit archive failure.
    FileUtils.mkdir_p(File.dirname(@archive), mode: 0o700)
    File.write(@archive, "private conflicting file", mode: "w", perm: 0o600)
    fixture_env = { "EXPORT_COLLECT_FIXTURE" => fixture, "EXPORT_COLLECT_MODULE" => File.join(SCRIPTS, "arcana-collect.rb"),
                    "EXPORT_ADAPTER_CALLS" => calls }
    out, err = assert_exit(1, cli("check", "alpha", "--format=json", env: fixture_env))
    assert_equal "", err
    result = JSON.parse(out)
    assert_equal "success", result["status"]
    assert_equal "success", result["sources"]["github"]["status"]
    assert_equal "success", result["apps"]["alpha"]["status"]
    assert_equal "failed", result["archive"]["status"]
    assert_includes result["archive"]["error"], "arcana export"
    state = @store.read
    assert_equal ["github:1"], state["observations"].keys
    assert_equal "success", state["apps"]["alpha"]["attempt"]["status"]
    refute_empty state["sources"]["github"]["intervals"]
    assert_equal "private conflicting file", File.binread(@archive)
    canonical, fetched = file_snapshot(@path), file_snapshot(calls)
    File.unlink(@archive)
    out, = assert_exit(0, cli("export", "alpha", "--format=json"))
    assert_equal 1, JSON.parse(out)["written"]
    assert_equal canonical, file_snapshot(@path)
    assert_equal fetched, file_snapshot(calls)
    assert_equal "github\n", File.read(calls)
    path = JSON.parse(out)["files"].first["path"]
    assert_includes File.binread(path), "Source facts 1"
  end

  def installed_layout
    prefix = File.join(@tmp, "installed")
    bin, share = File.join(prefix, "bin"), File.join(prefix, "share", "arcana")
    FileUtils.mkdir_p([bin, share], mode: 0o700)
    FileUtils.cp(File.join(SCRIPTS, "arcana"), File.join(bin, "arcana"))
    %w[arcana-watch.rb arcana-collect-state.rb arcana-collect-adapters.rb arcana-archive-destination.rb arcana-archive.rb arcana-export.rb arcana-collect.rb].each do |name|
      FileUtils.cp(File.join(SCRIPTS, name), File.join(share, name))
    end
    File.write(File.join(share, "tools.yaml"), YAML.dump(@data))
    [File.join(bin, "arcana"), share]
  end

  def test_installed_share_and_direct_file_symlink_discover_export_modules_and_manifest
    seed
    prepare_cli
    script, = installed_layout
    link_dir = File.join(@tmp, "linked-bin")
    FileUtils.mkdir_p(link_dir, mode: 0o700)
    link = File.join(link_dir, "arcana")
    File.symlink(script, link)
    [script, link].each do |entrypoint|
      out, = assert_exit(0, cli("export", "--all", "--format=json", script: entrypoint,
                               env: { "ARCANA_TOOLS_YAML" => nil }, readonly: true))
      assert_equal "success", JSON.parse(out)["status"]
      assert_equal 1, JSON.parse(out)["unchanged"]
    end
  end

  def test_each_missing_installed_export_dependency_fails_cleanly
    prepare_cli
    script, share = installed_layout
    %w[arcana-export.rb arcana-archive.rb arcana-archive-destination.rb arcana-collect-state.rb arcana-collect-adapters.rb arcana-watch.rb].each do |name|
      path = File.join(share, name)
      File.unlink(path)
      begin
        out, err = assert_exit(1, cli("export", "alpha", script: script,
                                     env: { "ARCANA_TOOLS_YAML" => nil }, readonly: true))
        assert_equal "", out
        assert_match(/cannot load modules.*reinstall/, err)
        refute_match(/\.rb:\d+/, err)
      ensure
        FileUtils.cp(File.join(SCRIPTS, name), path)
      end
    end
  end

  def test_package_entrypoint_and_docs_exclude_removed_commands_and_modules
    formula = File.read(File.join(ROOT, "Formula", "arcana.rb"))
    %w[arcana-archive.rb arcana-export.rb].each { |name| assert_includes formula, "scripts/#{name}" }
    paths = [File.join(SCRIPTS, "arcana"), File.join(ROOT, "Formula", "arcana.rb"), File.join(ROOT, "README.md")]
    paths.concat(Dir.glob(File.join(ROOT, "docs", "**", "*.md")))
    paths.each do |path|
      refute_match(/arcana[- ](?:review|opportunit(?:y|ies))\b/i, File.read(path), path)
    end
    assert_empty Dir.glob(File.join(SCRIPTS, "arcana-{review,opportunity,opportunities}*.rb"))
  end
end
