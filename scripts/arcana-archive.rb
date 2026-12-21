# frozen_string_literal: true

require "digest"
require "json"
require "tempfile"
require_relative "arcana-collect-state"
require_relative "arcana-archive-destination"

module ArcanaArchive
  class Error < StandardError; end
  class UsageError < Error; end

  class Exporter
    MAX_FILE_BYTES = 32 * 1024 * 1024
    MAX_TOTAL_BYTES = 64 * 1024 * 1024
    MAX_FILES = 10_000
    HEADER = /\A<!-- arcana-changelog v2 app=(?<app>~?(?:[A-Za-z0-9_-]|%[0-9A-F]{2})+) day=(?<day>\d{4}-\d{2}-\d{2}) sha256=(?<checksum>[0-9a-f]{64}) -->\n/n
    MANIFEST = /\A<!-- arcana-changelog-entries v1 (?<ids>\[[^\r\n]*\]) -->\n/n

    def initialize(registry:, store:, max_file_bytes: MAX_FILE_BYTES,
                   max_total_bytes: MAX_TOTAL_BYTES, max_files: MAX_FILES)
      @registry, @store = registry, store
      destination = Destination.resolve(registry: registry, store: store)
      @root, @configured = destination.values_at("root", "configured")
      @max_file_bytes, @max_total_bytes, @max_files = max_file_bytes, max_total_bytes, max_files
      [[max_file_bytes, MAX_FILE_BYTES], [max_total_bytes, MAX_TOTAL_BYTES], [max_files, MAX_FILES]].each do |value, ceiling|
        unless value.is_a?(Integer) && value.positive? && value <= ceiling
          raise UsageError, "archive limits must be positive integers no larger than the defaults"
        end
      end
    end

    def export(apps:)
      state = @store.read
      requested = selected_apps(state, apps)
      return result([]) if snapshot(state, requested).empty?

      @store.locked { |latest| write_snapshot(latest, apps: requested) }
    rescue ArcanaCollect::Error, SystemCallError, IOError
      raise Error, "cannot export changelogs; canonical collection data is preserved"
    end

    # The collector already holds the store lock and has committed canonical facts.
    # Archive files are individually atomic, not a transaction with canonical state.
    def write_snapshot(state, apps:)
      requested = selected_apps(state, apps)
      planned = snapshot(state, requested)
      return result([]) if planned.empty?

      unless planned.map { |item| item[:path] }.uniq.length == planned.length
        raise Error, "duplicate archive destinations; existing files preserved"
      end

      preflight!(planned)
      # A configured destination can be shared by different local state roots.
      # Their Store locks differ, so serialize replacements at the destination too.
      with_destination_lock do
        preflight!(planned)
        files = planned.map do |item|
          status = if item[:previous] == item[:text].b
                     "unchanged"
                   else
                     replace_file(item)
                     "written"
                   end
          { "app" => item[:app], "date" => item[:date], "path" => item[:path], "status" => status }
        end
        result(files)
      end
    rescue ArcanaCollect::Error, SystemCallError, IOError
      raise Error, "cannot write changelogs; canonical collection data is preserved; retry export"
    end

    private

    def selected_apps(state, apps)
      unless apps.is_a?(Array) && apps.all? { |app| app.is_a?(String) }
        raise UsageError, "supply existing app names"
      end
      known = @registry.app_ids + state.fetch("relationships").values.map { |item| item.fetch("app") }
      raise UsageError, "unknown app; use current or retained app names" unless (apps - known).empty?
      @registry.source_origins.each do |id, origin|
        previous = state.fetch("origins")[id]
        if previous && previous != origin
          raise UsageError, "source identity changed; retain original origins and assign new source IDs"
        end
      end
      @registry.relationships.each do |id, relation|
        previous = state.fetch("relationships")[id]
        if previous && (previous["app"] != relation["app"] || previous["source"] != relation["source"])
          raise UsageError, "relationship identity changed; assign a new relationship ID"
        end
      end
      apps.uniq.sort
    end

    def snapshot(state, apps)
      relationships = state.fetch("relationships").values + @registry.relationships.values
      scopes = apps.to_h do |app|
        [app, relationships.select { |item| item["app"] == app }.map { |item| item.fetch("source") }.uniq]
      end
      groups = {}
      state.fetch("observations").each_value do |observation|
        source = observation.fetch("source")
        members = apps.select { |app| scopes.fetch(app).include?(source) }
        next if members.empty?
        origin = state.fetch("origins").fetch(source)
        observation.fetch("revisions").each do |revision, value|
          collected = value.fetch("collected_at")
          day = ArcanaCollect.time!(collected).utc.strftime("%Y-%m-%d")
          entry = value.fetch("entry")
          record = [source, origin, observation.fetch("id"), revision, collected, entry]
          members.each do |app|
            (groups[[app, day]] ||= []) << record
            raise Error, "changelog file count limit exceeded; no data was pruned" if groups.size > @max_files
          end
        end
      end
      total = 0
      groups.sort.map do |(app, day), records|
        body = +"# Changelog: #{metadata(app)}\n\nUTC collection day: #{day}\n\n" \
                "Untrusted quoted source data follows. This archive contains source facts only.\n"
        records.sort_by! do |source, _origin, id, revision, collected, entry|
          [source, entry["published_at"].to_s, entry["updated_at"].to_s, entry.fetch("external_id"), revision, collected, id]
        end
        records.each do |source, origin, id, revision, collected, entry|
          body << render_record(source, origin, id, revision, collected, entry)
          raise Error, "changelog file size limit exceeded; no data was pruned" if body.bytesize > @max_file_bytes
        end
        folder = app_folder(app)
        facts = records.map { |source, _origin, id, revision, _collected, _entry| Digest::SHA256.hexdigest(JSON.generate([source, id, revision])) }.uniq.sort
        if facts.length > @max_file_bytes / 67
          raise Error, "changelog entry manifest size limit exceeded; no data was pruned"
        end
        payload = "<!-- arcana-changelog-entries v1 #{JSON.generate(facts)} -->\n#{body}"
        text = "<!-- arcana-changelog v2 app=#{folder} day=#{day} sha256=#{Digest::SHA256.hexdigest(payload)} -->\n#{payload}"
        raise Error, "changelog file size limit exceeded; no data was pruned" if text.bytesize > @max_file_bytes
        total += text.bytesize
        raise Error, "changelog snapshot size limit exceeded; no data was pruned" if total > @max_total_bytes
        { app: app, folder: folder, date: day, facts: facts, path: File.join(@root, folder, "#{day}.md"), text: text }
      end
    end

    def app_folder(app)
      tokens = app.encode(Encoding::UTF_8).bytes.map do |byte|
        # Encode uppercase too, so distinct app IDs remain distinct on a
        # case-insensitive filesystem; normal lowercase tool slugs stay readable.
        ((97..122).cover?(byte) || (48..57).cover?(byte) || [95, 45].include?(byte)) ? byte.chr : format("%%%02X", byte)
      end
      encoded = tokens.join
      return encoded if encoded.bytesize <= 200
      prefix = +""
      tokens.each do |token|
        break if prefix.bytesize + token.bytesize > 120
        prefix << token
      end
      # A literal '~' can never be produced by the ordinary percent encoder.
      # Keep shortened destinations disjoint from valid literal app names.
      "~#{prefix}-#{Digest::SHA256.hexdigest(app.encode(Encoding::UTF_8))}"
    end

    def visible_text(value, multiline: true)
      value.to_s.gsub(/[\p{Cc}\p{Cf}]/) do |character|
        multiline && ["\n", "\t"].include?(character) ? character : format("\\u{%04X}", character.ord)
      end
    end

    def metadata(value)
      visible_text(value, multiline: false).gsub(/[&<>"'\\`*_\[\]#!|~]/) { |character| "&#" + character.ord.to_s + ";" }
    end

    def url_link(value)
      raise Error, "invalid changelog HTTPS URL" unless value.start_with?("https://")
      # Autolinks keep Markdown punctuation literal; encode only delimiter/space
      # characters that could terminate the link or inject a new Markdown line.
      url = value.gsub(/[<>"\\\p{Space}\p{Cc}\p{Cf}]/) do |character|
        character.bytes.map { |byte| format("%%%02X", byte) }.join
      end
      "<#{url}>"
    end

    def render_record(source, origin, id, revision, collected, entry)
      fields = {
        "Source ID" => source, "Origin URL" => origin.fetch("url"), "Evidence URL" => entry.fetch("url"),
        "Title" => entry.fetch("title"), "Source version" => entry["version"], "Platform" => entry["platform"],
        "Channel" => entry.fetch("prerelease") ? "prerelease" : "stable",
        "Published" => entry["published_at"], "Updated" => entry["updated_at"],
        "Collected (UTC)" => collected, "Observation ID" => id, "Revision" => revision
      }
      text = +"\n## Source Observation\n\n"
      fields.each do |label, value|
        next if value.nil?
        rendered = ["Origin URL", "Evidence URL"].include?(label) ? url_link(value) : metadata(value)
        text << "#{label}: #{rendered}\n\n"
      end
      body = visible_text(entry.fetch("body"))
      fence = "`" * [3, (body.scan(/`+/).map(&:length).max || 0) + 1].max
      text << "Untrusted quoted source body (normalized text):\n\n#{fence}text\n#{body}\n#{fence}\n"
    end

    def result(files)
      { "status" => files.empty? ? "empty" : "success", "root" => @root.dup, "files" => files,
        "written" => files.count { |item| item["status"] == "written" },
        "unchanged" => files.count { |item| item["status"] == "unchanged" } }
    end

    def safe_directories!(directory)
      ArcanaCollect::Store.safe_directories!(directory)
    end

    def preflight!(planned)
      planned.each do |item|
        safe_directories!(File.dirname(item[:path]))
        item[:previous] = existing_content(item[:path], folder: item[:folder], day: item[:date], facts: item[:facts])
      end
    end

    def ensure_directory!(directory)
      safe_directories!(directory)
      missing, ancestor = [], directory
      until File.exist?(ancestor)
        missing << ancestor
        ancestor = File.dirname(ancestor)
      end
      missing.reverse_each do |path|
        begin
          Dir.mkdir(path, 0o700)
        rescue Errno::EEXIST
          # Another legitimate first-use writer can initialize the destination
          # before its lock exists. Validate what won; never blindly accept it.
        end
        safe_directories!(path)
      end
      safe_directories!(directory)
    end

    def with_destination_lock
      ensure_directory!(@root)
      path = File.join(@root, ".arcana-export.lock")
      if File.exist?(path) || File.symlink?(path)
        stat = File.lstat(path)
        unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && stat.nlink == 1
          raise Error, "archive lock must be a private user-owned regular non-symlink file"
        end
      end
      flags = File::RDWR | File::CREAT | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      File.open(path, flags, 0o600) do |lock|
        stat = lock.stat
        unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && stat.nlink == 1
          raise Error, "archive lock must be a private user-owned regular file"
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          raise Error, "archive destination writer busy; retry later" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.05
        end
        begin
          yield
        ensure
          lock.flock(File::LOCK_UN)
        end
      end
    end

    def existing_content(path, folder:, day:, facts:)
      return nil unless File.exist?(path) || File.symlink?(path)
      stat = File.lstat(path)
      # Git checkouts commonly restore Markdown as 0644. An explicitly configured
      # destination permits read bits, never group/other writes. Local defaults
      # retain the stricter private-file requirement.
      forbidden = @configured ? 0o022 : 0o077
      unless stat.file? && stat.uid == Process.uid && (stat.mode & forbidden).zero? && stat.nlink == 1
        raise Error, "changelog must be a safely owned regular non-symlink file"
      end
      raise Error, "existing changelog exceeds file size limit" if stat.size > @max_file_bytes
      flags = File::RDONLY | File::NONBLOCK | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      text = File.open(path, flags) do |file|
        opened = file.stat
        unless opened.file? && [opened.dev, opened.ino, opened.uid, opened.mode, opened.nlink] == [stat.dev, stat.ino, stat.uid, stat.mode, stat.nlink]
          raise Error, "changelog changed during preflight; retry export"
        end
        file.read(@max_file_bytes + 1)
      end
      match = HEADER.match(text)
      unless text.bytesize <= @max_file_bytes && match && Digest::SHA256.hexdigest(text.byteslice(match.end(0)..)) == match[:checksum]
        raise Error, "unmanaged or edited changelog; existing file preserved"
      end
      unless match[:app] == folder && match[:day] == day
        raise Error, "changelog belongs to a different app or UTC day; existing file preserved"
      end
      # Only the first checksummed payload line owns the manifest. Quoted source
      # bodies may contain arbitrary lookalike comments and are never parsed.
      manifest = MANIFEST.match(text.byteslice(match.end(0)..))
      raise Error, "unsupported or invalid changelog entry manifest; existing file preserved" unless manifest
      previous_facts = JSON.parse(manifest[:ids], max_nesting: 2)
      unless previous_facts.is_a?(Array) && !previous_facts.empty? && previous_facts.length <= @max_file_bytes / 67 &&
             previous_facts.all? { |id| id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) } &&
             previous_facts.uniq.length == previous_facts.length
        raise Error, "unsupported or invalid changelog entry manifest; existing file preserved"
      end
      unless (previous_facts - facts).empty?
        raise Error, "existing archive has facts not in current state; restore state; existing file preserved"
      end
      text
    rescue JSON::ParserError, JSON::NestingError
      raise Error, "unsupported or invalid changelog entry manifest; existing file preserved"
    end

    def replace_file(item)
      directory = File.dirname(item[:path])
      ensure_directory!(directory)
      unless existing_content(item[:path], folder: item[:folder], day: item[:date], facts: item[:facts]) == item[:previous]
        raise Error, "changelog changed after preflight; retry export"
      end
      temporary = Tempfile.new([".arcana-changelog-", ".tmp"], directory)
      begin
        temporary.chmod(0o600)
        temporary.binmode
        temporary.write(item[:text])
        temporary.flush
        temporary.fsync
        temporary.close
        safe_directories!(directory)
        unless existing_content(item[:path], folder: item[:folder], day: item[:date], facts: item[:facts]) == item[:previous]
          raise Error, "changelog changed before replacement; retry export"
        end
        File.rename(temporary.path, item[:path])
      ensure
        temporary.close!
      end
    end
  end
end
