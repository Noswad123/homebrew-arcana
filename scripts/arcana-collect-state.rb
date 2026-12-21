# frozen_string_literal: true

require "fileutils"
require "tempfile"
require_relative "arcana-watch"
require_relative "arcana-collect-adapters"

module ArcanaCollect
  class StateError < Error; end
  class UsageError < Error; end

  def self.stamp(value)
    value.utc.iso8601(6)
  end

  def self.time!(value)
    unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/)
      raise StateError, "invalid collection timestamp"
    end
    parsed = Time.iso8601(value)
    raise StateError, "invalid collection timestamp" unless stamp(parsed) == value && Date.iso8601(value[0, 10])
    parsed
  rescue ArgumentError
    raise StateError, "invalid collection timestamp"
  end

  def self.revision(entry)
    ordered = Adapters::FIELDS.each_with_object({}) { |key, result| result[key] = entry.fetch(key) }
    Digest::SHA256.hexdigest(JSON.generate(ordered))
  end

  def self.merge_intervals(intervals, from, through)
    (intervals + [[from, through]]).sort.each_with_object([]) do |item, merged|
      if merged.empty? || merged.last[1] < item[0]
        merged << item.dup
      else
        merged.last[1] = [merged.last[1], item[1]].max
      end
    end
  end

  class Store
    MAX_BYTES = 64 * 1024 * 1024
    ROOT_KEYS = %w[version origins sources relationships apps observations decisions opportunities].freeze

    class UniqueHash < Hash
      def []=(key, value)
        raise StateError, "duplicate JSON key in collection state" if key?(key)
        super
      end
    end

    def self.empty
      { "version" => 1, "origins" => {}, "sources" => {}, "relationships" => {},
        "apps" => {}, "observations" => {}, "decisions" => {}, "opportunities" => {} }
    end

    def self.copy(state)
      JSON.parse(JSON.generate(state))
    end

    def initialize(path, lock_timeout: 5)
      unless path.is_a?(String) && path.start_with?("/") && File.expand_path(path) == path && !path.match?(/[\p{Cc}\p{Cf}]/)
        raise StateError, "state path must be normalized and absolute"
      end
      @path, @lock_timeout = path, lock_timeout
    end

    def path
      @path.dup
    end

    # Shared read-only ancestry guard for canonical state and derived archives.
    def self.safe_directories!(directory)
      unless directory.is_a?(String) && directory.start_with?("/") && File.expand_path(directory) == directory && !directory.match?(/[\p{Cc}\p{Cf}]/)
        raise StateError, "collection directory must be normalized and absolute"
      end
      path = directory
      loop do
        if File.exist?(path) || File.symlink?(path)
          stat = File.lstat(path)
          unless stat.directory? && [Process.uid, 0].include?(stat.uid) && (stat.mode & 0o022).zero?
            raise StateError, "collection directory ancestry is unsafe; require trusted ownership and no group/other writes"
          end
        end
        break if path == "/"
        path = File.dirname(path)
      end
    end

    def read
      directories!
      return self.class.empty unless File.exist?(@path) || File.symlink?(@path)
      flags = File::RDONLY | File::NONBLOCK | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      raise StateError, "collection state must be a regular non-symlink file" unless File.lstat(@path).file?
      private_file!(File.lstat(@path))
      data = File.open(@path, flags) do |file|
        raise StateError, "collection state must be a regular file" unless file.stat.file?
        file.read(MAX_BYTES + 1)
      end
      raise StateError, "collection state exceeds size limit" if data.bytesize > MAX_BYTES
      state = JSON.parse(data, object_class: UniqueHash, max_nesting: 64, allow_duplicate_key: false)
      validate!(state)
      # The parser-only duplicate-key guard must not reject normal subsequent
      # updates to a loaded snapshot (including opaque legacy maps).
      self.class.copy(state)
    rescue JSON::ParserError, JSON::NestingError
      raise StateError, "invalid collection state JSON; original file preserved"
    rescue SystemCallError, IOError
      raise StateError, "cannot read collection state; original file preserved"
    end

    def locked
      read # Refuse malformed state before creating directories or a lock.
      directory = File.dirname(@path)
      [File.dirname(directory), directory].each do |path|
        raise StateError, "collection state directory must not be a symlink" if File.symlink?(path)
        FileUtils.mkdir_p(path, mode: 0o700)
        raise StateError, "invalid collection state directory" unless File.directory?(path)
      end
      directories!
      lock_path = File.join(directory, "write.lock")
      raise StateError, "collection lock must not be a symlink" if File.symlink?(lock_path)
      if File.exist?(lock_path) && !File.lstat(lock_path).file?
        raise StateError, "collection lock must be a regular file"
      end
      private_file!(File.lstat(lock_path)) if File.exist?(lock_path)
      flags = File::RDWR | File::CREAT | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      File.open(lock_path, flags, 0o600) do |lock|
        raise StateError, "invalid collection lock" unless lock.stat.file?
        private_file!(lock.stat)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @lock_timeout
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          raise StateError, "collection writer busy; retry later" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.05
        end
        begin
          yield read
        ensure
          lock.flock(File::LOCK_UN)
        end
      end
    rescue SystemCallError, IOError
      raise StateError, "cannot lock collection state"
    end

    # Caller holds the feature lock. Evidence and coverage are one replacement.
    def write(state)
      validate!(state)
      directories!
      text = JSON.generate(state)
      raise StateError, "collection state exceeds size limit; no data was pruned" if text.bytesize > MAX_BYTES
      raise StateError, "collection state must not be a symlink" if File.symlink?(@path)
      temporary = Tempfile.new([".state-", ".json"], File.dirname(@path))
      begin
        temporary.chmod(0o600)
        temporary.write(text)
        temporary.flush
        temporary.fsync
        temporary.close
        File.rename(temporary.path, @path)
      ensure
        temporary.close!
      end
      state
    rescue SystemCallError, IOError
      raise StateError, "cannot commit collection state; inspect the last committed snapshot"
    end

    def validate!(state)
      object!(state, ROOT_KEYS)
      raise StateError, "unsupported collection state version" unless state["version"].is_a?(Integer) && state["version"] == 1
      (ROOT_KEYS - ["version"]).each { |key| mapping!(state[key]) }
      state["origins"].each do |id, origin|
        ArcanaWatch.id!(id, "stored source ID")
        ArcanaWatch.object!(origin, %w[adapter url], [], "stored source origin")
        canonical = ArcanaWatch.project(origin.merge("id" => id), "stored source")
        raise StateError, "noncanonical stored source origin" unless origin == canonical.reject { |key, _| key == "id" }
      end
      state["sources"].each do |id, source|
        raise StateError, "unknown stored source" unless state["origins"].key?(id)
        object!(source, %w[attempt successful_at intervals cache_from pages notes])
        attempt!(source["attempt"], source: true)
        optional_time!(source["successful_at"])
        intervals!(source["intervals"])
        if source["successful_at"] && !source["intervals"].any? { |pair| pair[1] == source["successful_at"] }
          raise StateError, "successful source timestamp has no matching coverage"
        end
        optional_time!(source["cache_from"])
        mapping!(source["pages"])
        raise StateError, "invalid source page cache" if source["pages"].length > 50 || (!source["pages"].empty? && !source["cache_from"])
        unless source["notes"].is_a?(Array) && (source["notes"] - [Adapters::GITHUB_NOTE, Adapters::REX_NOTE, Adapters::UNDATED_NOTE]).empty?
          raise StateError, "invalid source coverage notes"
        end
      end
      state["relationships"].each do |id, item|
        ArcanaWatch.id!(id, "stored relationship ID")
        object!(item, %w[app source active_generation coverage])
        ArcanaWatch.text!(item["app"], "stored app", 200)
        raise StateError, "unknown relationship source" unless state["origins"].key?(item["source"])
        digest!(item["active_generation"])
        mapping!(item["coverage"])
        raise StateError, "missing active relationship coverage" unless item["coverage"].key?(item["active_generation"])
        item["coverage"].each do |generation, coverage|
          digest!(generation)
          object!(coverage, %w[required_from intervals])
          ArcanaCollect.time!(coverage["required_from"])
          intervals!(coverage["intervals"])
        end
      end
      state["apps"].each do |id, app|
        ArcanaWatch.text!(id, "stored app", 200)
        object!(app, %w[attempt successful_at generation successful_generation])
        attempt!(app["attempt"])
        optional_time!(app["successful_at"])
        digest!(app["generation"])
        digest!(app["successful_generation"]) if app["successful_generation"]
        raise StateError, "missing successful app generation" if app["successful_at"] && !app["successful_generation"]
      end
      state["observations"].each do |id, observation|
        object!(observation, %w[id source external_id first_collected_at last_collected_at current_revision revisions])
        origin = state["origins"][observation["source"]]
        unless origin && id == observation["id"] && id == "#{observation['source']}:#{observation['external_id']}"
          raise StateError, "invalid observation identity"
        end
        first = ArcanaCollect.time!(observation["first_collected_at"])
        last = ArcanaCollect.time!(observation["last_collected_at"])
        raise StateError, "invalid observation chronology" if first > last
        mapping!(observation["revisions"])
        digest!(observation["current_revision"])
        raise StateError, "missing observation revision" unless observation["revisions"].key?(observation["current_revision"])
        observation["revisions"].each do |revision, item|
          object!(item, %w[collected_at entry])
          collected = ArcanaCollect.time!(item["collected_at"])
          raise StateError, "invalid revision chronology" unless collected >= first && collected <= last
          Adapters.validate_entry!(item["entry"], origin)
          unless item["entry"]["external_id"] == observation["external_id"] && revision == ArcanaCollect.revision(item["entry"])
            raise StateError, "invalid observation revision identity"
          end
        end
      end
      true
    rescue ArcanaWatch::Error, Error => error
      raise error if error.is_a?(StateError)
      raise StateError, "invalid collection state; original file preserved"
    end

    private

    def directories!
      self.class.safe_directories!(File.dirname(@path))
    end

    def private_file!(stat)
      unless stat.uid == Process.uid && (stat.mode & 0o077).zero?
        raise StateError, "collection state/lock must be user-owned and private (0600)"
      end
    end

    def object!(value, keys)
      raise StateError, "invalid collection state fields" unless value.is_a?(Hash) && value.keys.sort == keys.sort
    end

    def mapping!(value)
      raise StateError, "invalid collection state mapping" unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) }
    end

    def digest!(value)
      raise StateError, "invalid collection generation" unless value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end

    def optional_time!(value)
      ArcanaCollect.time!(value) unless value.nil?
    end

    def intervals!(value)
      raise StateError, "invalid collection intervals" unless value.is_a?(Array)
      previous = nil
      value.each do |pair|
        raise StateError, "invalid collection interval" unless pair.is_a?(Array) && pair.length == 2
        from, through = pair.map { |item| ArcanaCollect.time!(item) }
        raise StateError, "invalid collection interval order" if from > through || (previous && previous >= from)
        previous = through
      end
    end

    def attempt!(attempt, source: false)
      return if attempt.nil?
      object!(attempt, %w[started_at finished_at status error])
      start = ArcanaCollect.time!(attempt["started_at"])
      finish = attempt["finished_at"] && ArcanaCollect.time!(attempt["finished_at"])
      statuses = source ? %w[running success failed] : %w[running success partial failed]
      raise StateError, "invalid attempt state" unless statuses.include?(attempt["status"]) && (finish.nil? || finish >= start)
      raise StateError, "invalid running attempt" unless (attempt["status"] == "running") == finish.nil?
      unless attempt["error"].nil? || (attempt["error"].is_a?(String) && attempt["error"].bytesize <= 200 && !attempt["error"].match?(/[\p{Cc}\p{Cf}]/))
        raise StateError, "invalid stored attempt error"
      end
    end
  end
end
