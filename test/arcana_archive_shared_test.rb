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

class ArcanaArchiveSharedTest < Minitest::Test
  include ArcanaTestMethodStub

  SCRIPTS = File.expand_path("../scripts", __dir__)
  PORTABLE = '${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs'

  class FixtureAdapters
    attr_reader :calls
    attr_accessor :entries

    def initialize(entries)
      @entries, @calls = entries, []
    end

    def collect(project, retain_from:, known_ids:, cached_pages:)
      @calls << [project.fetch("id"), retain_from, known_ids, cached_pages]
      { "entries" => ArcanaCollect::Store.copy(@entries), "pages" => {
        "https://api.github.com/repos/owner/repo/releases?per_page=100&page=1" => {
          "etag" => '"private-cache-validator"', "last_modified" => nil,
          "next" => nil, "entries" => ArcanaCollect::Store.copy(@entries)
        }
      }, "notes" => [ArcanaCollect::Adapters::GITHUB_NOTE] }
    end
  end

  def setup
    @tmp = Dir.mktmpdir("arcana-shared-", ENV.fetch("TMPDIR"))
    @saved_env = %w[HOME NOTES_DIR ARCANA_CHANGELOG_DIR XDG_STATE_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME].to_h do |key|
      [key, ENV[key]]
    end
    @home, @notes = %w[home-a notes-a].map { |name| File.join(@tmp, name) }
    FileUtils.mkdir_p([@home, @notes], mode: 0o700)
    ENV["HOME"], ENV["NOTES_DIR"] = @home, @notes
    ENV.delete("ARCANA_CHANGELOG_DIR")
    %w[STATE CONFIG CACHE DATA].each { |kind| ENV["XDG_#{kind}_HOME"] = File.join(@tmp, kind.downcase) }
    @store = store_for("state-a")
    @root = File.join(@notes, PORTABLE.delete_prefix('${NOTES_DIR}/'))
    @now = Time.utc(2026, 6, 1, 12)
    @data = {
      "formulae" => [{ "name" => "alpha" }],
      "watch" => {
        "version" => 1, "archive_directory" => PORTABLE,
        "projects" => [{ "id" => "github", "adapter" => "github-releases", "url" => "https://github.com/owner/repo" }],
        "relationships" => [{ "id" => "alpha-github", "app" => "alpha", "source" => "github",
                              "type" => "upstream", "rationale" => "private rationale", "enabled" => true }]
      }
    }
    @adapters = FixtureAdapters.new([entry("1")])
  end

  def teardown
    @saved_env&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  end

  def store_for(name)
    ArcanaCollect::Store.new(File.join(@tmp, name, "arcana/updates/state.json"), lock_timeout: 0.05)
  end

  def registry
    ArcanaWatch.registry(@data)
  end

  def entry(id)
    { "external_id" => id, "url" => "https://github.com/owner/repo/releases/tag/v#{id}",
      "title" => "Release #{id}", "body" => "Source facts #{id}", "version" => "v#{id}",
      "published_at" => (@now - 86_400).iso8601(6), "updated_at" => (@now - 86_400).iso8601(6),
      "platform" => nil, "prerelease" => false }
  end

  def check(store = @store)
    ArcanaCollect::Collector.new(registry: registry, store: store, adapters: @adapters,
                                 clock: -> { @now }).check(apps: ["alpha"])
  end

  def exporter(store = @store)
    ArcanaArchive::Exporter.new(registry: registry, store: store)
  end

  def daily(root = @root)
    File.join(root, "alpha/2026-06-01.md")
  end

  def snapshot(path)
    stat = File.lstat(path)
    [File.binread(path), stat.mode, stat.ino, stat.mtime]
  end

  def seed
    result = check
    assert_equal "success", result["status"]
    assert_equal "success", result.fetch("archive")["status"]
    result
  end

  def test_configured_collection_and_export_keep_canonical_state_caches_and_credentials_local
    credentials = File.join(@home, ".credentials")
    File.write(credentials, "private credential canary", mode: "w", perm: 0o600)
    before_credentials = snapshot(credentials)
    result = seed
    assert_equal @root, result["archive"]["root"]
    assert_equal daily, result["archive"]["files"].first["path"]
    assert_equal 0o600, File.stat(daily).mode & 0o777
    assert_equal 0o600, File.stat(File.join(@root, ".arcana-export.lock")).mode & 0o777
    state = @store.read
    refute_empty state["sources"]["github"]["pages"]
    refute_empty state["sources"]["github"]["intervals"]
    assert_equal @now.iso8601(6), state["sources"]["github"]["successful_at"]
    canonical, archived = snapshot(@store.path), snapshot(daily)
    with_stub(@store, :write, ->(*) { flunk("export wrote canonical state") }) do
      with_stub(@adapters, :collect, ->(*) { flunk("export fetched a source") }) do
        assert_equal [0, 1], exporter.export(apps: ["alpha"]).values_at("written", "unchanged")
      end
    end
    assert_equal canonical, snapshot(@store.path)
    assert_equal archived, snapshot(daily)
    assert_equal before_credentials, snapshot(credentials)
    assert_equal %w[.arcana-export.lock alpha], Dir.children(@root).sort
    assert_equal ["2026-06-01.md"], Dir.children(File.dirname(daily))
    refute File.exist?(File.join(File.dirname(@store.path), "changelogs"))
    text = File.binread(daily)
    assert_match(/\A<!-- arcana-changelog v2 /, text)
    assert_includes text, "<!-- arcana-changelog-entries v1 ["
    %w[private-cache-validator private\ credential private\ rationale successful_at intervals pages].each do |secret|
      refute_includes text, secret
    end
  end

  def test_switching_to_configured_destination_preserves_old_local_archive
    @data["watch"].delete("archive_directory")
    seed
    local = daily(File.join(File.dirname(@store.path), "changelogs"))
    before, canonical = snapshot(local), snapshot(@store.path)
    @data["watch"]["archive_directory"] = PORTABLE
    assert_equal 1, exporter.export(apps: ["alpha"])["written"]
    assert_equal before, snapshot(local)
    assert_equal before.first, File.binread(daily)
    assert_equal canonical, snapshot(@store.path)
  end

  def test_git_restored_0644_is_unchanged_but_writable_files_and_local_0644_are_rejected
    seed
    File.chmod(0o644, daily)
    before, canonical = snapshot(daily), snapshot(@store.path)
    assert_equal [0, 1], exporter.export(apps: ["alpha"]).values_at("written", "unchanged")
    assert_equal before, snapshot(daily), "Git-restored file was chmodded or rewritten"
    File.chmod(0o664, daily)
    unsafe = snapshot(daily)
    assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    assert_equal unsafe, snapshot(daily)
    assert_equal canonical, snapshot(@store.path)
    local_root = File.join(File.dirname(@store.path), "changelogs")
    FileUtils.mkdir_p(File.dirname(daily(local_root)), mode: 0o700)
    FileUtils.cp(daily, daily(local_root))
    File.chmod(0o644, daily(local_root))
    @data["watch"].delete("archive_directory")
    local = snapshot(daily(local_root))
    assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    assert_equal local, snapshot(daily(local_root))
    refute File.exist?(File.join(local_root, ".arcana-export.lock"))
  end

  def test_markdown_only_clone_is_readable_on_host_b_without_state_fetch_or_export
    seed
    host_a = snapshot(daily)
    home_b, notes_b = %w[home-b notes-b].map { |name| File.join(@tmp, name) }
    FileUtils.mkdir_p([home_b, notes_b], mode: 0o700)
    root_b = File.join(notes_b, PORTABLE.delete_prefix('${NOTES_DIR}/'))
    FileUtils.mkdir_p(File.dirname(daily(root_b)), mode: 0o700)
    # Model only Git's Markdown payload and mode, not local JSON or runtime locks.
    FileUtils.cp(daily, daily(root_b))
    File.chmod(0o644, daily(root_b))
    ENV["HOME"], ENV["NOTES_DIR"] = home_b, notes_b
    store_b = store_for("state-b")
    before = snapshot(daily(root_b))
    assert_equal host_a.first, File.binread(daily(root_b))
    assert_includes File.binread(daily(root_b)), "Source facts 1"
    with_stub(@adapters, :collect, ->(*) { flunk("host B fetched a source") }) do
      with_stub(store_b, :locked, ->(*) { flunk("empty host B export acquired state lock") }) do
        with_stub(store_b, :write, ->(*) { flunk("host B wrote new state") }) do
          result = exporter(store_b).export(apps: ["alpha"])
          assert_equal root_b, result["root"]
          assert_equal "empty", result["status"]
          assert_equal [], result["files"]
        end
      end
    end
    assert_equal before, snapshot(daily(root_b))
    refute File.exist?(File.dirname(store_b.path))
    refute File.exist?(File.join(root_b, ".arcana-export.lock"))
    prepare_cli
    out, err = cli(0, "export", "HOME" => home_b, "NOTES_DIR" => notes_b,
                  "XDG_STATE_HOME" => File.join(@tmp, "state-b"))
    assert_equal "", err
    assert_equal "empty", JSON.parse(out)["status"]
    assert_equal root_b, JSON.parse(out)["root"]
    assert_equal before, snapshot(daily(root_b))
    refute File.exist?(@calls)
    refute File.exist?(File.dirname(store_b.path))
    refute File.exist?(File.join(root_b, ".arcana-export.lock"))
    assert_equal host_a, snapshot(daily)
  end

  def test_partial_host_b_state_cannot_prune_more_complete_git_archive
    @adapters.entries << entry("2")
    seed
    File.chmod(0o644, daily)
    before = snapshot(daily)
    store_b = store_for("state-b")
    state_b = @store.read
    state_b["observations"].delete("github:2")
    store_b.locked { store_b.write(state_b) }
    canonical = snapshot(store_b.path)
    error = assert_raises(ArcanaArchive::Error) { exporter(store_b).export(apps: ["alpha"]) }
    assert_match(/facts not in current state/, error.message)
    assert_equal before, snapshot(daily)
    assert_equal canonical, snapshot(store_b.path)
  end

  def test_empty_export_creates_neither_destination_nor_local_state
    with_stub(@store, :locked, ->(*) { flunk("empty export acquired lock") }) do
      result = exporter.export(apps: ["alpha"])
      assert_equal "empty", result["status"]
      assert_equal [0, 0], result.values_at("written", "unchanged")
    end
    refute File.exist?(@root)
    refute File.exist?(File.dirname(@store.path))
  end

  def test_disabled_check_is_lazy_but_active_missing_notes_fails_before_state_or_fetch
    ENV.delete("NOTES_DIR")
    @data["watch"]["relationships"][0]["enabled"] = false
    with_stub(ArcanaArchive::Exporter, :new, ->(**) { flunk("disabled check resolved exporter") }) do
      assert_equal "disabled", check["status"]
    end
    @data["watch"]["relationships"][0]["enabled"] = true
    with_stub(@store, :locked, ->(*) { flunk("bad destination acquired state lock") }) do
      assert_raises(ArcanaCollect::UsageError) { check }
    end
    assert_empty @adapters.calls
    refute File.exist?(File.dirname(@store.path))
    refute File.exist?(@root)
  end

  def test_destination_lock_symlink_fifo_and_public_file_fail_without_canonical_mutation
    seed
    lock = File.join(@root, ".arcana-export.lock")
    File.unlink(lock)
    target = File.join(@tmp, "lock-target")
    File.write(target, "do not touch", mode: "w", perm: 0o600)
    canonical, archived, target_before = snapshot(@store.path), snapshot(daily), snapshot(target)
    kinds = [:symlink, :public]
    kinds << :fifo if File.respond_to?(:mkfifo)
    kinds.each do |kind|
      case kind
      when :symlink then File.symlink(target, lock)
      when :public then File.write(lock, "public lock", mode: "w", perm: 0o644)
      when :fifo then File.mkfifo(lock, 0o600)
      end
      begin
        stat = File.lstat(lock)
        Timeout.timeout(2) { assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) } }
        assert_equal [stat.ftype, stat.mode, stat.ino], File.lstat(lock).then { |s| [s.ftype, s.mode, s.ino] }
        assert_equal canonical, snapshot(@store.path)
        assert_equal archived, snapshot(daily)
        assert_equal target_before, snapshot(target)
      ensure
        File.unlink(lock)
      end
    end
  end

  def test_preflight_conflict_does_not_create_destination_lock
    seed
    File.unlink(File.join(@root, ".arcana-export.lock"))
    File.open(daily, "a") { |file| file.write("manual edit") }
    canonical, archived = snapshot(@store.path), snapshot(daily)
    assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    refute File.exist?(File.join(@root, ".arcana-export.lock"))
    assert_equal canonical, snapshot(@store.path)
    assert_equal archived, snapshot(daily)
  end

  def test_preflight_repeats_after_destination_lock_before_replacement
    seed
    canonical = snapshot(@store.path)
    archiver = exporter
    original = archiver.method(:with_destination_lock)
    changed = nil
    with_stub(archiver, :with_destination_lock, lambda { |&block|
      original.call do
        File.chmod(0o664, daily)
        changed = snapshot(daily)
        block.call
      end
    }) do
      assert_raises(ArcanaArchive::Error) { archiver.export(apps: ["alpha"]) }
    end
    assert_equal changed, snapshot(daily)
    assert_equal canonical, snapshot(@store.path)
  end

  def test_busy_destination_lock_is_bounded_and_nested_inside_local_store_lock
    seed
    store_b = store_for("state-b")
    store_b.locked { store_b.write(@store.read) }
    canonical, archived = snapshot(store_b.path), snapshot(daily)
    archiver = exporter(store_b)
    original = archiver.method(:with_destination_lock)
    entered = false
    with_stub(archiver, :with_destination_lock, lambda { |&block|
      entered = true
      competitor = ArcanaCollect::Store.new(store_b.path, lock_timeout: 0.01)
      assert_raises(ArcanaCollect::StateError) { competitor.locked { flunk("Store lock was not held") } }
      original.call(&block)
    }) do
      File.open(File.join(@root, ".arcana-export.lock"), "r+") do |lock|
        lock.flock(File::LOCK_EX)
        ticks = 0
        # Advance only the deadline clock; never spend the production five seconds waiting.
        with_stub(Process, :clock_gettime, ->(*) { ticks += 6 }) do
          with_stub(archiver, :sleep, ->(*) { flunk("busy deadline did not expire") }) do
            error = Timeout.timeout(2) { assert_raises(ArcanaArchive::Error) { archiver.export(apps: ["alpha"]) } }
            assert_match(/busy/, error.message)
          end
        end
      end
    end
    assert entered
    assert_equal canonical, snapshot(store_b.path)
    assert_equal archived, snapshot(daily)
  end

  def test_separate_local_state_exporters_serialize_and_recheck_one_destination
    skip "fork is unavailable" unless Process.respond_to?(:fork)
    seed
    store_b = store_for("state-b")
    store_b.locked { store_b.write(@store.read) }
    File.unlink(daily)
    canonical_a, canonical_b = snapshot(@store.path), snapshot(store_b.path)
    ready_r, ready_w = IO.pipe
    release_r, release_w = IO.pipe
    pid = nil
    begin
      pid = fork do
        ready_r.close
        release_w.close
        begin
          archiver = exporter
          original = archiver.method(:with_destination_lock)
          with_stub(archiver, :with_destination_lock, lambda { |&block|
            original.call do
              ready_w.write("L")
              ready_w.close
              raise "parent did not release" unless release_r.read(1) == "R"
              block.call
            end
          }) { archiver.export(apps: ["alpha"]) }
          exit! 0
        rescue StandardError
          exit! 1
        end
      end
      ready_w.close
      release_r.close
      Timeout.timeout(4) do
        assert_equal "L", ready_r.read(1)
        archiver = exporter(store_b)
        waits = 0
        with_stub(archiver, :sleep, lambda { |seconds|
          waits += 1
          if waits == 1
            release_w.write("R")
            release_w.close
          end
          Kernel.sleep(seconds)
        }) do
          result = archiver.export(apps: ["alpha"])
          assert_equal [0, 1], result.values_at("written", "unchanged")
        end
        assert_operator waits, :>=, 1
        _, status = Process.waitpid2(pid)
        pid = nil
        assert status.success?, "first exporter failed: #{status.inspect}"
      end
      assert_equal canonical_a, snapshot(@store.path)
      assert_equal canonical_b, snapshot(store_b.path)
      assert_equal 0o600, File.stat(File.join(@root, ".arcana-export.lock")).mode & 0o777
      assert_includes File.binread(daily), "Source facts 1"
    ensure
      [ready_r, ready_w, release_r, release_w].each { |io| io.close unless io.closed? }
      if pid
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          nil
        ensure
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
        end
      end
    end
  end

  def test_first_use_exporters_both_observe_missing_root_and_recover_from_mkdir_race
    skip "fork is unavailable" unless Process.respond_to?(:fork)
    seed
    store_b = store_for("state-b")
    store_b.locked { store_b.write(@store.read) }
    canonical_a, canonical_b, markdown = snapshot(@store.path), snapshot(store_b.path), File.binread(daily)
    FileUtils.remove_entry(@root)
    refute File.exist?(@root)
    ready_r, ready_w = IO.pipe
    release_r, release_w = IO.pipe
    result_r, result_w = IO.pipe
    children = []
    begin
      [@store, store_b].each do |store|
        children << fork do
          ready_r.close
          release_w.close
          result_r.close
          begin
            mkdir = Dir.method(:mkdir)
            reached_barrier = false
            with_stub(Dir, :mkdir, lambda { |path, *args|
              if path == @root && !reached_barrier
                raise "destination already exists before barrier" if File.exist?(path) || File.symlink?(path)
                reached_barrier = true
                ready_w.write("R")
                ready_w.close
                raise "parent did not release writer" unless release_r.read(1) == "G"
              end
              mkdir.call(path, *args)
            }) do
              result = exporter(store).export(apps: ["alpha"])
              counts = result.values_at("written", "unchanged")
              unless reached_barrier && result["status"] == "success" && [[1, 0], [0, 1]].include?(counts)
                raise "first-use export failed"
              end
              result_w.write(counts == [1, 0] ? "W" : "U")
              result_w.close
            end
            exit! 0
          rescue StandardError
            exit! 1
          end
        end
      end
      ready_w.close
      release_r.close
      result_w.close
      Timeout.timeout(4) do
        # Neither mkdir is released until both writers have observed the absent root.
        assert_equal "RR", ready_r.read(2)
        refute File.exist?(@root)
        release_w.write("GG")
        release_w.close
        until children.empty?
          _, status = Process.waitpid2(children.first)
          children.shift
          assert status.success?, "first-use exporter failed: #{status.inspect}"
        end
        assert_equal %w[U W], result_r.read.chars.sort
      end
      assert_equal canonical_a, snapshot(@store.path)
      assert_equal canonical_b, snapshot(store_b.path)
      assert_equal markdown, File.binread(daily)
      assert_equal %w[.arcana-export.lock alpha], Dir.children(@root).sort
      assert_equal ["2026-06-01.md"], Dir.children(File.dirname(daily))
      lock = File.lstat(File.join(@root, ".arcana-export.lock"))
      assert lock.file?
      assert_equal Process.uid, lock.uid
      assert_equal 0o600, lock.mode & 0o777
      assert_equal 1, lock.nlink
    ensure
      [ready_r, ready_w, release_r, release_w, result_r, result_w].each { |io| io.close unless io.closed? }
      children.each do |pid|
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH
          nil
        ensure
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
        end
      end
    end
  end

  def test_mkdir_eexist_accepts_concurrent_directory_but_rejects_file_and_symlink
    seed
    canonical, markdown = snapshot(@store.path), File.binread(daily)
    target = File.join(@tmp, "concurrent-directory-target")
    Dir.mkdir(target, 0o700)
    sentinel = File.join(target, "sentinel")
    File.write(sentinel, "untouched target", mode: "w", perm: 0o600)
    target_before = snapshot(sentinel)
    [:directory, :file, :symlink].each do |kind|
      FileUtils.remove_entry(@root)
      mkdir = Dir.method(:mkdir)
      injected = false
      raced_stat = nil
      with_stub(Dir, :mkdir, lambda { |path, *args|
        if path == @root && !injected
          refute File.exist?(path)
          injected = true
          case kind
          when :directory then mkdir.call(path, *args)
          when :file then File.write(path, "concurrent file", mode: "w", perm: 0o600)
          when :symlink then File.symlink(target, path)
          end
          raced_stat = File.lstat(path)
          raise Errno::EEXIST, path
        end
        mkdir.call(path, *args)
      }) do
        if kind == :directory
          assert_equal [1, 0], exporter.export(apps: ["alpha"]).values_at("written", "unchanged")
          assert_equal markdown, File.binread(daily)
          assert_equal 0o600, File.stat(File.join(@root, ".arcana-export.lock")).mode & 0o777
        else
          assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
          refute File.exist?(daily)
          refute File.exist?(File.join(@root, ".arcana-export.lock"))
          assert_equal "concurrent file", File.binread(@root) if kind == :file
          assert_equal target, File.readlink(@root) if kind == :symlink
        end
      end
      assert injected, "did not exercise EEXIST for #{kind}"
      assert_equal [raced_stat.ftype, raced_stat.mode, raced_stat.ino], File.lstat(@root).then { |s| [s.ftype, s.mode, s.ino] }
      assert_equal canonical, snapshot(@store.path)
      assert_equal target_before, snapshot(sentinel)
      assert_equal ["sentinel"], Dir.children(target)
    end
  end

  def prepare_cli
    @manifest, @guard, @calls = %w[tools.yaml guard.rb adapter-calls].map { |name| File.join(@tmp, name) }
    @fixture = File.join(@tmp, "entries.json")
    File.write(@manifest, YAML.dump(@data))
    File.write(@fixture, JSON.generate(@adapters.entries))
    File.write(@guard, <<~'RUBY')
      require "socket"
      require "net/http"
      require ENV.fetch("SHARED_COLLECT_MODULE")
      module SharedNoCommands
        def system(*); raise "forbidden command"; end
        def exec(*); raise "forbidden command"; end
        def spawn(*); raise "forbidden command"; end
        def `(*); raise "forbidden command"; end
      end
      Kernel.prepend(SharedNoCommands)
      [Kernel, Process, IO].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def system(*); raise "forbidden command"; end
          def exec(*); raise "forbidden command"; end
          def spawn(*); raise "forbidden command"; end
          def popen(*); raise "forbidden command"; end
        end)
      end
      [Socket, TCPSocket, UDPSocket, Addrinfo].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def new(*); raise "forbidden network"; end
          def open(*); raise "forbidden network"; end
          def tcp(*); raise "forbidden network"; end
          def getaddrinfo(*); raise "forbidden network"; end
        end)
      end
      Socket.prepend(Module.new do
        def connect(*); raise "forbidden network"; end
        def connect_nonblock(*); raise "forbidden network"; end
      end)
      Net::HTTP.prepend(Module.new do
        def request(*); raise "forbidden HTTP"; end
      end)
      ArcanaCollect::Adapters.class_eval do
        def collect(project, **)
          File.open(ENV.fetch("SHARED_CALLS"), "a", 0600) { |file| file.puts(project.fetch("id")) }
          raise "unexpected source collection" unless ENV["SHARED_ALLOW_COLLECT"] == "1"
          { "entries" => JSON.parse(File.read(ENV.fetch("SHARED_ENTRIES"))), "pages" => {},
            "notes" => [ArcanaCollect::Adapters::GITHUB_NOTE] }
        end
      end
      ArcanaCollect::Collector.prepend(Module.new do
        def initialize(**options)
          super(**options.merge(clock: -> { Time.iso8601(ENV.fetch("SHARED_NOW")) }))
        end
      end)
    RUBY
    @cli_env = {
      "HOME" => @home, "NOTES_DIR" => @notes, "TMPDIR" => @tmp, "PATH" => @home,
      "XDG_STATE_HOME" => File.dirname(File.dirname(File.dirname(@store.path))),
      "XDG_CONFIG_HOME" => File.join(@tmp, "config"), "XDG_CACHE_HOME" => File.join(@tmp, "cache"),
      "XDG_DATA_HOME" => File.join(@tmp, "data"), "ARCANA_TOOLS_YAML" => @manifest,
      "ARCANA_BIN_DIR" => File.join(@tmp, "bin"), "ARCANA_PLATFORM" => "linux",
      "SHARED_COLLECT_MODULE" => File.join(SCRIPTS, "arcana-collect.rb"),
      "SHARED_ENTRIES" => @fixture, "SHARED_CALLS" => @calls, "SHARED_NOW" => @now.iso8601(6)
    }
  end

  def cli(code, command, env = {})
    result = nil
    Open3.popen3(@cli_env.merge(env), RbConfig.ruby, "--disable=gems", "-r", @guard,
                 "-x", File.join(SCRIPTS, "arcana"), command, "alpha", "--format=json",
                 chdir: @home, unsetenv_others: true) do |input, out, err, child|
      input.close
      stdout, stderr = Thread.new { out.read }, Thread.new { err.read }
      begin
        Timeout.timeout(4) { result = [stdout.value, stderr.value, child.value] }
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
    out, err, status = result
    assert_equal code, status.exitstatus, "stdout: #{out}\nstderr: #{err}"
    [out, err]
  end

  def test_cli_configured_check_then_offline_export_and_environment_override
    prepare_cli
    out, err = cli(0, "check", "SHARED_ALLOW_COLLECT" => "1")
    assert_equal "", err
    result = JSON.parse(out)
    assert_equal "success", result["status"]
    assert_equal @root, result["archive"]["root"]
    assert File.file?(@store.path)
    path = result["archive"]["files"].first["path"]
    File.chmod(0o644, path)
    canonical, archived, calls = snapshot(@store.path), snapshot(path), snapshot(@calls)
    out, err = cli(0, "export")
    assert_equal "", err
    assert_equal [0, 1], JSON.parse(out).values_at("written", "unchanged")
    assert_equal archived, snapshot(path)
    override = File.join(@tmp, "override-archive")
    out, = cli(0, "export", "ARCANA_CHANGELOG_DIR" => override, "NOTES_DIR" => nil)
    assert_equal override, JSON.parse(out)["root"]
    assert_equal 1, JSON.parse(out)["written"]
    assert_equal File.binread(path), File.binread(daily(override))
    assert_equal archived, snapshot(path)
    assert_equal canonical, snapshot(@store.path)
    assert_equal calls, snapshot(@calls)
  end

  def test_cli_missing_notes_is_usage_error_before_fetch_and_disabled_remains_noop
    prepare_cli
    out, err = cli(2, "check", "NOTES_DIR" => nil)
    assert_equal "", out
    assert_match(/archive destination/, err)
    refute File.exist?(@calls)
    refute File.exist?(File.dirname(@store.path))
    refute File.exist?(@root)
    @data["watch"]["relationships"][0]["enabled"] = false
    File.write(@manifest, YAML.dump(@data))
    out, err = cli(0, "check", "NOTES_DIR" => nil)
    assert_equal "", err
    assert_equal "disabled", JSON.parse(out)["status"]
    refute File.exist?(@calls)
    refute File.exist?(File.dirname(@store.path))
  end
end
