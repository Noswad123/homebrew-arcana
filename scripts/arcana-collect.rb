# frozen_string_literal: true

require "optparse"
require_relative "arcana-collect-state"
require_relative "arcana-archive"

module ArcanaCollect
  class Collector
    DEFAULT_SINCE = "2025-01-01T00:00:00.000000Z".freeze
    OVERLAP = 48 * 3600

    def initialize(registry:, store:, adapters: Adapters.new, clock: -> { Time.now }, archiver: nil)
      @registry, @store, @adapters, @clock = registry, store, adapters, clock
      @archiver = archiver
    end

    def check(apps:, since: nil)
      requested = apps.uniq.sort
      raise UsageError, "unknown app; use existing manifest names" unless (requested - @registry.app_ids).empty?
      relationships = @registry.relationships.values.select { |item| requested.include?(item["app"]) && item["enabled"] }
      grouped = relationships.group_by { |item| item["source"] }
      raise UsageError, "check at most 20 sources per invocation" if grouped.length > 20
      return { "version" => 1, "status" => "disabled", "apps" => requested.each_with_object({}) { |id, result| result[id] = { "status" => "disabled" } }, "sources" => {} } if grouped.empty?

      begin
        archiver = @archiver || ArcanaArchive::Exporter.new(registry: @registry, store: @store)
      rescue ArcanaArchive::UsageError
        raise UsageError, "invalid archive destination; configure NOTES_DIR or ARCANA_CHANGELOG_DIR before collecting"
      end

      @store.locked do |state|
        start_time = @clock.call
        started = ArcanaCollect.stamp(start_time)
        ArcanaCollect.time!(started)
        raise UsageError, "--since must not be in the future" if since && since > started
        @registry.assert_compatible_origins!(state["origins"])
        @registry.relationships.each do |id, item|
          previous = state["relationships"][id]
          if previous && (previous["app"] != item["app"] || previous["source"] != item["source"])
            raise UsageError, "relationship identity changed; assign a new relationship ID"
          end
        end
        validate_clock!(state, started)
        # Prepare on a detached snapshot; a bad --since or changed relationship
        # identity cannot mutate last-attempt dates or partially adopt configuration.
        state = Store.copy(state)
        state["origins"].merge!(@registry.source_origins)
        plans = prepare!(state, relationships, since, started)
        active_apps = relationships.map { |item| item["app"] }.uniq.sort
        active_apps.each do |app|
          members = relationships.select { |item| item["app"] == app }.map { |item| [item["id"], @registry.coverage_generation(item["id"])] }.sort
          generation = Digest::SHA256.hexdigest(JSON.generate(members))
          saved = state["apps"][app] ||= { "attempt" => nil, "successful_at" => nil, "generation" => generation, "successful_generation" => nil }
          saved["generation"] = generation
          saved["attempt"] = attempt(started)
        end
        @store.write(state)
        results = {}
        grouped.sort.each do |source_id, members|
          from = members.map { |item| plans.fetch(item["id"])["from"] }.min
          source = state["sources"][source_id] ||= empty_source
          source["attempt"] = attempt(started)
          @store.write(state)
          retain_from = [from, source["cache_from"]].compact.min
          cached = source["cache_from"] && source["cache_from"] <= from ? source["pages"] : {}
          known = state["observations"].values.select { |item| item["source"] == source_id }.map { |item| item["external_id"] }
          begin
            fetched = @adapters.collect(@registry.projects.fetch(source_id), retain_from: retain_from, known_ids: known, cached_pages: cached)
            finished = finish!(started)
          rescue StateError
            raise
          rescue Error => error
            # Do not echo adapter exceptions: injected transports and response text
            # can contain credentials. Detailed source data is not a diagnostic.
            finished = [ArcanaCollect.stamp(@clock.call), started].max
            source["attempt"] = attempt(started, finished, "failed", source_error(error))
            @store.write(state)
            results[source_id] = { "status" => "failed", "from" => from, "through" => started, "successful_at" => source["successful_at"], "error" => source["attempt"]["error"] }
            next
          end
          candidate = Store.copy(state)
          counts = ingest!(candidate, source_id, fetched.fetch("entries"), members, from, started, finished)
          saved = candidate["sources"].fetch(source_id)
          saved["attempt"] = attempt(started, finished, "success")
          saved["successful_at"] = started
          saved["intervals"] = ArcanaCollect.merge_intervals(saved["intervals"], from, started)
          saved["cache_from"], saved["pages"], saved["notes"] = retain_from, fetched.fetch("pages"), fetched.fetch("notes")
          members.each do |item|
            generation = @registry.coverage_generation(item["id"])
            coverage = candidate["relationships"].fetch(item["id"]).fetch("coverage").fetch(generation)
            coverage["intervals"] = ArcanaCollect.merge_intervals(coverage["intervals"], plans.fetch(item["id"])["from"], started)
          end
          @store.write(candidate)
          state = candidate
          results[source_id] = { "status" => "success", "from" => from, "through" => started, "successful_at" => started, "counts" => counts, "notes" => saved["notes"] }
        end
        finished = [ArcanaCollect.stamp(@clock.call), started].max
        app_results = {}
        requested.each do |app|
          members = relationships.select { |item| item["app"] == app }
          if members.empty?
            app_results[app] = { "status" => "disabled" }
            next
          end
          successes = members.count { |item| results.fetch(item["source"])["status"] == "success" }
          complete = members.all? do |item|
            coverage = state["relationships"].fetch(item["id"])["coverage"].fetch(@registry.coverage_generation(item["id"]))
            coverage["intervals"].any? { |pair| pair[0] <= coverage["required_from"] && pair[1] >= started }
          end
          status = successes == members.length && complete ? "success" : (successes.zero? ? "failed" : "partial")
          saved = state["apps"].fetch(app)
          saved["attempt"] = attempt(started, finished, status, status == "success" ? nil : "one or more sources have incomplete coverage")
          if status == "success"
            saved["successful_at"], saved["successful_generation"] = started, saved["generation"]
          end
          app_results[app] = Store.copy(saved).merge("status" => status)
        end
        @store.write(state)
        statuses = app_results.values.map { |item| item["status"] } - ["disabled"]
        status = statuses.all? { |item| item == "success" } ? "success" : (statuses.all? { |item| item == "failed" } ? "failed" : "partial")
        begin
          archive = archiver.write_snapshot(state, apps: requested)
        rescue ArcanaArchive::Error
          archive = { "status" => "failed", "error" => "changelog archive failed; collected data is preserved; retry arcana export" }
        end
        { "version" => 1, "status" => status, "started_at" => started, "finished_at" => finished,
          "apps" => app_results, "sources" => results, "archive" => archive }
      end
    rescue ArcanaWatch::Error
      raise UsageError, "source identity changed; retain original origins and assign new source IDs"
    end

    private

    def empty_source
      { "attempt" => nil, "successful_at" => nil, "intervals" => [], "cache_from" => nil, "pages" => {}, "notes" => [] }
    end

    def attempt(started, finished = nil, status = "running", error = nil)
      { "started_at" => started, "finished_at" => finished, "status" => status, "error" => error }
    end

    def finish!(started)
      finished = ArcanaCollect.stamp(@clock.call)
      raise Error, "clock moved backward during source collection" if finished < started
      finished
    end

    def source_error(error)
      case error.message
      when /rate limited/ then "source rate limited; retry later"
      when /clock moved backward/ then "clock moved backward during collection; successful coverage unchanged"
      when /limit|deadline/ then "source resource limit exceeded; coverage incomplete"
      when /structure|markup|pagination|malformed|date|identity|304/ then "source format or pagination could not be validated; coverage incomplete"
      else "source collection failed; retry or inspect adapter limits"
      end
    end

    def validate_clock!(state, started)
      records = state["apps"].values + state["sources"].values
      dates = records.map { |item| item["attempt"] && item["attempt"]["started_at"] }.compact
      dates += records.map { |item| item["attempt"] && item["attempt"]["finished_at"] }.compact
      dates += records.map { |item| item["successful_at"] }.compact
      raise StateError, "clock moved backward; collection state preserved" if dates.any? { |value| value > started }
    end

    def prepare!(state, relationships, since, started)
      relationships.each_with_object({}) do |item, plans|
        id = item["id"]
        saved = state["relationships"][id] ||= { "app" => item["app"], "source" => item["source"], "active_generation" => @registry.coverage_generation(id), "coverage" => {} }
        unless saved["app"] == item["app"] && saved["source"] == item["source"]
          raise UsageError, "relationship identity changed; assign a new relationship ID"
        end
        generation = @registry.coverage_generation(id)
        saved["active_generation"] = generation
        coverage = saved["coverage"][generation] ||= { "required_from" => since || DEFAULT_SINCE, "intervals" => [] }
        # Use the end of contiguous coverage from the required lower bound, not
        # merely the newest high-water mark. Failed earlier backfills must retry.
        boundary = coverage["required_from"]
        coverage["intervals"].each do |left, right|
          break if left > boundary
          boundary = [boundary, right].max
        end
        raise UsageError, "--since would skip an uncovered interval" if since && since > boundary
        coverage["required_from"] = [coverage["required_from"], since].compact.min
        from = if since
                 since
               elsif boundary == coverage["required_from"]
                 coverage["required_from"]
               else
                 [coverage["required_from"], ArcanaCollect.stamp(ArcanaCollect.time!(boundary) - OVERLAP)].max
               end
        raise StateError, "coverage is newer than this run" if from > started
        plans[id] = { "from" => from }
      end
    end

    def ingest!(state, source, entries, relationships, from, through, collected)
      raise Error, "malformed adapter entries" unless entries.is_a?(Array)
      counts = { "new" => 0, "changed" => 0, "unchanged" => 0, "undated" => 0 }
      entries.each do |entry|
        Adapters.validate_entry!(entry, @registry.projects.fetch(source))
        id = "#{source}:#{entry['external_id']}"
        existing = state["observations"][id]
        dates = entry.values_at("published_at", "updated_at").compact
        next if dates.any? { |value| value > through }
        undated = entry["published_at"].nil? || (entry["platform"].nil? && entry["updated_at"].nil?)
        matching = relationships.any? do |item|
          item["channels"].include?(entry["prerelease"] ? "prerelease" : "stable") &&
            (item["platforms"].empty? || item["platforms"].include?(entry["platform"]))
        end
        next unless existing || (matching && (undated || dates.any? { |value| value >= from }))
        revision = ArcanaCollect.revision(entry)
        kind = existing ? (existing["current_revision"] == revision ? "unchanged" : "changed") : "new"
        observation = existing || { "id" => id, "source" => source, "external_id" => entry["external_id"],
                                   "first_collected_at" => collected, "last_collected_at" => collected,
                                   "current_revision" => revision, "revisions" => {} }
        observation["last_collected_at"] = collected
        observation["current_revision"] = revision
        observation["revisions"][revision] ||= { "collected_at" => collected, "entry" => entry }
        state["observations"][id] = observation
        counts[kind] += 1
        counts["undated"] += 1 if undated
      end
      counts
    end
  end

  def self.help
    "Usage: arcana check <app>... | --all [--since YYYY-MM-DD|RFC3339] [--format text|json]\n" \
      "Collect enabled sources and write dated per-app changelog archives; package operations are unchanged.\n" \
      "Initial default: 2025-01-01 UTC. Existing saved ranges persist; --since explicitly overrides/backfills.\n" \
      "Options: --all --since DATE --format text|json -h --help\n"
  end

  def self.parse_since(value)
    if value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      Date.iso8601(value)
      stamp(Time.iso8601("#{value}T00:00:00Z"))
    elsif value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})\z/)
      Date.iso8601(value[0, 10])
      raise ArgumentError unless value[11, 2].to_i < 24 && value[14, 2].to_i < 60 && value[17, 2].to_i < 60
      stamp(Time.iso8601(value))
    else
      raise ArgumentError
    end
  rescue ArgumentError
    raise UsageError, "--since requires a valid UTC date or RFC3339 timestamp with timezone"
  end

  def self.run(argv, manifest_path:)
    options = { format: "text" }
    parser = OptionParser.new do |opts|
      opts.on("--all") { options[:all] = true }
      opts.on("--since DATE") { |value| options[:since] = parse_since(value) }
      opts.on("--format FORMAT") { |value| options[:format] = value }
      opts.on("-h", "--help") { options[:help] = true }
    end
    argv.each do |arg|
      if arg.start_with?("--") && arg != "--" && !%w[--all --since --format --help].include?(arg.split("=", 2).first)
        raise UsageError, "unknown check option"
      end
    end
    parser.parse!(argv)
    raise UsageError, "format must be text or json" unless %w[text json].include?(options[:format])
    if options[:help]
      puts help
      return 0
    end
    raise UsageError, "supply app names or --all, never both" if options[:all] ? !argv.empty? : argv.empty?
    registry = ArcanaWatch.load(manifest_path)
    apps = options[:all] ? registry.relationships.values.select { |item| item["enabled"] }.map { |item| item["app"] }.uniq : argv
    state_home = ENV.fetch("XDG_STATE_HOME", File.join(File.expand_path("~"), ".local/state"))
    unless state_home.start_with?("/") && File.expand_path(state_home) == state_home && !state_home.match?(/[\p{Cc}\p{Cf}]/)
      raise UsageError, "XDG_STATE_HOME must be normalized and absolute"
    end
    store = Store.new(File.join(state_home, "arcana/updates/state.json"))
    result = Collector.new(registry: registry, store: store).check(apps: apps, since: options[:since])
    if options[:format] == "json"
      puts JSON.generate(result)
    else
      puts "Check #{result['status']}."
      result["apps"].each do |id, item|
        puts "  #{id}: #{item['status']}"
        puts "    last successful check: #{item['successful_at'] || 'never'}" if item["attempt"]
      end
      result["sources"].each do |id, item|
        puts "  source #{id}: #{item['status']} (#{item['from']} through #{item['through']})"
        puts "    #{item['error']}" if item["error"]
        puts "    #{item['counts'].map { |kind, count| "#{kind}=#{count}" }.join(' ')}" if item["counts"]
        item.fetch("notes", []).each { |note| puts "    #{note}" }
      end
      puts "No enabled relationships; no network or state writes." if result["status"] == "disabled"
      if result["archive"]
        archive = result["archive"]
        puts "Archive #{archive['status']}: #{archive['root']}" if archive["root"]
        puts "  written=#{archive['written']} unchanged=#{archive['unchanged']}" if archive.key?("written")
        puts "  #{archive['error']}" if archive["error"]
      end
    end
    (%w[success disabled].include?(result["status"]) && result.fetch("archive", {})["status"] != "failed") ? 0 : 1
  rescue OptionParser::ParseError
    warn "arcana check: invalid options; use --help"
    2
  rescue ArcanaWatch::Error, UsageError => error
    warn "arcana check: #{error.message}"
    2
  rescue StateError => error
    # Store errors are authored diagnostics, never raw response/credential text.
    warn "arcana check: #{error.message}"
    1
  rescue Error, SystemCallError, IOError
    warn "arcana check: collection/state operation failed; previous successful coverage is preserved"
    1
  end
end
