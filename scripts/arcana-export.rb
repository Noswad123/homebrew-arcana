# frozen_string_literal: true

require "optparse"
require_relative "arcana-archive"

module ArcanaArchive
  def self.help
    "Usage: arcana export <app>... | --all [--format text|json]\n" \
      "Regenerate private dated Markdown changelogs from stored observations, without fetching.\n" \
      "Options: --all --format text|json -h --help\n"
  end

  def self.run(argv, manifest_path:)
    options = { format: "text" }
    argv.each do |arg|
      if arg.start_with?("--") && arg != "--" && !%w[--all --format --help].include?(arg.split("=", 2).first)
        raise UsageError, "unknown export option"
      end
    end
    parser = OptionParser.new do |opts|
      opts.on("--all") { options[:all] = true }
      opts.on("--format FORMAT") { |value| options[:format] = value }
      opts.on("-h", "--help") { options[:help] = true }
    end
    parser.parse!(argv)
    raise UsageError, "format must be text or json" unless %w[text json].include?(options[:format])
    if options[:help]
      puts help
      return 0
    end
    raise UsageError, "supply app names or --all, never both" if options[:all] ? !argv.empty? : argv.empty?
    registry = ArcanaWatch.load(manifest_path)
    root = ENV.fetch("XDG_STATE_HOME", File.join(File.expand_path("~"), ".local/state"))
    unless root.start_with?("/") && File.expand_path(root) == root && !root.match?(/[\p{Cc}\p{Cf}]/)
      raise UsageError, "XDG_STATE_HOME must be normalized and absolute"
    end
    store = ArcanaCollect::Store.new(File.join(root, "arcana/updates/state.json"))
    apps = if options[:all]
             (store.read["relationships"].values.map { |item| item["app"] } + registry.relationships.values.map { |item| item["app"] }).uniq
           else
             argv
           end
    result = Exporter.new(registry: registry, store: store).export(apps: apps)
    if options[:format] == "json"
      puts JSON.generate(result.merge("version" => 1))
    else
      puts "Archive #{result['status']}: #{result['root']}"
      puts "written=#{result['written']} unchanged=#{result['unchanged']}"
      result["files"].each { |item| puts "  #{item['app']} #{item['date']}: #{item['status']} #{item['path']}" }
    end
    0
  rescue OptionParser::ParseError
    warn "arcana export: invalid options; use --help"
    2
  rescue ArcanaWatch::Error, UsageError => error
    warn "arcana export: #{error.message}"
    2
  rescue Error, ArcanaCollect::Error, SystemCallError, IOError
    warn "arcana export: cannot complete archives; canonical data is preserved, a partial archive set may exist; inspect paths/managed-file conflicts and retry export"
    1
  end
end
