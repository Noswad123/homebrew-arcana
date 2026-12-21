# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/method_stub"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require "timeout"
require_relative "../scripts/arcana-collect"

class ArcanaCollectTest < Minitest::Test
  include ArcanaTestMethodStub
  ROOT = File.expand_path("..", __dir__)
  SCRIPTS = File.join(ROOT, "scripts")
  DAY = 86_400
  JAN_2025 = "2025-01-01T00:00:00.000000Z"

  class FakeAdapters
    attr_reader :calls
    attr_accessor :entries, :failures

    def initialize
      @calls, @entries, @failures = [], {}, {}
    end

    def collect(project, retain_from:, known_ids:, cached_pages:)
      @calls << ArcanaCollect::Store.copy(
        "project" => project, "retain_from" => retain_from,
        "known_ids" => known_ids, "cached_pages" => cached_pages
      )
      raise ArcanaCollect::Error, @failures[project["id"]] if @failures[project["id"]]

      entries = ArcanaCollect::Store.copy(@entries.fetch(project["id"], []))
      note = project["adapter"] == "github-releases" ? ArcanaCollect::Adapters::GITHUB_NOTE : ArcanaCollect::Adapters::REX_NOTE
      notes = [note]
      if entries.any? { |entry| entry["published_at"].nil? || (entry["platform"].nil? && entry["updated_at"].nil?) }
        notes << ArcanaCollect::Adapters::UNDATED_NOTE
      end
      { "entries" => entries, "pages" => {}, "notes" => notes }
    end
  end

  class PageTransport
    attr_reader :calls

    def initialize(responses)
      @responses, @calls = responses, []
    end

    def get(url, headers: {})
      @calls << [url, headers]
      raise "unexpected fixture URL" unless url == "https://api.github.com/repos/owner/repo/releases?per_page=100&page=1"
      @responses.shift || raise("fixture exhausted")
    end
  end

  def setup
    @previous_archive_override = ENV.delete("ARCANA_CHANGELOG_DIR")
    @tmp = Dir.mktmpdir("arcana collect tests ", ENV.fetch("TMPDIR"))
    @path = File.join(@tmp, "state", "arcana", "updates", "state.json")
    @store = ArcanaCollect::Store.new(@path, lock_timeout: 0.15)
    @now = Time.utc(2026, 6, 1, 12, 0, 0)
    @adapters = FakeAdapters.new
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

  def stamp(time = @now)
    time.utc.iso8601(6)
  end

  def relationship(id, app, source, extra = {})
    { "id" => id, "app" => app, "source" => source, "type" => "upstream",
      "rationale" => "Relevant changes", "enabled" => true }.merge(extra)
  end

  def registry
    ArcanaWatch.registry(@data)
  end

  def run_check(apps: ["alpha"], since: nil, clock: nil)
    ArcanaCollect::Collector.new(registry: registry, store: @store, adapters: @adapters,
                                 clock: clock || -> { @now }).check(apps: apps, since: since)
  end

  def entry(id = "1", extra = {})
    value = {
      "external_id" => id, "url" => "https://github.com/owner/repo/releases/tag/v#{id}",
      "title" => "Release #{id}", "body" => "Release notes", "published_at" => stamp(@now - DAY),
      "updated_at" => stamp(@now - DAY), "version" => "v#{id}", "platform" => nil, "prerelease" => false
    }.merge(extra)
    assert_equal ArcanaCollect::Adapters::FIELDS.sort, value.keys.sort
    ArcanaCollect::Adapters.validate_entry!(value, registry.projects.fetch("github"))
    value
  end

  def coverage(state = @store.read, id = "alpha-github")
    saved = state.fetch("relationships").fetch(id)
    saved.fetch("coverage").fetch(saved.fetch("active_generation"))
  end

  def add_rex
    @data["watch"]["projects"] << {
      "id" => "rex", "adapter" => "rex-changelog", "url" => "https://www.superlogical.com/rex/changelog"
    }
    @data["watch"]["relationships"] << relationship("alpha-rex", "alpha", "rex")
  end

  def persist(state)
    @store.locked { @store.write(state) }
  end

  def test_first_run_starts_inclusively_at_january_2025_and_retains_edits_and_undated_entries
    lower = JAN_2025
    ancient = stamp(Time.utc(2024, 12, 31, 23, 59, 59))
    @adapters.entries["github"] = [entry("1"),
                                    entry("2", "published_at" => stamp(Time.utc(2026, 1, 1)),
                                               "updated_at" => stamp(Time.utc(2026, 1, 1))),
                                    entry("3", "published_at" => lower, "updated_at" => lower),
                                    entry("4", "published_at" => ancient, "updated_at" => ancient),
                                    entry("5", "published_at" => ancient, "updated_at" => lower),
                                    entry("6", "published_at" => nil, "updated_at" => nil),
                                    entry("7", "published_at" => stamp(Time.utc(2025, 7, 1)),
                                               "updated_at" => stamp(Time.utc(2025, 7, 1)))]
    result = run_check
    assert_equal "success", result["status"]
    assert_equal lower, @adapters.calls.fetch(0)["retain_from"]
    assert_equal [], @adapters.calls.fetch(0)["known_ids"]
    assert_equal({}, @adapters.calls.fetch(0)["cached_pages"])
    state = @store.read
    assert_equal %w[github:1 github:2 github:3 github:5 github:6 github:7], state["observations"].keys.sort
    assert_equal 1, result["sources"]["github"]["counts"]["undated"]
    assert_includes result["sources"]["github"]["notes"], ArcanaCollect::Adapters::UNDATED_NOTE
    assert_equal lower, result["sources"]["github"]["from"]
    assert_equal({ "required_from" => lower, "intervals" => [[lower, stamp]] }, coverage(state))
    assert_equal [[lower, stamp]], state["sources"]["github"]["intervals"]
    assert_equal stamp, state["apps"]["alpha"]["successful_at"]
    assert_equal state["apps"]["alpha"]["generation"], state["apps"]["alpha"]["successful_generation"]
    assert_equal 0o600, File.stat(@path).mode & 0o777
  end

  def test_repeat_is_idempotent_and_changed_content_preserves_history_and_user_state
    original = entry
    @adapters.entries["github"] = [original]
    run_check
    first = @store.read
    observation = first["observations"].fetch("github:1")
    revision = observation["current_revision"]
    first["decisions"] = { "github:1" => { "status" => "ignored", "note" => "User choice" } }
    first["opportunities"] = { "manual" => { "title" => "Preserve this", "decision" => "later" } }
    persist(first)
    @now += DAY
    result = run_check
    repeated = @store.read["observations"].fetch("github:1")
    assert_equal({ "new" => 0, "changed" => 0, "unchanged" => 1, "undated" => 0 }, result["sources"]["github"]["counts"])
    assert_equal observation["id"], repeated["id"]
    assert_equal observation["first_collected_at"], repeated["first_collected_at"]
    assert_equal observation["revisions"], repeated["revisions"]
    assert_equal stamp, repeated["last_collected_at"]
    assert_equal ["1"], @adapters.calls.last["known_ids"]
    @adapters.entries["github"] = [original.merge("body" => "Corrected release notes")]
    @now += DAY
    result = run_check
    changed = @store.read
    saved = changed["observations"]["github:1"]
    assert_equal 1, result["sources"]["github"]["counts"]["changed"]
    refute_equal revision, saved["current_revision"]
    assert_equal 2, saved["revisions"].length
    assert_equal original, saved["revisions"][revision]["entry"]
    assert_equal first["decisions"], changed["decisions"]
    assert_equal first["opportunities"], changed["opportunities"]
    assert_equal ArcanaCollect::Store::ROOT_KEYS.sort, changed.keys.sort
  end

  def test_real_adapter_cached_future_entry_is_collected_after_restart_and_backfill_requires_fresh_baseline
    first = @now
    release = lambda do |id, time|
      { "id" => id, "draft" => false, "prerelease" => false, "tag_name" => "v#{id}",
        "name" => "Release #{id}", "body" => "Synthetic", "html_url" => "https://github.com/Owner/Repo/releases/tag/v#{id}",
        "published_at" => stamp(time), "updated_at" => stamp(time) }
    end
    entries = [release.call(1, first - 90 * DAY), release.call(2, first + 60), release.call(3, first - DAY)]
    ok = { "status" => 200, "headers" => { "etag" => '"fixture"' }, "body" => JSON.generate(entries) }
    page = "https://api.github.com/repos/owner/repo/releases?per_page=100&page=1"
    unchanged = { "status" => 304, "headers" => { "link" => "<#{page}>; rel=\"first\"" }, "body" => "" }
    transport = PageTransport.new([ok, unchanged, unchanged, ok])
    @adapters = ArcanaCollect::Adapters.new(transport: transport)
    run_check(since: stamp(first - 30 * DAY))
    assert_equal ["github:3"], @store.read["observations"].keys
    cache = @store.read["sources"]["github"]["pages"].fetch(page)
    assert_equal %w[2 3], cache["entries"].map { |item| item["external_id"] }
    @now += 120
    run_check
    assert_equal %w[github:2 github:3], @store.read["observations"].keys.sort
    assert_equal({ "If-None-Match" => '"fixture"' }, transport.calls.last.last)
    old_success = @store.read["sources"]["github"]["successful_at"]
    @now += 120
    lower = stamp(first - 100 * DAY)
    assert_equal "failed", run_check(since: lower)["status"] # unsolicited 304 cannot cover older history
    assert_empty transport.calls.last.last
    assert_equal old_success, @store.read["sources"]["github"]["successful_at"]
    @now += 120
    assert_equal "success", run_check["status"]
    assert_empty transport.calls.last.last
    assert_equal %w[github:1 github:2 github:3], @store.read["observations"].keys.sort
    assert_equal [[lower, stamp]], coverage["intervals"]
  end

  def test_future_publication_and_future_edit_are_deferred_through_run_start
    start = @now
    @adapters.entries["github"] = [entry("1", "published_at" => stamp(start + 1)),
                                    entry("2", "updated_at" => stamp(start + 1)), entry("3")]
    ticks = [start, start + 60, start + 61]
    result = run_check(clock: -> { ticks.shift || flunk("unexpected clock call") })
    assert_equal stamp(start), result["sources"]["github"]["through"]
    assert_equal ["github:3"], @store.read["observations"].keys
    @now = start + 120
    run_check
    assert_equal %w[github:1 github:2 github:3], @store.read["observations"].keys.sort
  end

  def test_incremental_checks_overlap_forty_eight_hours_without_moving_baseline
    first = @now
    run_check
    @now += 5 * DAY
    result = run_check
    assert_equal stamp(first - 2 * DAY), result["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    assert_equal JAN_2025, @store.read["sources"]["github"]["cache_from"]
    assert_equal [[JAN_2025, stamp]], coverage["intervals"]
    assert_equal JAN_2025, coverage["required_from"]
  end

  def test_partial_failure_preserves_app_success_and_retries_sources_independently
    add_rex
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    run_check(apps: %w[alpha beta])
    first = @store.read
    @now += 5 * DAY
    failed_at = stamp
    @adapters.failures["rex"] = "rate limited private-token-must-not-leak"
    result = run_check(apps: %w[alpha beta])
    state = @store.read
    assert_equal "partial", result["status"]
    assert_equal "success", result["apps"]["beta"]["status"]
    assert_equal failed_at, state["apps"]["beta"]["successful_at"]
    assert_equal "partial", state["apps"]["alpha"]["attempt"]["status"]
    assert_equal failed_at, state["apps"]["alpha"]["attempt"]["started_at"]
    assert_equal first["apps"]["alpha"]["successful_at"], state["apps"]["alpha"]["successful_at"]
    assert_equal failed_at, state["sources"]["github"]["successful_at"]
    assert_equal first["sources"]["rex"]["intervals"], state["sources"]["rex"]["intervals"]
    assert_equal first["sources"]["rex"]["successful_at"], state["sources"]["rex"]["successful_at"]
    assert_equal "failed", state["sources"]["rex"]["attempt"]["status"]
    refute_includes JSON.generate(result), "private-token"
    refute_includes File.binread(@path), "private-token"
    @adapters.failures.clear
    @now += DAY
    result = run_check(apps: %w[alpha beta])
    assert_equal "success", result["status"]
    assert_equal stamp(Time.iso8601(failed_at) - 2 * DAY), result["sources"]["github"]["from"]
    assert_equal stamp(Time.iso8601(first["sources"]["rex"]["successful_at"]) - 2 * DAY), result["sources"]["rex"]["from"]
    assert_equal stamp, @store.read["apps"]["alpha"]["successful_at"]
  end

  def test_all_sources_failed_does_not_claim_app_success
    @adapters.failures["github"] = "transport unavailable"
    assert_equal "failed", run_check["status"]
    state = @store.read
    assert_nil state["apps"]["alpha"]["successful_at"]
    assert_nil state["apps"]["alpha"]["successful_generation"]
    assert_equal [], coverage(state)["intervals"]
    assert_equal [], state["sources"]["github"]["intervals"]
    @adapters.failures.clear
    @now += DAY
    assert_equal "success", run_check["status"]
    assert_equal coverage["required_from"], @adapters.calls.last["retain_from"]
  end

  def test_shared_source_fetches_once_but_keeps_independent_app_baselines
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    first = @now
    custom = stamp(first - 30 * DAY)
    run_check(since: custom)
    @now += 10 * DAY
    @adapters.calls.clear
    result = run_check(apps: %w[beta alpha alpha])
    assert_equal "success", result["status"]
    assert_equal 1, @adapters.calls.length
    state = @store.read
    assert_equal custom, coverage(state)["required_from"]
    assert_equal JAN_2025, coverage(state, "beta-github")["required_from"]
    assert_equal [[custom, stamp]], coverage(state)["intervals"]
    assert_equal [[JAN_2025, stamp]], coverage(state, "beta-github")["intervals"]
    assert_equal JAN_2025, result["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    assert_equal %w[alpha beta], state["apps"].keys.sort
  end

  def test_earlier_backfill_extends_coverage_and_later_gap_is_rejected_without_writes
    first = @now
    run_check(since: stamp(first - 30 * DAY))
    @now += 5 * DAY
    lower = stamp(first - 60 * DAY)
    assert_equal "success", run_check(since: lower)["status"]
    assert_equal lower, coverage["required_from"]
    assert_equal [[lower, stamp]], coverage["intervals"]
    before = File.binread(@path)
    calls = @adapters.calls.length
    @now += 5 * DAY
    assert_raises(ArcanaCollect::UsageError) { run_check(since: stamp(@now - DAY)) }
    assert_equal before, File.binread(@path)
    assert_equal calls, @adapters.calls.length
  end

  def test_shared_apps_get_the_same_default_even_when_initialized_on_different_days
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    run_check
    @now += 10 * DAY
    @adapters.calls.clear
    result = run_check(apps: %w[alpha beta])
    assert_equal "success", result["status"]
    assert_equal 1, @adapters.calls.length
    assert_equal JAN_2025, result["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    state = @store.read
    %w[alpha-github beta-github].each do |id|
      assert_equal({ "required_from" => JAN_2025, "intervals" => [[JAN_2025, stamp]] }, coverage(state, id))
    end
  end

  def test_explicit_initial_dates_before_and_after_default_persist_on_normal_checks
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    earlier = stamp(Time.utc(2024, 7, 1))
    later = stamp(Time.utc(2026, 1, 1))
    assert_equal earlier, run_check(since: earlier)["sources"]["github"]["from"]
    assert_equal later, run_check(apps: ["beta"], since: later)["sources"]["github"]["from"]
    first = @now
    @now += 5 * DAY
    @adapters.calls.clear
    result = run_check(apps: %w[alpha beta])
    assert_equal "success", result["status"]
    assert_equal 1, @adapters.calls.length
    assert_equal stamp(first - 2 * DAY), result["sources"]["github"]["from"]
    assert_equal earlier, @adapters.calls.last["retain_from"]
    state = @store.read
    assert_equal({ "required_from" => earlier, "intervals" => [[earlier, stamp]] }, coverage(state))
    assert_equal({ "required_from" => later, "intervals" => [[later, stamp]] }, coverage(state, "beta-github"))
  end

  def test_legacy_baseline_only_widens_explicitly_and_preserves_facts_archives_and_other_scopes
    add_rex
    @data["watch"]["relationships"] << relationship("beta-github", "beta", "github")
    first = @now
    legacy = stamp(first - 30 * DAY)
    original = entry
    old = entry("2", "published_at" => JAN_2025, "updated_at" => JAN_2025)
    @adapters.entries["github"] = [original, old]
    initial = run_check(apps: %w[alpha beta], since: legacy)
    assert_equal "success", initial["status"]
    assert_equal ["github:1"], @store.read["observations"].keys
    archives = initial.fetch("archive").fetch("files").to_h { |file| [file.fetch("path"), File.binread(file.fetch("path"))] }
    refute_empty archives
    seeded = @store.read
    @data["watch"]["relationships"].find { |item| item["id"] == "alpha-rex" }["enabled"] = false
    @adapters.entries["github"] = [original.merge("body" => "Corrected legacy notes"), old]
    @now += 5 * DAY
    polled = run_check
    assert_equal "success", polled["status"]
    assert_equal stamp(first - 2 * DAY), polled["sources"]["github"]["from"]
    assert_equal legacy, @adapters.calls.last["retain_from"]
    before = @store.read
    assert_equal legacy, coverage(before)["required_from"]
    assert_equal ["github:1"], before["observations"].keys
    assert_equal 2, before["observations"]["github:1"]["revisions"].length
    old_success = before["sources"]["github"]["successful_at"]
    @now += DAY
    backfilled = run_check(since: JAN_2025)
    assert_equal "success", backfilled["status"]
    assert_equal JAN_2025, backfilled["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    widened = @store.read
    assert_equal %w[github:1 github:2], widened["observations"].keys.sort
    %w[id first_collected_at current_revision revisions].each do |key|
      assert_equal before["observations"]["github:1"][key], widened["observations"]["github:1"][key]
    end
    assert_equal({ "required_from" => JAN_2025, "intervals" => [[JAN_2025, stamp]] }, coverage(widened))
    assert_equal [[JAN_2025, stamp]], widened["sources"]["github"]["intervals"]
    assert_operator widened["sources"]["github"]["successful_at"], :>, old_success
    assert_equal before["apps"]["alpha"]["successful_generation"], widened["apps"]["alpha"]["successful_generation"]
    assert_equal stamp, widened["apps"]["alpha"]["successful_at"]
    backfill_time = @now
    @now += 5 * DAY
    resumed = run_check
    assert_equal "success", resumed["status"]
    assert_equal stamp(backfill_time - 2 * DAY), resumed["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    final = @store.read
    assert_equal JAN_2025, coverage(final)["required_from"]
    assert_equal JAN_2025, final["sources"]["github"]["cache_from"]
    assert_equal seeded["apps"]["beta"], final["apps"]["beta"]
    %w[beta-github alpha-rex].each do |id|
      assert_equal seeded["relationships"][id], final["relationships"][id]
    end
    assert_equal seeded["sources"]["rex"], final["sources"]["rex"]
    archives.each { |path, text| assert_equal text, File.binread(path) }
  end

  def test_failed_explicit_january_backfill_of_legacy_state_retries_january_without_losing_success
    first = @now
    legacy = stamp(first - 30 * DAY)
    @adapters.entries["github"] = [entry]
    run_check(since: legacy)
    before = @store.read
    @now += 5 * DAY
    @adapters.failures["github"] = "source deadline exceeded"
    failed = run_check(since: JAN_2025)
    assert_equal "failed", failed["status"]
    assert_equal JAN_2025, failed["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    state = @store.read
    assert_equal JAN_2025, coverage(state)["required_from"]
    assert_equal coverage(before)["intervals"], coverage(state)["intervals"]
    assert_equal before["observations"], state["observations"]
    %w[successful_at intervals cache_from pages].each do |key|
      assert_equal before["sources"]["github"][key], state["sources"]["github"][key]
    end
    %w[successful_at successful_generation].each do |key|
      assert_equal before["apps"]["alpha"][key], state["apps"]["alpha"][key]
    end
    @adapters.failures.clear
    @now += DAY
    retried = run_check
    assert_equal "success", retried["status"]
    assert_equal JAN_2025, retried["sources"]["github"]["from"]
    assert_equal JAN_2025, @adapters.calls.last["retain_from"]
    assert_equal({ "required_from" => JAN_2025, "intervals" => [[JAN_2025, stamp]] }, coverage)
  end

  def test_failed_earlier_backfill_normal_retry_resumes_required_lower_bound_not_high_water
    first = @now
    run_check(since: stamp(first - 30 * DAY))
    old_intervals = coverage["intervals"]
    @now += 5 * DAY
    lower = stamp(first - 90 * DAY)
    @adapters.failures["github"] = "source deadline exceeded"
    assert_equal "failed", run_check(since: lower)["status"]
    assert_equal lower, coverage["required_from"]
    assert_equal old_intervals, coverage["intervals"]
    @now += DAY
    before = File.binread(@path)
    assert_raises(ArcanaCollect::UsageError) { run_check(since: stamp(first - DAY)) }
    assert_equal before, File.binread(@path)
    @adapters.failures.clear
    result = run_check
    assert_equal lower, result["sources"]["github"]["from"]
    assert_equal lower, @adapters.calls.last["retain_from"]
    assert_equal [[lower, stamp]], coverage["intervals"]
    assert_equal "success", result["status"]
  end

  def test_channel_and_platform_changes_create_generations_without_reusing_checkpoints
    add_rex
    run_check(since: stamp(@now - 30 * DAY))
    previous = @store.read
    old_github = previous["relationships"]["alpha-github"]["active_generation"]
    old_rex = previous["relationships"]["alpha-rex"]["active_generation"]
    @now += 10 * DAY
    @data["watch"]["relationships"][0]["channels"] = ["stable"]
    @data["watch"]["relationships"][1]["platforms"] = ["mac"]
    @adapters.failures["rex"] = "unavailable"
    result = run_check
    state = @store.read
    refute_equal old_github, state["relationships"]["alpha-github"]["active_generation"]
    refute_equal old_rex, state["relationships"]["alpha-rex"]["active_generation"]
    assert_equal previous["relationships"]["alpha-github"]["coverage"][old_github], state["relationships"]["alpha-github"]["coverage"][old_github]
    assert_equal previous["relationships"]["alpha-rex"]["coverage"][old_rex], state["relationships"]["alpha-rex"]["coverage"][old_rex]
    assert_equal JAN_2025, result["sources"]["github"]["from"]
    assert_equal JAN_2025, coverage(state)["required_from"]
    assert_equal [[JAN_2025, stamp]], coverage(state)["intervals"]
    assert_equal JAN_2025, coverage(state, "alpha-rex")["required_from"]
    assert_equal [], coverage(state, "alpha-rex")["intervals"]
    assert_equal "partial", result["status"]
    refute_equal state["apps"]["alpha"]["generation"], state["apps"]["alpha"]["successful_generation"]
  end

  def test_changed_source_origin_and_retargeted_relationships_preserve_state_bytes
    add_rex
    run_check
    original = ArcanaCollect::Store.copy(@data)
    before = File.binread(@path)
    changes = [
      -> { @data["watch"]["projects"][0]["url"] = "https://github.com/owner/other" },
      -> {
        @data["watch"]["projects"].pop
        @data["watch"]["relationships"].pop
        @data["watch"]["projects"][0].merge!("adapter" => "rex-changelog", "url" => ArcanaCollect::Adapters::REX_URL)
      },
      -> { @data["watch"]["relationships"][0]["app"] = "beta" },
      -> {
        @data["watch"]["relationships"].pop
        @data["watch"]["relationships"][0]["source"] = "rex"
        @data["watch"]["projects"].shift
      }
    ]
    calls = @adapters.calls.length
    changes.each do |change|
      @data = ArcanaCollect::Store.copy(original)
      change.call
      assert_raises(ArcanaCollect::UsageError) { run_check }
      assert_equal before, File.binread(@path)
      assert_equal calls, @adapters.calls.length
    end
  end

  def test_retired_source_id_cannot_be_reused_for_another_origin
    run_check
    add_rex
    @data["watch"]["projects"].shift
    @data["watch"]["relationships"].shift
    @now += DAY
    run_check
    assert @store.read["origins"].key?("github")
    before = File.binread(@path)
    @data["watch"]["projects"] << { "id" => "github", "adapter" => "github-releases", "url" => "https://github.com/other/repo" }
    @data["watch"]["relationships"] << relationship("beta-new", "beta", "github")
    assert_raises(ArcanaCollect::UsageError) { run_check(apps: ["beta"]) }
    assert_equal before, File.binread(@path)
  end

  def test_disabled_sources_do_not_call_adapter_clock_or_create_state
    @data["watch"]["relationships"][0]["enabled"] = false
    result = run_check(clock: -> { flunk("disabled collection consulted clock") })
    assert_equal "disabled", result["status"]
    assert_equal [], @adapters.calls
    refute File.exist?(File.join(@tmp, "state"))
    %w[unknown alpha-command alpha-alias].each do |app|
      assert_raises(ArcanaCollect::UsageError) { run_check(apps: [app]) }
    end
    refute File.exist?(File.join(@tmp, "state"))
  end

  def test_clock_regression_preflight_preserves_bytes_and_does_not_fetch
    run_check
    before = File.binread(@path)
    @now -= 1
    calls = @adapters.calls.length
    assert_raises(ArcanaCollect::StateError) { run_check }
    assert_equal before, File.binread(@path)
    assert_equal calls, @adapters.calls.length
  end

  def test_clock_regression_during_fetch_fails_without_evidence_or_coverage
    @adapters.entries["github"] = [entry]
    ticks = [@now, @now - 1, @now - 2, @now - 3]
    result = run_check(clock: -> { ticks.shift || flunk("unexpected clock call") })
    assert_equal "failed", result["status"]
    state = @store.read
    assert_equal({}, state["observations"])
    assert_equal [], coverage(state)["intervals"]
    assert_equal [], state["sources"]["github"]["intervals"]
    assert_nil state["sources"]["github"]["successful_at"]
    assert_match(/clock moved backward/, state["sources"]["github"]["attempt"]["error"])
  end

  def test_future_since_is_rejected_before_fetch_or_state_commit
    assert_raises(ArcanaCollect::UsageError) { run_check(since: stamp(@now + 1)) }
    assert_equal [], @adapters.calls
    refute File.exist?(@path)
  end

  def test_undated_entries_are_retained_with_explicit_coverage_limitation
    @adapters.entries["github"] = [entry("1", "published_at" => nil, "updated_at" => nil, "version" => nil)]
    result = run_check
    assert_equal 1, result["sources"]["github"]["counts"]["undated"]
    assert_includes result["sources"]["github"]["notes"], ArcanaCollect::Adapters::UNDATED_NOTE
    state = @store.read
    assert_equal ["github:1"], state["observations"].keys
    assert_includes state["sources"]["github"]["notes"], ArcanaCollect::Adapters::UNDATED_NOTE
    assert_equal JAN_2025, coverage(state)["required_from"]
  end

  def test_channel_and_platform_filters_exclude_nonmatching_new_entries
    add_rex
    @data["watch"]["relationships"][0]["channels"] = ["stable"]
    @data["watch"]["relationships"][1]["platforms"] = ["mac"]
    @adapters.entries["github"] = [entry("1"), entry("2", "prerelease" => true)]
    @adapters.entries["rex"] = %w[mac windows].map do |platform|
      { "external_id" => "#{platform}-1", "url" => "#{ArcanaCollect::Adapters::REX_URL}##{platform}-1",
        "title" => "Release", "body" => "Notes", "published_at" => stamp(@now - DAY),
        "updated_at" => nil, "version" => "1", "platform" => platform, "prerelease" => false }
    end
    @adapters.entries["rex"].each { |value| ArcanaCollect::Adapters.validate_entry!(value, registry.projects["rex"]) }
    run_check
    assert_equal %w[github:1 rex:mac-1], @store.read["observations"].keys.sort
  end

  def test_invalid_json_unknown_version_duplicate_keys_and_invalid_state_are_preserved
    FileUtils.mkdir_p(File.dirname(@path))
    invalid = ArcanaCollect::Store.empty
    invalid["unexpected"] = true
    nested_duplicate = JSON.generate(ArcanaCollect::Store.empty).sub('"decisions":{}', '"decisions":{"same":1,"same":2}')
    ["{", '{"version":1,"version":1}', nested_duplicate, JSON.generate(ArcanaCollect::Store.empty.merge("version" => 2)),
     JSON.generate(invalid), JSON.generate(ArcanaCollect::Store.empty.merge("sources" => []))].each do |text|
      File.binwrite(@path, text)
      File.chmod(0o600, @path)
      assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("invalid state yielded") } }
      assert_equal text, File.binread(@path)
      refute File.exist?(File.join(File.dirname(@path), "write.lock"))
    end
  end

  def test_empty_and_copy_are_detached_and_active_collection_does_not_touch_selection_state
    empty = ArcanaCollect::Store.empty
    copied = ArcanaCollect::Store.copy(empty)
    copied["decisions"]["manual"] = { "status" => "later" }
    assert_equal({}, empty["decisions"])
    assert_equal({}, ArcanaCollect::Store.empty["decisions"])
    selection = File.join(@tmp, "state", "arcana", "sources.json")
    FileUtils.mkdir_p(File.dirname(selection))
    File.write(selection, '{"version":1,"selections":{"alpha":"dev"}}')
    before = [File.binread(selection), File.stat(selection).ino, File.stat(selection).mtime]
    @adapters.entries["github"] = [entry]
    run_check
    assert_equal before, [File.binread(selection), File.stat(selection).ino, File.stat(selection).mtime]
  end

  def test_noncanonical_timestamps_and_inconsistent_revisions_are_rejected_without_replacement
    @adapters.entries["github"] = [entry]
    run_check
    valid = @store.read
    before = File.binread(@path)
    invalid = ArcanaCollect::Store.copy(valid)
    invalid["sources"]["github"]["successful_at"] = @now.iso8601
    assert_raises(ArcanaCollect::StateError) { persist(invalid) }
    assert_equal before, File.binread(@path)
    invalid = ArcanaCollect::Store.copy(valid)
    observation = invalid["observations"]["github:1"]
    observation["revisions"][observation["current_revision"]]["entry"]["body"] = "Tampered"
    assert_raises(ArcanaCollect::StateError) { persist(invalid) }
    assert_equal before, File.binread(@path)
    assert_equal "2026-06-01T10:00:00.123456Z", ArcanaCollect.parse_since("2026-06-01T12:00:00.123456+02:00")
    assert_equal "2026-06-01T00:00:00.000000Z", ArcanaCollect.parse_since("2026-06-01")
  end

  def test_state_and_lock_symlinks_are_rejected_without_touching_target
    FileUtils.mkdir_p(File.dirname(@path))
    target = File.join(@tmp, "target.json")
    text = JSON.generate(ArcanaCollect::Store.empty)
    File.write(target, text)
    File.symlink(target, @path)
    assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("symlink state yielded") } }
    assert_raises(ArcanaCollect::StateError) { @store.write(ArcanaCollect::Store.empty) }
    assert File.symlink?(@path)
    assert_equal text, File.binread(target)
    File.unlink(@path)
    lock = File.join(File.dirname(@path), "write.lock")
    File.symlink(target, lock)
    assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("symlink lock yielded") } }
    assert File.symlink?(lock)
    assert_equal text, File.binread(target)
  end

  def test_fifo_state_and_lock_are_rejected_without_blocking
    skip "File.mkfifo is unavailable" unless File.respond_to?(:mkfifo)
    FileUtils.mkdir_p(File.dirname(@path))
    [@path, File.join(File.dirname(@path), "write.lock")].each do |path|
      File.mkfifo(path, 0o600)
      Timeout.timeout(2) do
        assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("FIFO yielded") } }
      end
      assert File.lstat(path).pipe?
      File.unlink(path)
    end
  end

  def test_busy_lock_has_bounded_wait_and_preserves_state
    persist(ArcanaCollect::Store.empty)
    before = File.binread(@path)
    File.open(File.join(File.dirname(@path), "write.lock"), "r+") do |lock|
      lock.flock(File::LOCK_EX)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = Timeout.timeout(2) do
        assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("busy lock yielded") } }
      end
      assert_match(/busy/, error.message)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 2
    end
    assert_equal before, File.binread(@path)
  end

  def test_writable_state_directories_or_ancestors_are_rejected_before_fetch
    FileUtils.mkdir_p(File.dirname(@path))
    [File.join(@tmp, "state"), File.join(@tmp, "state/arcana"), File.dirname(@path), @tmp].each do |directory|
      original = File.stat(directory).mode & 0o777
      begin
        [0o020, 0o002].each do |permission|
          File.chmod(original | permission, directory)
          assert_raises(ArcanaCollect::StateError) { run_check }
          assert_empty @adapters.calls
          refute File.exist?(@path)
          refute File.exist?(File.join(File.dirname(@path), "write.lock"))
        end
      ensure
        File.chmod(original, directory)
      end
    end
  end

  def test_state_and_lock_must_remain_private_user_files
    run_check
    original = File.binread(@path)
    File.chmod(0o644, @path)
    assert_raises(ArcanaCollect::StateError) { @store.read }
    assert_equal original, File.binread(@path)
    File.chmod(0o600, @path)
    lock = File.join(File.dirname(@path), "write.lock")
    File.chmod(0o644, lock)
    assert_raises(ArcanaCollect::StateError) { @store.locked { flunk("nonprivate lock yielded") } }
    assert_equal original, File.binread(@path)
  end

  def test_interrupted_atomic_evidence_commit_preserves_previous_successful_generation_and_cleans_temporary
    @adapters.entries["github"] = [entry]
    run_check
    original = @store.read
    @now += DAY
    @adapters.entries["github"][0]["body"] = "New revision not committed"
    write = @store.method(:write)
    before_commit = nil
    interrupted = false
    replacement = lambda do |candidate|
      if candidate["sources"].fetch("github", {})["successful_at"] == stamp
        interrupted = true
        before_commit = File.binread(@path)
        with_stub(File, :rename, ->(*) { raise Errno::EIO, "injected before replacement" }) { write.call(candidate) }
      else
        write.call(candidate)
      end
    end
    with_stub(@store, :write, replacement) do
      assert_raises(ArcanaCollect::StateError) { run_check }
    end
    assert interrupted, "did not reach the evidence/checkpoint commit"
    assert_equal before_commit, File.binread(@path)
    state = @store.read
    assert_equal original["observations"], state["observations"]
    assert_equal original["sources"]["github"]["successful_at"], state["sources"]["github"]["successful_at"]
    assert_equal original["sources"]["github"]["intervals"], state["sources"]["github"]["intervals"]
    assert_equal coverage(original), coverage(state)
    assert_equal original["apps"]["alpha"]["successful_generation"], state["apps"]["alpha"]["successful_generation"]
    assert_equal %w[changelogs state.json write.lock], Dir.children(File.dirname(@path)).sort
    assert_equal 0o600, File.stat(@path).mode & 0o777
  end

  def test_two_local_writers_serialize_without_losing_decisions
    skip "fork is unavailable" unless Process.respond_to?(:fork)
    persist(ArcanaCollect::Store.empty)
    children = []
    reader, writer = IO.pipe
    begin
      2.times do |index|
        children << fork do
          begin
            writer.close
            reader.read(1)
            store = ArcanaCollect::Store.new(@path, lock_timeout: 2)
            store.locked do |state|
              sleep 0.05
              state["decisions"]["writer-#{index}"] = { "status" => "kept" }
              store.write(state)
            end
            exit! 0
          rescue StandardError
            exit! 1
          end
        end
      end
      reader.close
      writer.write("go")
      writer.close
      Timeout.timeout(5) do
        until children.empty?
          pid = children.first
          _, status = Process.waitpid2(pid)
          children.shift
          assert status.success?, "local writer failed: #{status.inspect}"
        end
      end
      assert_equal %w[writer-0 writer-1], @store.read["decisions"].keys.sort
    ensure
      reader.close unless reader.closed?
      writer.close unless writer.closed?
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

  def prepare_cli
    @home = File.join(@tmp, "home")
    @bin = File.join(@tmp, "bin")
    @cwd = File.join(@tmp, "cwd")
    @notes = File.join(@tmp, "notes")
    [@home, @bin, @cwd, @notes].each { |path| FileUtils.mkdir_p(path, mode: 0o700) }
    @manifest = File.join(@tmp, "tools.yaml")
    @guard = File.join(@tmp, "guard.rb")
    @trap_log = File.join(@tmp, "forbidden.log")
    @env = {
      "HOME" => @home, "PATH" => @bin, "TMPDIR" => @tmp, "NOTES_DIR" => @notes,
      "XDG_STATE_HOME" => File.join(@tmp, "cli-state"), "XDG_CACHE_HOME" => File.join(@tmp, "cache"),
      "XDG_CONFIG_HOME" => File.join(@tmp, "config"), "XDG_DATA_HOME" => File.join(@tmp, "data"),
      "ARCANA_BIN_DIR" => File.join(@tmp, "launchers"), "ARCANA_TOOLS_YAML" => @manifest,
      "COLLECT_TRAP_LOG" => @trap_log, "ARCANA_PLATFORM" => "linux"
    }
    @data["watch"]["relationships"].each { |item| item["enabled"] = false }
    File.write(@manifest, YAML.dump(@data))
    File.write(@guard, <<~'RUBY')
      require "socket"
      require "net/http"
      module CollectForbidden
        def self.call
          File.open(ENV.fetch("COLLECT_TRAP_LOG"), "a") { |file| file.puts("forbidden operation") }
          raise "collector test attempted commands or network"
        end
      end
      module CollectNoCommands
        def system(*); CollectForbidden.call; end
        def exec(*); CollectForbidden.call; end
        def spawn(*); CollectForbidden.call; end
        def `(*); CollectForbidden.call; end
      end
      Kernel.prepend(CollectNoCommands)
      [Kernel, Process, IO].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def system(*); CollectForbidden.call; end
          def exec(*); CollectForbidden.call; end
          def spawn(*); CollectForbidden.call; end
          def popen(*); CollectForbidden.call; end
        end)
      end
      [TCPSocket, UDPSocket].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def new(*); CollectForbidden.call; end
          def open(*); CollectForbidden.call; end
        end)
      end
      Socket.singleton_class.prepend(Module.new do
        def tcp(*); CollectForbidden.call; end
        def getaddrinfo(*); CollectForbidden.call; end
      end)
      Addrinfo.singleton_class.prepend(Module.new do
        def getaddrinfo(*); CollectForbidden.call; end
      end)
      Socket.prepend(Module.new do
        def connect(*); CollectForbidden.call; end
        def connect_nonblock(*); CollectForbidden.call; end
      end)
      Net::HTTP.prepend(Module.new do
        def request(*); CollectForbidden.call; end
      end)
    RUBY
    %w[brew curl wget git open xdg-open alpha alpha-command alpha-alias].each do |name|
      path = File.join(@bin, name)
      File.write(path, "#!#{RbConfig.ruby} --disable=gems\nFile.open(ENV.fetch('COLLECT_TRAP_LOG'), 'a') { |f| f.puts('command') }; exit 97\n")
      File.chmod(0o755, path)
    end
  end

  def filesystem_snapshot
    Dir.glob(File.join(@tmp, "**", "*"), File::FNM_DOTMATCH).sort.each_with_object({}) do |path, result|
      next if %w[. ..].include?(File.basename(path))
      stat = File.lstat(path)
      result[path] = [stat.ftype, stat.mode, stat.ino, stat.mtime,
                      stat.symlink? ? File.readlink(path) : (File.binread(path) if stat.file?)]
    end
  end

  def cli(*args, script: File.join(SCRIPTS, "arcana"), env: {})
    before = filesystem_snapshot
    output = nil
    Open3.popen3(@env.merge(env), RbConfig.ruby, "--disable=gems", "-r", @guard, "-x", script,
                 *args, chdir: @cwd, unsetenv_others: true) do |input, out, err, child|
      input.close
      stdout = Thread.new { out.read }
      stderr = Thread.new { err.read }
      begin
        Timeout.timeout(5) { output = [stdout.value, stderr.value, child.value] }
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
    refute File.exist?(@trap_log), "CLI attempted Homebrew, an app, a command, or network access"
    assert_equal before, filesystem_snapshot, "read-only CLI case changed the filesystem"
    output
  end

  def assert_cli_exit(code, result)
    out, err, status = result
    assert_equal code, status.exitstatus, "stdout: #{out}\nstderr: #{err}"
    [out, err]
  end

  def installed_layout
    prefix = File.join(@tmp, "installed")
    bin = File.join(prefix, "bin")
    share = File.join(prefix, "share", "arcana")
    FileUtils.mkdir_p([bin, share])
    FileUtils.cp(File.join(SCRIPTS, "arcana"), File.join(bin, "arcana"))
    %w[arcana-collect.rb arcana-collect-state.rb arcana-collect-adapters.rb arcana-watch.rb arcana-archive-destination.rb arcana-archive.rb].each do |name|
      FileUtils.cp(File.join(SCRIPTS, name), File.join(share, name))
    end
    File.write(File.join(share, "tools.yaml"), YAML.dump(@data))
    [File.join(bin, "arcana"), share]
  end

  def test_cli_disabled_text_json_all_and_checkout_examples_do_not_write_or_fetch
    prepare_cli
    selection = File.join(@env["XDG_STATE_HOME"], "arcana", "sources.json")
    FileUtils.mkdir_p(File.dirname(selection))
    File.write(selection, '{"selection":"must remain untouched"}')
    out, err = assert_cli_exit(0, cli("check", "alpha"))
    assert_equal "", err
    assert_includes out, "No enabled relationships"
    out, = assert_cli_exit(0, cli("check", "alpha", "--format", "json"))
    assert_equal "disabled", JSON.parse(out)["apps"]["alpha"]["status"]
    out, = assert_cli_exit(0, cli("check", "--all", "--since", "2026-01-01", "--format=json"))
    assert_equal "disabled", JSON.parse(out)["status"]
    checkout = File.join(@tmp, "checkout")
    scripts = File.join(checkout, "scripts")
    FileUtils.mkdir_p(scripts, mode: 0o700)
    %w[arcana arcana-collect.rb arcana-collect-state.rb arcana-collect-adapters.rb arcana-watch.rb arcana-archive-destination.rb arcana-archive.rb].each do |name|
      FileUtils.cp(File.join(SCRIPTS, name), File.join(scripts, name))
    end
    data = YAML.safe_load(File.read(File.join(ROOT, "tools.yaml")))
    data.fetch("watch").fetch("relationships").each { |item| item["enabled"] = false }
    File.write(File.join(checkout, "tools.yaml"), YAML.dump(data))
    script = File.join(scripts, "arcana")
    %w[kitsune djinn].each do |app|
      assert_cli_exit(0, cli("check", app, script: script, env: { "ARCANA_TOOLS_YAML" => nil }))
    end
    assert_cli_exit(0, cli("check", "--all", script: script, env: { "ARCANA_TOOLS_YAML" => nil }))
    refute File.exist?(File.join(@env["XDG_STATE_HOME"], "arcana", "updates"))
    assert_equal '{"selection":"must remain untouched"}', File.read(selection)
  end

  def test_cli_invalid_arguments_are_usage_errors_and_never_collect
    prepare_cli
    cases = [[], ["--all", "alpha"], ["alpha", "--unknown"], ["alpha", "--fo", "json"],
             ["--al"], ["alpha", "--format"], ["alpha", "--format", "yaml"], ["alpha", "--since"],
             ["alpha", "--since", "2026-02-30"], ["alpha", "--since", "2026-01-01T24:00:00Z"],
             ["alpha", "--since", "2026-01-01T00:00:00"], ["alpha", "--since", "yesterday"],
             ["unknown"], ["alpha-command"], ["alpha-alias"]]
    cases.each { |args| assert_cli_exit(2, cli("check", *args)) }
  end

  def test_cli_explains_unsafe_state_path_without_fetch_or_writes
    prepare_cli
    @data["watch"]["relationships"][0]["enabled"] = true
    File.write(@manifest, YAML.dump(@data))
    root = @env.fetch("XDG_STATE_HOME")
    FileUtils.mkdir_p(root, mode: 0o700)
    begin
      File.chmod(0o777, root)
      out, err = assert_cli_exit(1, cli("check", "alpha", "--format", "json"))
      assert_equal "", out
      assert_match(/unsafe/, err)
      refute File.exist?(File.join(root, "arcana"))
    ensure
      File.chmod(0o700, root)
    end
  end

  def test_cli_explicit_missing_and_empty_manifest_overrides_fail_without_fallback
    prepare_cli
    ["", File.join(@tmp, "missing.yaml")].each do |path|
      assert_cli_exit(1, cli("check", "alpha", env: { "ARCANA_TOOLS_YAML" => path }))
    end
    File.write(@manifest, "")
    assert_cli_exit(2, cli("check", "alpha"))
  end

  def test_cli_unknown_manifest_version_and_bad_configuration_are_usage_errors
    prepare_cli
    @data["watch"]["version"] = 2
    File.write(@manifest, YAML.dump(@data))
    assert_cli_exit(2, cli("check", "--all"))
    @data["watch"]["version"] = 1
    @data["watch"]["relationships"][0]["app"] = "alpha-alias"
    File.write(@manifest, YAML.dump(@data))
    assert_cli_exit(2, cli("check", "--all"))
  end

  def test_cli_check_help_is_scoped_and_does_not_read_manifest
    prepare_cli
    File.write(@manifest, "not: [valid YAML")
    ["--help", "-h"].each do |flag|
      out, err = assert_cli_exit(0, cli("check", flag))
      assert_equal "", err
      assert_includes out, "Usage: arcana check"
      refute_includes out, "Tap this repo"
    end
    assert_cli_exit(0, cli("check", "--help", env: { "ARCANA_TOOLS_YAML" => File.join(@tmp, "missing") }))
  end

  def test_cli_installed_share_discovery_including_direct_file_symlink
    prepare_cli
    script, = installed_layout
    out, = assert_cli_exit(0, cli("check", "alpha", "--format", "json", script: script,
                                env: { "ARCANA_TOOLS_YAML" => nil }))
    assert_equal "disabled", JSON.parse(out)["status"]
    link_dir = File.join(@tmp, "linked-bin")
    FileUtils.mkdir_p(link_dir)
    link = File.join(link_dir, "arcana")
    File.symlink(script, link)
    assert_cli_exit(0, cli("check", "alpha", script: link, env: { "ARCANA_TOOLS_YAML" => nil }))
  end

  def test_cli_missing_installed_collection_module_fails_cleanly
    prepare_cli
    script, share = installed_layout
    File.unlink(File.join(share, "arcana-collect.rb"))
    _, err = assert_cli_exit(1, cli("check", "alpha", script: script, env: { "ARCANA_TOOLS_YAML" => nil }))
    assert_match(/cannot load collection module.*reinstall/, err)
  end
end
