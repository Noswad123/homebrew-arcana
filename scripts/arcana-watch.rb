# frozen_string_literal: true

require "digest"
require "json"
require "optparse"
require "uri"
require "yaml"

# Configuration only. Collection, durable history and reports are separate work.
module ArcanaWatch
  class Error < StandardError; end

  ID = /\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/
  CHANNELS = %w[prerelease stable].freeze
  PLATFORMS = %w[ios mac server windows].freeze

  def self.object!(value, required, optional, label)
    raise Error, "#{label} must be a mapping" unless value.is_a?(Hash)
    unless value.keys.all? { |key| key.is_a?(String) } && (value.keys - required - optional).empty?
      raise Error, "#{label} has unsupported fields; allowed: #{(required + optional).join(', ')}"
    end
    missing = required - value.keys
    raise Error, "#{label} is missing fields: #{missing.join(', ')}" unless missing.empty?
    value
  end

  def self.text!(value, label, limit = 4096)
    unless value.is_a?(String) && value.valid_encoding? && !value.strip.empty? &&
           value.length <= limit && !value.match?(/[\p{Cc}\p{Cf}]/)
      raise Error, "#{label} must be nonblank text (maximum #{limit} characters, no controls)"
    end
    value
  end

  def self.id!(value, label)
    raise Error, "#{label} must be a lowercase slug (1-64 characters)" unless value.is_a?(String) && value.match?(ID)
    value
  end

  def self.archive_directory!(value)
    message = "archive_directory must be a normalized absolute path, ~/ path or ${NOTES_DIR}/ path"
    unless value.is_a?(String) && value.valid_encoding? &&
           (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
           !value.strip.empty? && value.length <= 4096 && !value.match?(/[\p{Cc}\p{Cf}]/)
      raise Error, message
    end
    # Synthetic roots validate portable spellings without consulting HOME or ENV.
    lexical = if value == "~"
                "/arcana-home"
              elsif value.start_with?("~/")
                "/arcana-home/" + value[2..-1]
              elsif value.start_with?('${NOTES_DIR}/')
                "/arcana-notes/" + value['${NOTES_DIR}/'.length..-1]
              else
                value
              end
    unless lexical.start_with?("/") && !lexical.match?(/[$`]/) &&
           (lexical == "/" || lexical.split("/", -1).drop(1).none? { |part| ["", ".", ".."].include?(part) })
      raise Error, message
    end
    value
  end

  def self.list!(value, label)
    raise Error, "#{label} must be a list" unless value.is_a?(Array)
    value
  end

  def self.strings!(value, label, allowed: nil, nonempty: false)
    list!(value, label)
    raise Error, "#{label} must not be empty" if nonempty && value.empty?
    raise Error, "#{label} has too many values (maximum 64)" if value.length > 64
    value.each do |item|
      text!(item, label, 200)
      raise Error, "#{label} contains an unsupported value; allowed: #{allowed.join(', ')}" if allowed && !allowed.include?(item)
    end
    raise Error, "#{label} contains duplicate values" unless value.uniq.length == value.length
    value.sort
  end

  def self.location!(adapter, value, label)
    text!(value, label, 2048)
    uri = URI.parse(value)
    unless uri.is_a?(URI::HTTPS) && uri.host && uri.port == 443 &&
           uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
      raise Error, "#{label} requires HTTPS without credentials, query, fragment or a nondefault port"
    end
    host = uri.host.downcase
    path = uri.path.sub(%r{/$}, "")
    case adapter
    when "github-releases"
      # Permit a repository location only, not API URLs, encoded paths or assets.
      unless host == "github.com" && path.match?(%r{\A/[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]+\z}) &&
             !%w[. ..].include?(path.split('/').last) && !path.match?(/\.git\z/i)
        raise Error, "#{label} must be https://github.com/OWNER/REPO"
      end
      "https://github.com#{path.downcase}"
    when "rex-changelog"
      unless host == "www.superlogical.com" && path == "/rex/changelog"
        raise Error, "#{label} must be https://www.superlogical.com/rex/changelog"
      end
      "https://www.superlogical.com/rex/changelog"
    end
  rescue URI::InvalidURIError, ArgumentError
    # Parser errors can contain URL credentials. Report the field, not its value.
    raise Error, "#{label} is not a supported HTTPS project location"
  end

  def self.project(value, label)
    object!(value, %w[id adapter url], [], label)
    id = id!(value["id"], "#{label}.id")
    adapter = value["adapter"]
    unless %w[github-releases rex-changelog].include?(adapter)
      raise Error, "#{label}.adapter must be github-releases or rex-changelog"
    end
    { "id" => id, "adapter" => adapter, "url" => location!(adapter, value["url"], "#{label}.url") }
  end

  def self.app_ids(data)
    optional = data.fetch("optional", {})
    raise Error, "optional must be a mapping" unless optional.is_a?(Hash)
    names = []
    [data, optional].each do |section|
      %w[formulae casks].each do |kind|
        list!(section.fetch(kind, []), "#{kind} registry").each do |entry|
          raise Error, "#{kind} registry entries must be mappings with a name" unless entry.is_a?(Hash)
          names << text!(entry["name"], "#{kind} registry name", 200)
        end
      end
    end
    raise Error, "ambiguous duplicate names in the app registry" unless names.uniq.length == names.length
    names
  end

  def self.relationship(value, projects, apps, label)
    object!(value, %w[id app source type rationale enabled], %w[interests channels platforms], label)
    id = id!(value["id"], "#{label}.id")
    app = text!(value["app"], "#{label}.app", 200)
    raise Error, "#{label}.app must reference an existing manifest name (not a command or alias)" unless apps.include?(app)
    source = id!(value["source"], "#{label}.source")
    raise Error, "#{label}.source references an unknown project" unless projects.key?(source)
    type = value["type"]
    raise Error, "#{label}.type must be upstream or peer" unless %w[upstream peer].include?(type)
    enabled = value["enabled"]
    raise Error, "#{label}.enabled must be true or false" unless enabled == true || enabled == false
    rationale = text!(value["rationale"], "#{label}.rationale")
    interests = strings!(value.fetch("interests", []), "#{label}.interests")
    channels = strings!(value.fetch("channels", CHANNELS), "#{label}.channels", allowed: CHANNELS, nonempty: true)
    platforms = strings!(value.fetch("platforms", []), "#{label}.platforms", allowed: PLATFORMS)
    if !platforms.empty? && projects[source]["adapter"] != "rex-changelog"
      raise Error, "#{label}.platforms is only supported for rex-changelog projects"
    end
    { "id" => id, "app" => app, "source" => source, "type" => type,
      "rationale" => rationale, "enabled" => enabled, "interests" => interests,
      "channels" => channels, "platforms" => platforms }
  end

  def self.registry(data)
    raise Error, "manifest must be a mapping" unless data.is_a?(Hash)
    apps = app_ids(data)
    return Registry.new([], [], apps: apps) unless data.key?("watch")

    watch = object!(data["watch"], %w[version projects relationships], %w[archive_directory], "watch")
    archive_directory = archive_directory!(watch["archive_directory"]) if watch.key?("archive_directory")
    unless watch["version"].is_a?(Integer) && watch["version"] == 1
      raise Error, "unsupported watch.version; expected integer 1"
    end
    projects = {}
    origins = {}
    list!(watch["projects"], "watch.projects").each_with_index do |value, index|
      item = project(value, "watch.projects[#{index}]")
      id = item["id"]
      raise Error, "duplicate project ID #{id}" if projects.key?(id)
      origin = [item["adapter"], item["url"]]
      raise Error, "duplicate project origin; reuse its existing source ID" if origins.key?(origin)
      projects[id] = item
      origins[origin] = id
    end
    relationships = {}
    pairs = {}
    list!(watch["relationships"], "watch.relationships").each_with_index do |value, index|
      item = relationship(value, projects, apps, "watch.relationships[#{index}]")
      id = item["id"]
      raise Error, "duplicate relationship ID #{id}" if relationships.key?(id)
      pair = [item["app"], item["source"]]
      raise Error, "duplicate app/project relationship; edit the existing relationship" if pairs.key?(pair)
      relationships[id] = item
      pairs[pair] = id
    end
    referenced = relationships.values.map { |item| item["source"] }
    raise Error, "watch.projects contains an unreferenced project" unless (projects.keys - referenced).empty?
    Registry.new(projects.values, relationships.values, apps: apps, archive_directory: archive_directory)
  end

  def self.validate_yaml_keys!(node)
    if node.is_a?(Psych::Nodes::Mapping)
      keys = []
      node.children.each_slice(2) do |key, _value|
        raise Error, "manifest mapping keys must be scalars" unless key.is_a?(Psych::Nodes::Scalar)
        raise Error, "YAML merge keys are unsupported in the watch manifest" if key.value == "<<"
        unless key.tag.nil? || key.tag == "tag:yaml.org,2002:str"
          raise Error, "manifest mapping keys must be strings without non-string tags"
        end
        decoded = if key.tag == "tag:yaml.org,2002:str" || !key.plain
                    key.value
                  else
                    YAML.safe_load(key.value, permitted_classes: [], permitted_symbols: [], aliases: false)
                  end
        raise Error, "manifest mapping keys must be strings" unless decoded.is_a?(String)
        raise Error, "duplicate YAML mapping key in manifest" if keys.include?(decoded)
        keys << decoded
      end
    end
    (node.children || []).each { |child| validate_yaml_keys!(child) } if node.respond_to?(:children)
  end

  def self.load(path)
    text = File.read(path)
    document = Psych.parse_stream(text)
    raise Error, "watch manifest must contain exactly one YAML document" unless document.children.length == 1
    validate_yaml_keys!(document)
    registry(YAML.safe_load(text, permitted_classes: [], permitted_symbols: [], aliases: false))
  rescue Psych::Exception, ArgumentError
    raise Error, "invalid YAML in watch manifest (aliases and object tags are unsupported)"
  end

  class Registry
    attr_reader :projects, :relationships, :app_ids, :archive_directory

    def initialize(projects, relationships, apps: [], archive_directory: nil)
      # Own a detached snapshot: never freeze or mutate the caller's manifest.
      @document = JSON.parse(JSON.generate("version" => 1, "projects" => projects.sort_by { |item| item["id"] },
                                         "relationships" => relationships.sort_by { |item| item["id"] }))
      unless archive_directory.nil?
        @document["archive_directory"] = ArcanaWatch.archive_directory!(archive_directory).dup
      end
      freeze_tree(@document)
      @archive_directory = @document["archive_directory"]
      @projects = @document["projects"].each_with_object({}) { |item, result| result[item["id"]] = item }.freeze
      @relationships = @document["relationships"].each_with_object({}) { |item, result| result[item["id"]] = item }.freeze
      @app_ids = apps.map(&:dup).sort
      freeze_tree(@app_ids)
      freeze
    end

    def to_h
      @document
    end

    def source_origins
      projects.each_with_object({}) do |(id, item), result|
        result[id] = { "adapter" => item["adapter"], "url" => item["url"] }
      end
    end

    # The collector must supply durable history (including retired source IDs).
    # Configuration inspection alone has no state and cannot enforce past identity.
    def assert_compatible_origins!(previous)
      raise Error, "previous source origins must be a mapping" unless previous.is_a?(Hash)
      current = source_origins
      previous.each do |id, origin|
        ArcanaWatch.id!(id, "previous source ID")
        ArcanaWatch.object!(origin, %w[adapter url], [], "previous source origin")
        checked = ArcanaWatch.project(origin.merge("id" => id), "previous source origin")
        canonical = { "adapter" => checked["adapter"], "url" => checked["url"] }
        if current.key?(id) && current[id] != canonical
          raise Error, "source #{id} changed adapter/origin; assign a new source ID"
        end
      end
      true
    end

    def coverage_generation(id)
      relationship = relationships[id]
      raise Error, "unknown relationship for coverage generation" unless relationship
      source = projects.fetch(relationship["source"])
      fields = { "version" => 1, "id" => id, "app" => relationship["app"],
                 "source" => source, "channels" => relationship["channels"], "platforms" => relationship["platforms"] }
      Digest::SHA256.hexdigest(JSON.generate(fields))
    end

    private

    def freeze_tree(value)
      case value
      when Hash then value.each { |key, item| freeze_tree(key); freeze_tree(item) }
      when Array then value.each { |item| freeze_tree(item) }
      end
      value.freeze
    end
  end

  def self.help
    "Usage: arcana doctor --watch [--format text|json]\n" \
      "Validate watch configuration only; no Homebrew, network or state writes.\n" \
      "Options: --watch --format text|json -h --help\n"
  end

  def self.run(argv, manifest_path:)
    options = { format: "text" }
    parser = OptionParser.new do |opts|
      opts.on("--watch") { options[:watch] = true }
      opts.on("--format FORMAT") { |value| options[:format] = value }
      opts.on("-h", "--help") { options[:help] = true }
    end
    argv.each do |arg|
      if arg.start_with?("--") && arg != "--" && !%w[--watch --format --help].include?(arg.split("=", 2).first)
        raise Error, "unknown watch validation option"
      end
    end
    parser.parse!(argv)
    raise Error, "unexpected watch validation arguments" unless argv.empty? && options[:watch]
    raise Error, "format must be text or json" unless %w[text json].include?(options[:format])
    if options[:help]
      puts help
      return 0
    end
    config = load(manifest_path)
    if options[:format] == "json"
      puts JSON.generate(config.to_h)
    else
      puts "Watch configuration valid: #{config.projects.length} projects, #{config.relationships.length} relationships."
      config.projects.each { |id, item| puts "  project #{id}: #{item['adapter']} #{item['url']}" }
      config.relationships.each do |id, item|
        puts "  #{id}: #{item['app']} -> #{item['source']} (#{item['type']}; #{item['enabled'] ? 'enabled' : 'disabled'})"
      end
    end
    0
  rescue Error, OptionParser::ParseError => e
    warn "arcana doctor --watch: #{e.message}"
    2
  rescue SystemCallError, IOError
    warn "arcana doctor --watch: cannot read watch manifest"
    1
  end
end
