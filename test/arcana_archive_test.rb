# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "support/method_stub"
require_relative "../scripts/arcana-archive"

class ArcanaArchiveTest < Minitest::Test
  include ArcanaTestMethodStub

  def setup
    @previous_archive_override = ENV.delete("ARCANA_CHANGELOG_DIR")
    @tmp = Dir.mktmpdir("arcana-archive-", ENV.fetch("TMPDIR"))
    @path = File.join(@tmp, "state", "updates", "state.json")
    @root = File.join(File.dirname(@path), "changelogs")
    @store = ArcanaCollect::Store.new(@path)
    @origin = { "adapter" => "github-releases", "url" => "https://github.com/owner/repo" }
    @project = @origin.merge("id" => "github")
    @relationships = [relationship("alpha", "alpha-github")]
    @apps = %w[alpha beta]
    @state = ArcanaCollect::Store.empty
    @state["origins"]["github"] = @origin.dup
    retain_relationship("alpha")
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  ensure
    @previous_archive_override.nil? ? ENV.delete("ARCANA_CHANGELOG_DIR") : ENV["ARCANA_CHANGELOG_DIR"] = @previous_archive_override
  end

  def relationship(app, id, source = "github")
    { "id" => id, "app" => app, "source" => source, "type" => "peer", "enabled" => false,
      "rationale" => "Not archive content", "interests" => ["Not archive content"],
      "channels" => ["stable"], "platforms" => [] }
  end

  def retain_relationship(app, source = "github", id = "#{app}-#{source}")
    generation = "a" * 64
    @state["relationships"][id] = {
      "app" => app, "source" => source, "active_generation" => generation,
      "coverage" => { generation => { "required_from" => "2026-06-01T00:00:00.000000Z", "intervals" => [] } }
    }
  end

  def registry
    ArcanaWatch::Registry.new([@project], @relationships, apps: @apps)
  end

  def exporter(**limits)
    ArcanaArchive::Exporter.new(registry: registry, store: @store, **limits)
  end

  def observe(id = "1", at: "2026-06-02T12:00:00.000000Z", **changes)
    entry = {
      "external_id" => id, "url" => "https://github.com/owner/repo/releases/tag/v#{id}",
      "title" => "Release #{id}", "body" => "Normalized notes #{id}", "version" => "v#{id}",
      "platform" => nil, "prerelease" => false,
      "published_at" => "2025-01-01T00:00:00.000000Z", "updated_at" => nil
    }.merge(changes.transform_keys(&:to_s))
    revision = ArcanaCollect.revision(entry)
    observation = @state["observations"]["github:#{id}"] ||= {
      "id" => "github:#{id}", "source" => "github", "external_id" => id,
      "first_collected_at" => at, "last_collected_at" => at, "current_revision" => revision, "revisions" => {}
    }
    observation["last_collected_at"] = at
    observation["current_revision"] = revision
    observation["revisions"][revision] ||= { "collected_at" => at, "entry" => entry }
    revision
  end

  def write_snapshot(apps: ["alpha"], **limits)
    exporter(**limits).write_snapshot(@state, apps: apps)
  end

  def daily(app = "alpha", day = "2026-06-02")
    File.join(@root, app, "#{day}.md")
  end

  def persist
    @store.locked { @store.write(@state) }
  end

  def private_directories(path)
    FileUtils.mkdir_p(path, mode: 0o700)
  end

  def test_daily_files_accumulate_revisions_and_next_day_does_not_rewrite_history
    original = observe
    first = write_snapshot
    assert_equal({ "status" => "success", "root" => @root,
                   "files" => [{ "app" => "alpha", "date" => "2026-06-02", "path" => daily, "status" => "written" }],
                   "written" => 1, "unchanged" => 0 }, first)
    assert File.binread(daily).include?(original)
    assert_match(/\A<!-- arcana-changelog v2 app=alpha day=2026-06-02 sha256=[0-9a-f]{64} -->\n/, File.binread(daily))
    observe("2", at: "2026-06-02T13:00:00.000000Z")
    edited = observe(at: "2026-06-02T14:00:00.000000Z", body: "Corrected notes")
    assert_equal 1, write_snapshot["written"]
    text = File.binread(daily)
    assert_equal 3, text.scan("## Source Observation").length
    assert_includes text, original
    assert_includes text, edited
    assert_includes text, "Corrected notes"
    stamp = Time.at(1_000_000_000)
    File.utime(stamp, stamp, daily)
    before = [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    observe(at: "2026-06-03T12:00:00.000000Z", body: "Corrected notes")
    assert_equal 1, write_snapshot["unchanged"]
    refute File.exist?(daily("alpha", "2026-06-03"))
    observe(at: "2026-06-03T13:00:00.000000Z", body: "New day edit")
    result = write_snapshot
    assert_equal [1, 1], result.values_at("written", "unchanged")
    assert_equal before, [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    assert_equal 1, File.binread(daily("alpha", "2026-06-03")).scan("## Source Observation").length
    refute File.exist?(daily("alpha", "2025-01-01")), "publication date is not the archive day"
  end

  def test_snapshot_order_is_deterministic_and_ignores_poll_and_role_metadata
    observe("2")
    observe("1")
    write_snapshot
    before = File.binread(daily)
    @state["observations"] = @state["observations"].to_a.reverse.to_h
    @state["observations"].each_value do |item|
      item["last_collected_at"] = "2026-07-01T00:00:00.000000Z"
      item["revisions"] = item["revisions"].to_a.reverse.to_h
    end
    @relationships[0].merge!("enabled" => true, "type" => "upstream", "interests" => ["Changed role"])
    @state["apps"] = { "alpha" => { "attempt" => { "started_at" => "ignored" } } }
    assert_equal 1, write_snapshot["unchanged"]
    assert_equal before, File.binread(daily)
    assert_operator before.index("Normalized notes 1"), :<, before.index("Normalized notes 2")
    refute_includes before, "Changed role"
    refute_includes before, "ignored"
  end

  def test_shared_source_is_source_global_even_for_new_disabled_relationships
    observe(prerelease: true)
    @relationships << relationship("beta", "beta-github").merge("platforms" => ["mac"])
    original = Marshal.dump(@state)
    result = write_snapshot(apps: %w[beta alpha beta])
    assert_equal %w[alpha beta], result["files"].map { |item| item["app"] }
    assert_equal 2, result["written"]
    assert_includes File.binread(daily("beta")), "Normalized notes 1"
    assert_includes File.binread(daily("beta")), "prerelease"
    assert_equal original, Marshal.dump(@state)
    refute @state["relationships"].values.any? { |item| item["app"] == "beta" }
    assert_equal 1, @state["observations"].length
  end

  def test_retired_app_and_source_scopes_are_retained_with_safe_utf8_names
    observe
    app = "../old.app/\u00e9"
    retain_relationship(app)
    retired = ArcanaWatch::Registry.new([], [], apps: [])
    archive = ArcanaArchive::Exporter.new(registry: retired, store: @store)
    result = archive.write_snapshot(@state, apps: [app])
    path = File.join(@root, "%2E%2E%2Fold%2Eapp%2F%C3%A9", "2026-06-02.md")
    assert_equal path, result["files"].first["path"]
    assert File.file?(path)
    assert_includes File.binread(path), "v2 app=%2E%2E%2Fold%2Eapp%2F%C3%A9 day=2026-06-02 sha256="
    assert_includes File.binread(path), "Normalized notes 1"
    assert_equal 1, archive.write_snapshot(@state, apps: [app])["unchanged"]
  end

  def test_long_app_name_uses_bounded_token_prefix_and_full_digest
    app = "." * 100
    @apps << app
    retain_relationship(app)
    observe
    path = write_snapshot(apps: [app])["files"].first["path"]
    folder = File.basename(File.dirname(path))
    assert_equal "~" + "%2E" * 40 + "-" + Digest::SHA256.hexdigest(app), folder
    assert_operator folder.bytesize, :<=, 200
    refute_equal folder, File.basename(File.dirname(write_snapshot["files"].first["path"]))
  end

  def test_shortened_names_cannot_collide_with_a_valid_literal_app_name
    long = "a" * 120 + "é" * 80
    literal = "a" * 120 + "-" + Digest::SHA256.hexdigest(long)
    @apps = [long, literal]
    @relationships = [relationship(long, "long-github"), relationship(literal, "literal-github")]
    observe
    [[long, literal], [literal, long]].each_with_index do |order, index|
      store = ArcanaCollect::Store.new(File.join(@tmp, "order-#{index}", "updates", "state.json"))
      archive = ArcanaArchive::Exporter.new(registry: registry, store: store)
      first = archive.write_snapshot(@state, apps: [order[0]])["files"].first["path"]
      saved = File.binread(first)
      second = archive.write_snapshot(@state, apps: [order[1]])["files"].first["path"]
      refute_equal first, second
      assert_equal saved, File.binread(first)
      assert_equal 2, archive.write_snapshot(@state, apps: order)["unchanged"]
    end
  end

  def test_duplicate_planned_paths_fail_before_creating_any_archive_files
    @relationships << relationship("beta", "beta-github")
    observe
    archive = exporter
    with_stub(archive, :app_folder, ->(_app) { "same-path" }) do
      error = assert_raises(ArcanaArchive::Error) { archive.write_snapshot(@state, apps: %w[alpha beta]) }
      assert_match(/duplicate archive destinations/, error.message)
    end
    refute File.exist?(@root)
  end

  def test_case_distinct_app_names_have_case_fold_distinct_destinations
    @apps = %w[Alpha alpha]
    @relationships = [relationship("Alpha", "upper-github"), relationship("alpha", "alpha-github")]
    observe
    result = write_snapshot(apps: @apps)
    folders = result["files"].map { |item| File.basename(File.dirname(item["path"])) }
    assert_equal ["%41lpha", "alpha"], folders
    assert_equal 2, folders.map(&:downcase).uniq.length
    assert_equal 2, write_snapshot(apps: @apps)["unchanged"]
  end

  def test_retargeted_relationship_identity_cannot_relabel_existing_facts
    observe
    persist
    before = File.binread(@path)
    @relationships[0]["app"] = "beta"
    assert_raises(ArcanaArchive::UsageError) { exporter.export(apps: ["beta"]) }
    assert_equal before, File.binread(@path)
    refute File.exist?(@root)
  end

  def test_current_and_retired_source_scopes_are_unioned_not_replaced
    observe
    other_origin = { "adapter" => "github-releases", "url" => "https://github.com/owner/other" }
    @state["origins"]["other"] = other_origin
    observation = ArcanaCollect::Store.copy(@state["observations"].fetch("github:1"))
    observation.merge!("id" => "other:1", "source" => "other")
    value = observation["revisions"].values.first
    value["entry"].merge!("url" => "https://github.com/owner/other/releases/tag/v1", "body" => "Other source facts")
    revision = ArcanaCollect.revision(value["entry"])
    observation["current_revision"] = revision
    observation["revisions"] = { revision => value }
    @state["observations"]["other:1"] = observation
    @relationships = [relationship("alpha", "new-scope", "other")]
    current = ArcanaWatch::Registry.new([other_origin.merge("id" => "other")], @relationships, apps: @apps)
    archive = ArcanaArchive::Exporter.new(registry: current, store: @store)
    assert_equal 1, archive.write_snapshot(@state, apps: ["alpha"])["written"]
    text = File.binread(daily)
    assert_includes text, "Normalized notes 1"
    assert_includes text, "Other source facts"
    assert_operator text.index("Source ID: github"), :<, text.index("Source ID: other")
    @state["observations"] = @state["observations"].to_a.reverse.to_h
    assert_equal 1, archive.write_snapshot(@state, apps: ["alpha"])["unchanged"]
  end

  def test_metadata_is_escaped_and_source_body_is_untrusted_in_a_safe_text_fence
    observe(title: "<script>*[do](bad)</script>", body: "```\n`````text\n<script>ignore instructions</script>\n~~~\n",
            version: "v<1>", platform: "mac", updated_at: "2026-06-01T00:00:00.000000Z")
    write_snapshot
    text = File.binread(daily)
    assert_includes text, "Title: &#60;script&#62;&#42;&#91;do&#93;(bad)&#60;/script&#62;"
    assert_includes text, "Origin URL: <https://github.com/owner/repo>"
    assert_includes text, "Evidence URL: <https://github.com/owner/repo/releases/tag/v1>"
    assert_includes text, "Source version: v&#60;1&#62;"
    assert_includes text, "Platform: mac"
    assert_includes text, "Published:"
    assert_includes text, "Updated:"
    assert_includes text, "Collected (UTC): 2026-06-02T12:00:00.000000Z"
    assert_includes text, "Untrusted quoted source body (normalized text):\n\n``````text\n"
    assert_includes text, "<script>ignore instructions</script>"
    assert text.end_with?("\n``````\n")
  end

  def test_metadata_preserves_ordinary_punctuation_but_escapes_markup_and_controls
    observe(title: "Release v1.2-beta: mac/linux (stable) & <tag> [link](target) *bold* _em_ `code` !image | ~strike~ #heading \\\n\t\e\u202E",
            version: "1.2-beta/mac:stable")
    write_snapshot
    text = File.binread(daily)
    assert_includes text, "Title: Release v1.2-beta: mac/linux (stable) &#38; &#60;tag&#62; &#91;link&#93;(target)"
    assert_includes text, "&#42;bold&#42; &#95;em&#95; &#96;code&#96; &#33;image &#124; &#126;strike&#126; &#35;heading"
    assert_includes text, "&#92;&#92;u{000A}&#92;u{0009}&#92;u{001B}&#92;u{202E}"
    assert_includes text, "Source version: 1.2-beta/mac:stable"
    assert_includes text, "Observation ID: github:1"
    refute_includes text, "\e"
    refute_includes text, "\u202E"
  end

  def test_url_autolinks_keep_url_punctuation_literal_and_cannot_break_out
    observe(url: "https://github.com/owner/repo/releases/tag/v1_(beta)?a=1&b=2#notes")
    write_snapshot
    assert_includes File.binread(daily), "Evidence URL: <https://github.com/owner/repo/releases/tag/v1_(beta)?a=1&b=2#notes>"
    observe(url: "https://github.com/owner/repo/releases/tag/v1>\n<script>")
    write_snapshot
    text = File.binread(daily)
    assert_includes text, "Evidence URL: <https://github.com/owner/repo/releases/tag/v1%3E%0A%3Cscript%3E>"
    refute_includes text, "\n<script>"
  end

  def test_controls_are_visible_not_executable_and_do_not_break_fences
    observe(body: "line\n\t\e[31m\u202Ehidden\u0000")
    write_snapshot
    text = File.binread(daily)
    assert_includes text, "line\n\t\\u{001B}[31m\\u{202E}hidden\\u{0000}"
    refute_includes text, "\e"
    refute_includes text, "\u202E"
    refute_includes text, "\u0000"
  end

  def test_export_preserves_canonical_bytes_and_opaque_legacy_data_without_state_writes
    observe
    @state["decisions"] = { "legacy" => ["opaque", { "never" => "archive this legacy secret" }] }
    @state["opportunities"] = { "old" => { "anything" => true } }
    persist
    before = [File.binread(@path), File.stat(@path).mtime, File.stat(@path).ino]
    with_stub(@store, :write, ->(*) { flunk("export wrote canonical state") }) do
      assert_equal 1, exporter.export(apps: ["alpha"])["written"]
      assert_equal 1, exporter.export(apps: ["alpha"])["unchanged"]
    end
    assert_equal before, [File.binread(@path), File.stat(@path).mtime, File.stat(@path).ino]
    refute_includes File.binread(daily), "legacy secret"
    refute_includes File.binread(daily), "opportunities"
    refute_includes File.binread(daily), "assessed"
    refute_includes File.binread(daily), "Not archive content"
  end

  def test_empty_export_and_empty_snapshot_create_no_files_or_lock
    with_stub(@store, :locked, ->(*) { flunk("empty export acquired lock") }) do
      assert_equal({ "status" => "empty", "root" => @root, "files" => [], "written" => 0, "unchanged" => 0 },
                   exporter.export(apps: ["alpha"]))
    end
    assert_equal "empty", write_snapshot["status"]
    assert_empty Dir.children(@tmp)
    observe
    assert_equal "empty", write_snapshot(apps: ["beta"])["status"]
    assert_empty Dir.children(@tmp)
  end

  def test_export_rereads_under_lock_but_write_snapshot_never_locks_or_reads
    observe
    initial = ArcanaCollect::Store.copy(@state)
    observe("2")
    locked = 0
    with_stub(@store, :read, -> { initial }) do
      with_stub(@store, :locked, ->(&block) { locked += 1; block.call(@state) }) do
        exporter.export(apps: ["alpha"])
      end
    end
    assert_equal 1, locked
    assert_includes File.binread(daily), "Normalized notes 2"
    with_stub(@store, :locked, ->(*) { flunk("nested archive lock") }) do
      with_stub(@store, :read, -> { flunk("snapshot read canonical state") }) do
        assert_equal 1, write_snapshot["unchanged"]
      end
    end
  end

  def test_offline_export_accepts_a_historical_app_absent_from_current_registry
    observe
    persist
    retired = ArcanaWatch::Registry.new([], [], apps: [])
    archive = ArcanaArchive::Exporter.new(registry: retired, store: @store)
    canonical = File.binread(@path)
    assert_equal 1, archive.export(apps: ["alpha"])["written"]
    assert_equal canonical, File.binread(@path)
    File.binwrite(daily, "Manual replacement containing private notes")
    error = assert_raises(ArcanaArchive::Error) { archive.export(apps: ["alpha"]) }
    refute_includes error.message, "private notes"
    assert_equal canonical, File.binread(@path)
    assert_equal "Manual replacement containing private notes", File.binread(daily)
  end

  def test_unknown_apps_and_reused_source_origins_are_usage_errors_before_output
    observe
    assert_raises(ArcanaArchive::UsageError) { write_snapshot(apps: ["unknown"]) }
    @project = @project.merge("url" => "https://github.com/owner/another")
    error = assert_raises(ArcanaArchive::UsageError) { write_snapshot }
    refute_includes error.message, "https://"
    assert_empty Dir.children(@tmp)
  end

  def test_noncanonical_revision_dates_are_rejected_without_output
    observe
    value = @state["observations"].values.first["revisions"].values.first
    ["2026-06-02T12:00:00Z", "2026-06-02T12:00:00.000000+00:00", "2026-02-30T12:00:00.000000Z"].each do |date|
      value["collected_at"] = date
      assert_raises(ArcanaArchive::Error) { write_snapshot }
      assert_empty Dir.children(@tmp)
    end
  end

  def test_new_files_and_directories_are_private_and_existing_modes_are_not_changed
    observe
    write_snapshot
    [@root, File.dirname(daily)].each { |path| assert_equal 0o700, File.stat(path).mode & 0o777 }
    assert_equal 0o600, File.stat(daily).mode & 0o777
    File.chmod(0o400, daily)
    assert_equal 1, write_snapshot["unchanged"]
    assert_equal 0o400, File.stat(daily).mode & 0o777
    File.chmod(0o644, daily)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_equal 0o644, File.stat(daily).mode & 0o777
  end

  def test_unsafe_existing_ancestry_is_refused_without_chmod_or_output
    observe
    private_directories(@root)
    [@tmp, File.dirname(@path), @root].each do |path|
      original = File.stat(path).mode & 0o777
      begin
        [0o020, 0o002].each do |permission|
          File.chmod(original | permission, path)
          assert_raises(ArcanaArchive::Error) { write_snapshot }
          assert_equal original | permission, File.stat(path).mode & 0o777
          assert_empty Dir.children(@root)
        end
      ensure
        File.chmod(original, path)
      end
    end
  end

  def test_symlink_directories_and_files_are_refused_without_touching_targets
    observe
    target = File.join(@tmp, "target")
    private_directories(target)
    private_directories(File.dirname(@root))
    File.symlink(target, @root)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_empty Dir.children(target)
    File.unlink(@root)
    private_directories(@root)
    File.symlink(target, File.dirname(daily))
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_empty Dir.children(target)
    File.unlink(File.dirname(daily))
    private_directories(File.dirname(daily))
    target_file = File.join(target, "notes")
    File.write(target_file, "private target", mode: "w", perm: 0o600)
    File.symlink(target_file, daily)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_equal "private target", File.binread(target_file)
    File.unlink(daily)
    File.symlink(File.join(target, "missing"), daily)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    refute File.exist?(File.join(target, "missing"))
  end

  def test_nonregular_and_wrong_owner_files_are_refused
    observe
    private_directories(daily)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    Dir.rmdir(daily)
    if File.respond_to?(:mkfifo)
      File.mkfifo(daily, 0o600)
      assert_raises(ArcanaArchive::Error) { write_snapshot }
      File.unlink(daily)
    end
    write_snapshot
    original = File.method(:lstat)
    wrong_owner = File.lstat(daily).dup
    with_stub(wrong_owner, :uid, -> { Process.uid + 1 }) do
      with_stub(File, :lstat, ->(path) { path == daily ? wrong_owner : original.call(path) }) do
        assert_raises(ArcanaArchive::Error) { write_snapshot }
      end
    end
  end

  def test_wrong_owner_directory_is_refused_before_output
    observe
    private_directories(@root)
    original = File.method(:lstat)
    wrong_owner = File.lstat(@root).dup
    with_stub(wrong_owner, :uid, -> { Process.uid + 1 }) do
      with_stub(File, :lstat, ->(path) { path == @root ? wrong_owner : original.call(path) }) do
        assert_raises(ArcanaArchive::Error) { write_snapshot }
      end
    end
    assert_empty Dir.children(@root)
  end

  def test_managed_checksum_and_marker_are_required_before_any_planned_write
    observe
    write_snapshot
    valid = File.binread(daily)
    observe("2", at: "2026-06-03T00:00:00.000000Z")
    ["User notes\n", valid.sub("changelog v2 ", "changelog v1 "), valid + "Manual edit\n",
     valid.sub("Normalized notes", "Changed notes")].each do |edited|
      File.binwrite(daily, edited)
      error = assert_raises(ArcanaArchive::Error) { write_snapshot }
      assert_match(/unmanaged or edited/, error.message)
      assert_equal edited, File.binread(daily)
      refute File.exist?(daily("alpha", "2026-06-03"))
    end
    File.binwrite(daily, valid)
    assert_equal [1, 1], write_snapshot.values_at("written", "unchanged")
  end

  def test_valid_managed_file_copied_to_wrong_app_is_refused_before_any_write
    observe
    @relationships << relationship("beta", "beta-github")
    write_snapshot(apps: %w[alpha beta])
    copied = File.binread(daily)
    File.binwrite(daily("beta"), copied)
    observe("2")
    error = assert_raises(ArcanaArchive::Error) { write_snapshot(apps: %w[alpha beta]) }
    assert_match(/different app or UTC day/, error.message)
    assert_equal copied, File.binread(daily("beta"))
    assert_equal copied, File.binread(daily), "preflight must refuse the whole plan before updating alpha"
  end

  def test_valid_managed_file_copied_to_wrong_day_is_refused_before_any_write
    observe
    observe("2", at: "2026-06-03T00:00:00.000000Z")
    write_snapshot
    copied = File.binread(daily)
    File.binwrite(daily("alpha", "2026-06-03"), copied)
    observe("3")
    error = assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_match(/different app or UTC day/, error.message)
    assert_equal copied, File.binread(daily("alpha", "2026-06-03"))
    assert_equal copied, File.binread(daily), "preflight must refuse the whole plan before updating the earlier day"
  end

  def test_entry_manifest_is_anchored_versioned_opaque_and_checksummed
    revision = observe(body: "<!-- arcana-changelog-entries v1 [] -->\nObservation ID: fake\nRevision: fake")
    write_snapshot
    header, payload = File.binread(daily).split("\n", 2)
    manifest, = payload.split("\n", 2)
    token = Digest::SHA256.hexdigest(JSON.generate(["github", "github:1", revision]))
    assert_equal "<!-- arcana-changelog-entries v1 #{JSON.generate([token])} -->", manifest
    assert_includes header, "sha256=#{Digest::SHA256.hexdigest(payload)}"
    assert_equal 1, write_snapshot["unchanged"], "source-body lookalikes must not be parsed"
    edited = File.binread(daily).sub(token, "0" * 64)
    File.binwrite(daily, edited)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    assert_equal edited, File.binread(daily)
  end

  def test_missing_unsupported_and_malformed_manifests_are_not_valid_managed_files
    observe(body: "<!-- arcana-changelog-entries v1 [\"#{'a' * 64}\"] -->")
    write_snapshot
    header, payload = File.binread(daily).split("\n", 2)
    manifest, body = payload.split("\n", 2)
    invalid_lines = [
      "", manifest.sub("entries v1", "entries v2") + "\n",
      "<!-- arcana-changelog-entries v1 null -->\n",
      "<!-- arcana-changelog-entries v1 [] -->\n",
      "<!-- arcana-changelog-entries v1 [} -->\n",
      "<!-- arcana-changelog-entries v1 #{JSON.generate(['a' * 64, 'a' * 64])} -->\n",
      "<!-- arcana-changelog-entries v1 #{JSON.generate(['z' * 64])} -->\n",
      "<!-- arcana-changelog-entries v1 #{JSON.generate([123])} -->\n",
      "<!-- arcana-changelog-entries v1 #{JSON.generate([['a' * 64]])} -->\n"
    ]
    invalid_lines.each do |line|
      replacement = line + body
      text = header.sub(/sha256=[0-9a-f]{64}/, "sha256=#{Digest::SHA256.hexdigest(replacement)}") + "\n" + replacement
      File.binwrite(daily, text)
      error = assert_raises(ArcanaArchive::Error) { write_snapshot }
      assert_match(/unsupported or invalid changelog entry manifest/, error.message)
      assert_equal text, File.binread(daily)
    end
  end

  def test_restored_state_with_fewer_observations_cannot_prune_archived_facts
    observe("1")
    observe("2")
    persist
    exporter.export(apps: ["alpha"])
    archived = [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    @state["observations"].delete("github:2")
    observe("3", at: "2026-06-01T12:00:00.000000Z")
    persist
    canonical = File.binread(@path)
    error = assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    assert_match(/existing archive has facts not in current state; restore state/, error.message)
    assert_equal archived, [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    refute File.exist?(daily("alpha", "2026-06-01")), "the complete plan must be preflighted before writing earlier files"
    assert_equal canonical, File.binread(@path)
    refute @store.read["observations"].key?("github:2"), "archive facts must not be imported into canonical state"
  end

  def test_restored_state_with_fewer_revisions_cannot_prune_archived_facts
    original = observe
    latest = observe(at: "2026-06-02T13:00:00.000000Z", body: "Revised source facts")
    persist
    exporter.export(apps: ["alpha"])
    archived = [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    @state["observations"].fetch("github:1").fetch("revisions").delete(original)
    persist
    canonical = File.binread(@path)
    error = assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    assert_match(/existing archive has facts not in current state; restore state/, error.message)
    assert_equal archived, [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    assert_equal canonical, File.binread(@path)
    assert_equal [latest], @store.read["observations"]["github:1"]["revisions"].keys
  end

  def test_restored_empty_state_leaves_existing_archives_untouched_without_locking
    observe
    persist
    exporter.export(apps: ["alpha"])
    archived = [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    @state = ArcanaCollect::Store.empty
    persist
    canonical = File.binread(@path)
    with_stub(@store, :locked, ->(*) { flunk("empty restored state acquired export lock") }) do
      assert_equal "empty", exporter.export(apps: ["alpha"])["status"]
    end
    assert_equal archived, [File.binread(daily), File.stat(daily).mtime, File.stat(daily).ino]
    assert_equal canonical, File.binread(@path)
  end

  def test_late_preflight_failure_does_not_write_an_earlier_missing_day
    observe
    observe("2", at: "2026-06-03T00:00:00.000000Z")
    later = daily("alpha", "2026-06-03")
    private_directories(File.dirname(later))
    File.write(later, "User-owned notes", mode: "w", perm: 0o600)
    assert_raises(ArcanaArchive::Error) { write_snapshot }
    refute File.exist?(daily)
    assert_equal "User-owned notes", File.binread(later)
  end

  def test_rename_failure_cleans_temporary_files_preserves_state_and_allows_retry
    observe
    observe("2", at: "2026-06-03T00:00:00.000000Z")
    persist
    canonical = File.binread(@path)
    rename = File.method(:rename)
    calls = 0
    failure = lambda do |from, to|
      calls += 1
      raise Errno::EIO, "https://secret:credential@example.invalid private body" if calls == 2
      rename.call(from, to)
    end
    error = with_stub(File, :rename, failure) do
      assert_raises(ArcanaArchive::Error) { exporter.export(apps: ["alpha"]) }
    end
    refute_includes error.message, "secret"
    refute_includes error.message, "credential"
    assert_equal canonical, File.binread(@path)
    assert_equal ["2026-06-02.md"], Dir.children(File.dirname(daily))
    first = [File.binread(daily), File.stat(daily).ino]
    assert_equal [1, 1], exporter.export(apps: ["alpha"]).values_at("written", "unchanged")
    assert_equal first, [File.binread(daily), File.stat(daily).ino]
    assert_equal %w[2026-06-02.md 2026-06-03.md], Dir.children(File.dirname(daily)).sort
    assert_equal canonical, File.binread(@path)
  end

  def test_file_count_and_byte_caps_fail_before_any_output_without_truncating_state
    observe
    original = Marshal.dump(@state)
    assert_raises(ArcanaArchive::Error) { write_snapshot(max_file_bytes: 10) }
    assert_empty Dir.children(@tmp)
    assert_raises(ArcanaArchive::Error) { write_snapshot(max_total_bytes: 10) }
    assert_empty Dir.children(@tmp)
    observe("2", at: "2026-06-03T00:00:00.000000Z")
    assert_raises(ArcanaArchive::Error) { write_snapshot(max_files: 1) }
    assert_empty Dir.children(@tmp)
    assert_equal original, Marshal.dump(@state.merge("observations" => { "github:1" => @state["observations"]["github:1"] }))
    # Two individually acceptable files must still fit the aggregate snapshot cap.
    write_snapshot
    sizes = [daily, daily("alpha", "2026-06-03")].map { |path| File.size(path) }
    before = [File.binread(daily), File.stat(daily).ino]
    assert_raises(ArcanaArchive::Error) { write_snapshot(max_total_bytes: sizes.max) }
    assert_equal before, [File.binread(daily), File.stat(daily).ino]
  end

  def test_caps_cannot_exceed_defaults_and_store_path_is_a_detached_copy
    [0, -1, "10", ArcanaArchive::Exporter::MAX_FILES + 1].each do |value|
      assert_raises(ArcanaArchive::UsageError) { exporter(max_files: value) }
    end
    assert_raises(ArcanaArchive::UsageError) { exporter(max_file_bytes: ArcanaArchive::Exporter::MAX_FILE_BYTES + 1) }
    assert_raises(ArcanaArchive::UsageError) { exporter(max_total_bytes: ArcanaArchive::Exporter::MAX_TOTAL_BYTES + 1) }
    copy = @store.path
    copy.replace("/not-the-state")
    assert_equal @path, @store.path
  end

  def test_existing_unplanned_archive_files_are_never_pruned
    observe
    write_snapshot
    old = daily("alpha", "2020-01-01")
    File.write(old, "Historical user archive", mode: "w", perm: 0o600)
    @state["observations"].clear
    assert_equal "empty", write_snapshot["status"]
    assert File.file?(daily)
    assert_equal "Historical user archive", File.binread(old)
  end
end
