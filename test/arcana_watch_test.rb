# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require "json"
require "yaml"

# Contract tests for ARC-0065 configuration only. No collector or durable history
# is implemented here. All production code runs in an isolated child process.
class ArcanaWatchTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPTS = File.join(ROOT, "scripts")
  MODULE_PATH = File.join(SCRIPTS, "arcana-watch.rb")
  ENTRYPOINT = File.join(SCRIPTS, "arcana")

  def setup
    @tmp = Dir.mktmpdir("arcana watch tests ", ENV.fetch("TMPDIR"))
    @home = File.join(@tmp, "home")
    @path = File.join(@tmp, "path")
    @cwd = File.join(@tmp, "cwd")
    @manifest = File.join(@tmp, "tools.yaml")
    @input = File.join(@tmp, "input.marshal")
    @trap_log = File.join(@tmp, "forbidden operations")
    @guard = File.join(@tmp, "guard.rb")
    [@home, @path, @cwd].each { |path| FileUtils.mkdir_p(path) }
    uname = %w[/usr/bin/uname /bin/uname].find { |path| File.executable?(path) }
    File.symlink(uname, File.join(@path, "uname")) if uname
    @env = {
      "HOME" => @home, "PATH" => @path, "TMPDIR" => @tmp,
      "XDG_STATE_HOME" => File.join(@tmp, "state"),
      "XDG_CACHE_HOME" => File.join(@tmp, "cache"),
      "XDG_CONFIG_HOME" => File.join(@tmp, "config"),
      "XDG_DATA_HOME" => File.join(@tmp, "data"),
      "ARCANA_BIN_DIR" => File.join(@tmp, "launchers"),
      "ARCANA_TOOLS_YAML" => @manifest, "ARCANA_PLATFORM" => "linux",
      "WATCH_TRAP_LOG" => @trap_log
    }
    File.write(@guard, <<~'RUBY')
      require "socket"
      require "net/http"
      module WatchForbidden
        def self.call
          File.open(ENV.fetch("WATCH_TRAP_LOG"), "a") { |file| file.puts("forbidden operation") }
          raise "watch configuration must not execute commands or use the network"
        end
      end
      module WatchNoCommands
        def system(*); WatchForbidden.call; end
        def exec(*); WatchForbidden.call; end
        def spawn(*); WatchForbidden.call; end
        def `(*); WatchForbidden.call; end
      end
      Kernel.prepend(WatchNoCommands)
      Process.singleton_class.prepend(Module.new do
        def spawn(*); WatchForbidden.call; end
      end)
      [TCPSocket, UDPSocket].each do |klass|
        klass.singleton_class.prepend(Module.new do
          def new(*); WatchForbidden.call; end
          def open(*); WatchForbidden.call; end
        end)
      end
      Socket.singleton_class.prepend(Module.new do
        def tcp(*); WatchForbidden.call; end
        def getaddrinfo(*); WatchForbidden.call; end
      end)
      Socket.prepend(Module.new do
        def connect(*); WatchForbidden.call; end
        def connect_nonblock(*); WatchForbidden.call; end
      end)
      Addrinfo.singleton_class.prepend(Module.new do
        def getaddrinfo(*); WatchForbidden.call; end
      end)
      Net::HTTP.prepend(Module.new do
        def request(*); WatchForbidden.call; end
      end)
    RUBY
    %w[brew ruby curl wget git alpha alpha-command alpha-alias].each do |name|
      path = File.join(@path, name)
      File.write(path, "#!#{RbConfig.ruby} --disable=gems\nFile.open(ENV.fetch('WATCH_TRAP_LOG'), 'a') { |f| f.puts(ARGV.inspect) }; exit 97\n")
      File.chmod(0o755, path)
    end
    @data = {
      "tap" => "fixture/arcana",
      "formulae" => [{ "name" => "alpha", "command" => "alpha-command",
                        "sources" => { "commands" => ["alpha-command"], "aliases" => ["alpha-alias"] } }],
      "casks" => [{ "name" => "mac-app", "platforms" => ["macos"] }],
      "optional" => {
        "formulae" => [{ "name" => "optional-tool", "platforms" => ["macos"] }],
        "casks" => [{ "name" => "optional-app", "platforms" => ["macos"] }]
      },
      "watch" => {
        "version" => 1,
        "projects" => [project("github", "github-releases", "https://GitHub.com/Owner/Repo/"),
                       project("rex", "rex-changelog", "https://www.superlogical.com/rex/changelog/")],
        "relationships" => [relationship("alpha-github", "alpha", "github"),
                            relationship("alpha-rex", "alpha", "rex", "enabled" => false)]
      }
    }
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  end

  def project(id, adapter, url)
    { "id" => id, "adapter" => adapter, "url" => url }
  end

  def relationship(id, app, source, extra = {})
    { "id" => id, "app" => app, "source" => source, "type" => "upstream",
      "rationale" => "Relevant upstream changes", "enabled" => true }.merge(extra)
  end

  def copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def watch
    @data.fetch("watch")
  end

  # Do not include access times: merely reading a file can update them.
  def snapshot
    ([@tmp] + Dir.glob(File.join(@tmp, "**", "*"), File::FNM_DOTMATCH)).sort.each_with_object({}) do |path, result|
      next if %w[. ..].include?(File.basename(path))

      stat = File.lstat(path)
      content = stat.symlink? ? File.readlink(path) : (File.binread(path) if stat.file?)
      result[path] = [stat.ftype, stat.mode, stat.ino, stat.mtime, content]
    end
  end

  def capture(*args, env: {})
    before = snapshot
    result = Open3.capture3(@env.merge(env), RbConfig.ruby, "--disable=gems", "-r", @guard,
                            *args, chdir: @cwd, unsetenv_others: true)
    refute File.exist?(@trap_log), "watch attempted a command or network operation"
    assert_equal before, snapshot, "configuration validation changed files or directories"
    result
  end

  def probe(code = "ArcanaWatch.registry(data).to_h", data: @data)
    File.binwrite(@input, Marshal.dump(data))
    program = <<~RUBY
      require "json"
      require #{MODULE_PATH.dump}
      data = Marshal.load(File.binread(#{@input.dump}))
      begin
        result = begin
          #{code}
        end
        puts JSON.generate("result" => result)
      rescue ArcanaWatch::Error => error
        puts JSON.generate("error" => error.message)
      end
    RUBY
    out, err, status = capture("-e", program)
    assert status.success?, "probe exit #{status.exitstatus}: #{out}\n#{err}"
    assert_equal "", err
    JSON.parse(out)
  end

  def valid(data = @data, code: "ArcanaWatch.registry(data).to_h")
    response = probe(code, data: data)
    refute response.key?("error"), response["error"]
    response.fetch("result")
  end

  def invalid(data = @data, code: "ArcanaWatch.registry(data).to_h", secret: nil)
    response = probe(code, data: data)
    assert response.key?("error"), "expected ArcanaWatch::Error, got #{response.inspect}"
    refute_empty response.fetch("error")
    refute_includes response.fetch("error"), secret if secret
    response.fetch("error")
  end

  def cli(*args, script: ENTRYPOINT, env: {}, yaml: YAML.dump(@data))
    File.write(@manifest, yaml) unless yaml.nil?
    capture("-x", script, *args, env: env)
  end

  def cli_success(result)
    out, err, status = result
    assert_equal 0, status.exitstatus, "#{out}\n#{err}"
    assert_equal "", err
    out
  end

  def cli_failure(result, exit_code)
    out, err, status = result
    assert_equal exit_code, status.exitstatus, "#{out}\n#{err}"
    assert_equal "", out, "errors must be stderr-only"
    refute_empty err
    err
  end

  def test_absent_watch_and_explicit_empty_watch_are_valid
    @data.delete("watch")
    expected = { "version" => 1, "projects" => [], "relationships" => [] }
    assert_equal expected, valid
    @data["watch"] = { "version" => 1, "projects" => [], "relationships" => [] }
    assert_equal expected, valid
    assert_equal({}, valid(code: "ArcanaWatch.registry(data).source_origins"))
  end

  def test_registry_type_maps_normalization_and_defaults
    result = valid(code: <<~'RUBY')
      registry = ArcanaWatch.registry(data)
      { "class" => registry.is_a?(ArcanaWatch::Registry), "hash" => registry.to_h,
        "projects" => registry.projects.keys.sort, "relationships" => registry.relationships.keys.sort }
    RUBY
    assert_equal true, result.fetch("class")
    normalized = result.fetch("hash")
    assert_equal %w[projects relationships version], normalized.keys.sort
    assert_equal 1, normalized.fetch("version")
    assert_equal %w[github rex], normalized.fetch("projects").map { |item| item.fetch("id") }
    assert_equal "https://github.com/owner/repo", normalized["projects"][0]["url"]
    assert_equal "https://www.superlogical.com/rex/changelog", normalized["projects"][1]["url"]
    assert_equal normalized["projects"].map { |item| item.fetch("id") }, result.fetch("projects")
    assert_equal normalized["relationships"].map { |item| item.fetch("id") }, result.fetch("relationships")
    normalized["relationships"].each do |item|
      assert_equal %w[prerelease stable], item.fetch("channels")
      assert_equal [], item.fetch("platforms")
      assert_equal [], item.fetch("interests")
    end
    assert_equal false, normalized["relationships"].last.fetch("enabled")
  end

  def test_registry_does_not_mutate_input_even_when_deeply_frozen
    assert_equal true, valid(code: <<~'RUBY')
      before = Marshal.dump(data)
      freeze_tree = lambda do |value|
        case value
        when Hash then value.each { |key, item| freeze_tree.call(key); freeze_tree.call(item) }
        when Array then value.each { |item| freeze_tree.call(item) }
        end
        value.freeze
      end
      freeze_tree.call(data)
      registry = ArcanaWatch.registry(data)
      registry.to_h
      registry.source_origins
      registry.coverage_generation("alpha-github")
      registry.assert_compatible_origins!(registry.source_origins)
      before == Marshal.dump(data)
    RUBY
  end

  def test_invalid_registry_input_is_not_mutated
    watch["projects"][0]["url"] = "https://github.com/owner/repo?secret"
    assert_equal true, valid(code: <<~'RUBY')
      before = Marshal.dump(data)
      begin
        ArcanaWatch.registry(data)
        false
      rescue ArcanaWatch::Error
        before == Marshal.dump(data)
      end
    RUBY
  end

  def test_top_level_and_present_watch_must_be_hashes
    [nil, [], "manifest", 1, false].each { |value| invalid(value) }
    [nil, [], "watch", 1, false].each do |value|
      data = copy(@data)
      data["watch"] = value
      invalid(data)
    end
  end

  def test_watch_requires_all_keys_and_strict_version
    %w[version projects relationships].each do |key|
      data = copy(@data)
      data["watch"].delete(key)
      invalid(data)
    end
    [nil, "1", 1.0, true, false, 0, 2].each do |version|
      data = copy(@data)
      data["watch"]["version"] = version
      invalid(data)
    end
  end

  def test_rejects_unknown_watch_project_and_relationship_keys
    [watch, watch["projects"][0], watch["relationships"][0]].each do |target|
      target["unexpected"] = "private-full-value-unknown-key"
      invalid(secret: "private-full-value-unknown-key")
      target.delete("unexpected")
    end
  end

  def test_project_required_keys_and_supported_adapters
    %w[id adapter url].each do |key|
      data = copy(@data)
      data["watch"]["projects"][0].delete(key)
      invalid(data)
    end
    [nil, 1, "", "github", "rex", "GitHub-releases"].each do |adapter|
      data = copy(@data)
      data["watch"]["projects"][0]["adapter"] = adapter
      invalid(data)
    end
  end

  def test_watch_lists_and_entries_have_strict_shapes
    %w[projects relationships].each do |key|
      [nil, {}, "items", 1, false, [nil], [[]], ["entry"], [1]].each do |value|
        data = copy(@data)
        data["watch"][key] = value
        invalid(data)
      end
    end
  end

  def test_id_boundaries_for_projects_and_relationships
    ["a", "0", "a-b9", "a" * 64].each do |id|
      data = copy(@data)
      data["watch"]["projects"][0]["id"] = id
      data["watch"]["relationships"][0]["source"] = id
      data["watch"]["relationships"][0]["id"] = id
      valid(data)
    end
    [nil, 1, "", "A", "-a", "a-", "a_b", "a.b", "a/b", "a b", "a\n", "a" * 65].each do |id|
      %w[projects relationships].each do |key|
        data = copy(@data)
        data["watch"][key][0]["id"] = id
        invalid(data)
      end
    end
  end

  def test_github_accepts_default_https_port_and_normalizes_case
    watch["projects"][0]["url"] = "https://GITHUB.COM:443/OWNER/REPO/"
    assert_equal "https://github.com/owner/repo", valid["projects"][0]["url"]
  end

  def test_github_rejects_non_repository_or_unsafe_locations
    [nil, 1, "", "http://github.com/o/r", "https://example.com/o/r",
     "https://github.com.evil.test/o/r", "https://github.com/o", "https://github.com/o/r/extra",
     "https://github.com//r", "https://github.com/o//", "https://github.com/o/r//",
     "https://user@github.com/o/r", "https://user:private-url-secret@github.com/o/r",
     "https://github.com:444/o/r", "https://github.com/o/r?token=private-url-secret",
     "https://github.com/o/r.git", "https://github.com/o/r.GIT/",
     "https://github.com/o/r#private-url-secret", "https://github.com/o/%72",
     "https://github.com/%6f/r", "https://github.com/o/r?", "https://github.com/o/r#"].each do |url|
      data = copy(@data)
      data["watch"]["projects"][0]["url"] = url
      invalid(data, secret: "private-url-secret")
    end
  end

  def test_rex_accepts_exact_location_with_optional_slash_and_default_port
    ["https://www.superlogical.com/rex/changelog", "https://www.superlogical.com/rex/changelog/",
     "https://www.superlogical.com:443/rex/changelog"].each do |url|
      watch["projects"][1]["url"] = url
      valid
    end
  end

  def test_rex_rejects_other_locations
    [nil, 1, "http://www.superlogical.com/rex/changelog",
     "https://superlogical.com/rex/changelog", "https://www.superlogical.com/rex/other",
     "https://www.superlogical.com/rex/changelog/extra", "https://www.superlogical.com/rex/changelog//",
     "https://www.superlogical.com:444/rex/changelog", "https://user@www.superlogical.com/rex/changelog",
     "https://www.superlogical.com/rex/%63hangelog", "https://www.superlogical.com/rex/changelog?",
     "https://www.superlogical.com/rex/changelog#",
     "https://www.superlogical.com/rex/changelog?private-rex-secret",
     "https://www.superlogical.com/rex/changelog#private-rex-secret"].each do |url|
      data = copy(@data)
      data["watch"]["projects"][1]["url"] = url
      invalid(data, secret: "private-rex-secret")
    end
  end

  def test_duplicate_project_ids_and_normalized_origins_are_rejected
    watch["projects"] << copy(watch["projects"][0])
    invalid
    watch["projects"].last["id"] = "other"
    watch["projects"].last["url"] = "https://github.com/owner/repo"
    watch["relationships"] << relationship("other", "alpha", "other")
    invalid
    watch["projects"].pop
    watch["relationships"].pop
    watch["projects"] << project("rex-copy", "rex-changelog", "https://www.superlogical.com/rex/changelog")
    watch["relationships"] << relationship("rex-copy", "alpha", "rex-copy")
    invalid
  end

  def test_relationship_required_keys_and_strict_enums
    %w[id app source type rationale enabled].each do |key|
      data = copy(@data)
      data["watch"]["relationships"][0].delete(key)
      invalid(data)
    end
    [nil, "true", "false", 0, 1, []].each do |enabled|
      data = copy(@data)
      data["watch"]["relationships"][0]["enabled"] = enabled
      invalid(data)
    end
    [nil, 1, "", "dependency", "Upstream"].each do |type|
      data = copy(@data)
      data["watch"]["relationships"][0]["type"] = type
      invalid(data)
    end
    watch["relationships"][0]["type"] = "peer"
    valid
  end

  def test_all_four_manifest_app_groups_are_available_without_platform_or_install_filtering
    %w[alpha mac-app optional-tool optional-app].each_with_index do |app, index|
      watch["relationships"] << relationship("extra-#{index}", app, "rex") unless app == "alpha"
    end
    assert_equal %w[alpha mac-app optional-app optional-tool], valid["relationships"].map { |item| item["app"] }.uniq.sort
  end

  def test_command_aliases_and_unknown_app_or_source_are_rejected
    %w[alpha-command alpha-alias not-an-app].each do |app|
      data = copy(@data)
      data["watch"]["relationships"][0]["app"] = app
      invalid(data)
    end
    %w[app source].each do |key|
      [nil, 1, "", "unknown"].each do |value|
        data = copy(@data)
        data["watch"]["relationships"][0][key] = value
        invalid(data)
      end
    end
  end

  def test_duplicate_relationship_ids_and_app_source_pairs_are_rejected
    watch["relationships"] << relationship("alpha-github", "mac-app", "github")
    invalid
    watch["relationships"].pop
    watch["relationships"] << relationship("different-id", "alpha", "github", "type" => "peer", "enabled" => false)
    invalid
  end

  def test_projects_require_relationships_but_disabled_relationships_count
    watch["relationships"].reject! { |item| item["source"] == "rex" }
    invalid
    watch["relationships"] = []
    invalid
    watch["relationships"] = [relationship("github-disabled", "alpha", "github", "enabled" => false),
                              relationship("rex-disabled", "alpha", "rex", "enabled" => false)]
    valid
  end

  def test_relationship_optional_lists_reject_malformed_shapes_duplicates_and_unknown_enums
    %w[channels platforms interests].each do |key|
      [nil, {}, "stable", 1, [nil], [1], [false], [[]]].each do |value|
        data = copy(@data)
        data["watch"]["relationships"][1][key] = value
        invalid(data)
      end
    end
    { "channels" => [[], ["beta"], ["stable", "stable"]],
      "platforms" => [["linux"], ["mac", "mac"]],
      "interests" => [[""], ["   "], ["updates", "updates"], ["unsafe\0value"], ["unsafe\nvalue"]] }.each do |key, values|
      values.each do |value|
        data = copy(@data)
        data["watch"]["relationships"][1][key] = value
        invalid(data)
      end
    end
  end

  def test_rex_platforms_and_channels_and_simple_interests_are_preserved
    watch["relationships"][1].merge!("platforms" => %w[windows mac server ios],
                                     "channels" => ["stable"], "interests" => ["security", "performance"])
    result = valid["relationships"].last
    assert_equal %w[ios mac server windows], result["platforms"].sort
    assert_equal ["stable"], result["channels"]
    assert_equal %w[performance security], result["interests"].sort
    watch["relationships"][0]["platforms"] = ["mac"]
    invalid
    watch["relationships"][0]["platforms"] = []
    valid
  end

  def test_rationale_is_required_nonblank_bounded_and_without_controls
    [nil, 1, "", " \t ", "x" * 4097, "bad\0text", "bad\ntext", "bad\rtext", "bad\ttext", "bad\u007ftext"].each do |value|
      data = copy(@data)
      data["watch"]["relationships"][0]["rationale"] = value
      invalid(data)
    end
    watch["relationships"][0]["rationale"] = "x" * 4096
    valid
  end

  def test_canonical_arrays_are_sorted_by_id_independent_of_input_order
    first = valid
    watch["projects"].reverse!
    watch["relationships"].reverse!
    assert_equal first, valid
    watch["relationships"][0]["channels"] = %w[stable prerelease]
    assert_equal %w[prerelease stable], valid["relationships"].last["channels"]
  end

  def test_coverage_generation_is_stable_across_noncoverage_edits_and_ordering
    assert_equal true, valid(code: <<~'RUBY')
      original = ArcanaWatch.registry(data).coverage_generation("alpha-rex")
      edited = Marshal.load(Marshal.dump(data))
      relationship = edited["watch"]["relationships"].last
      relationship.merge!("enabled" => true, "rationale" => "Different reason",
                          "interests" => ["security"], "channels" => %w[stable prerelease], "platforms" => [])
      edited["watch"]["projects"].reverse!
      edited["watch"]["relationships"].reverse!
      original == ArcanaWatch.registry(edited).coverage_generation("alpha-rex") &&
        original == ArcanaWatch.registry(data).coverage_generation("alpha-rex")
    RUBY
    watch["relationships"].last["platforms"] = %w[mac ios]
    assert_equal true, valid(code: <<~'RUBY')
      original = ArcanaWatch.registry(data).coverage_generation("alpha-rex")
      data["watch"]["relationships"].last["platforms"].reverse!
      original == ArcanaWatch.registry(data).coverage_generation("alpha-rex")
    RUBY
  end

  def test_coverage_generation_changes_with_each_coverage_identity_and_filter
    %w[id app source channels platforms].each do |key|
      assert_equal true, valid(code: <<~RUBY), "coverage did not change for #{key}"
        original = ArcanaWatch.registry(data).coverage_generation("alpha-rex")
        relationship = data["watch"]["relationships"].last
        case #{key.dump}
        when "id" then relationship["id"] = "renamed"
        when "app" then relationship["app"] = "mac-app"
        when "source"
          data["watch"]["projects"] << { "id" => "other-rex", "adapter" => "github-releases", "url" => "https://github.com/other/repo" }
          relationship["source"] = "other-rex"
          data["watch"]["projects"].reject! { |item| item["id"] == "rex" }
        when "channels" then relationship["channels"] = ["stable"]
        when "platforms" then relationship["platforms"] = ["mac"]
        end
        original != ArcanaWatch.registry(data).coverage_generation(relationship["id"])
      RUBY
    end
    invalid(code: 'ArcanaWatch.registry(data).coverage_generation("unknown")')
  end

  def test_coverage_generation_is_stable_across_fresh_processes
    code = 'Marshal.dump(ArcanaWatch.registry(data).coverage_generation("alpha-rex")).unpack("H*").first'
    assert_equal valid(code: code), valid(code: code)
  end

  def test_source_origins_and_compatibility_allow_additions_and_retirements_without_mutation
    expected = {
      "github" => { "adapter" => "github-releases", "url" => "https://github.com/owner/repo" },
      "rex" => { "adapter" => "rex-changelog", "url" => "https://www.superlogical.com/rex/changelog" }
    }
    assert_equal expected, valid(code: "ArcanaWatch.registry(data).source_origins")
    assert_equal true, valid(code: <<~'RUBY')
      registry = ArcanaWatch.registry(data)
      previous = Marshal.load(Marshal.dump(registry.source_origins))
      before = Marshal.dump(previous)
      registry.assert_compatible_origins!(previous)
      unchanged = before == Marshal.dump(previous)
      registry.assert_compatible_origins!({})
      previous.delete("github")
      previous["retired"] = { "adapter" => "github-releases", "url" => "https://github.com/retired/repo" }
      before = Marshal.dump(previous)
      registry.assert_compatible_origins!(previous)
      unchanged && before == Marshal.dump(previous)
    RUBY
  end

  def test_compatibility_rejects_changed_url_or_adapter_under_existing_id
    ['previous["github"]["url"] = "https://github.com/different/repo"',
     'previous["github"] = { "adapter" => "rex-changelog", "url" => "https://www.superlogical.com/rex/changelog" }'].each do |edit|
      invalid(code: <<~RUBY)
        registry = ArcanaWatch.registry(data)
        previous = Marshal.load(Marshal.dump(registry.source_origins))
        #{edit}
        registry.assert_compatible_origins!(previous)
      RUBY
    end
  end

  def test_compatibility_rejects_malformed_previous_origin_shapes_including_retired_ids
    [nil, [], "origins", { "retired" => nil }, { "retired" => [] },
     { "retired" => {} }, { "retired" => { "adapter" => "github-releases" } },
     { "retired" => { "url" => "https://github.com/o/r" } },
     { "retired" => { "adapter" => [], "url" => 1 } }].each do |previous|
      data = copy(@data)
      data["previous_for_test"] = previous
      invalid(data, code: 'ArcanaWatch.registry(data).assert_compatible_origins!(data["previous_for_test"])')
    end
  end

  def test_load_accepts_valid_single_document_without_assuming_its_return_type
    File.write(@manifest, YAML.dump(@data))
    assert_equal true, valid(code: "ArcanaWatch.load(#{@manifest.dump}); true")
  end

  def test_load_rejects_duplicate_keys_at_every_mapping_level
    duplicate_project = YAML.dump(@data).sub(/^(\s*)adapter: github-releases$/) do |line|
      "#{line}\n#{Regexp.last_match(1)}adapter: github-releases"
    end
    duplicate_relationship = YAML.dump(@data).sub(/^(\s*)type: upstream$/) do |line|
      "#{line}\n#{Regexp.last_match(1)}type: peer"
    end
    ["tap: private-duplicate-secret\ntap: two\n", "watch:\n  version: 1\n  version: 1\n  projects: []\n  relationships: []\n",
     duplicate_project, duplicate_relationship].each do |yaml|
      File.write(@manifest, yaml)
      invalid(code: "ArcanaWatch.load(#{@manifest.dump})", secret: "private-duplicate-secret")
    end
  end

  def test_load_rejects_aliases_object_tags_invalid_yaml_and_multiple_documents_without_values
    ["tap: &value private-yaml-secret\nother: *value\n",
     "--- !ruby/object:Object\nvalue: private-yaml-secret\n",
     "tap: [private-yaml-secret\n",
     "---\ntap: private-yaml-secret\n---\ntap: other\n",
     YAML.dump(@data) + "---\n"].each do |yaml|
      File.write(@manifest, yaml)
      invalid(code: "ArcanaWatch.load(#{@manifest.dump})", secret: "private-yaml-secret")
    end
  end

  def test_load_rejects_tagged_decoded_duplicate_keys_and_nonstring_keys
    ["watch:\n  version: 2\n  !!binary dmVyc2lvbg==: 1\n  projects: []\n  relationships: []\n",
     YAML.dump(@data).sub(/^(\s*)url: (.*)$/) { |line| "#{line}\n#{Regexp.last_match(1)}!!binary dXJs: https://github.com/different/repo" },
     YAML.dump(@data).sub(/^(\s*)source: github$/) { |line| "#{line}\n#{Regexp.last_match(1)}!!binary c291cmNl: rex" },
     "true: value\n", "1: value\n", "null: value\n"].each do |yaml|
      File.write(@manifest, yaml)
      invalid(code: "ArcanaWatch.load(#{@manifest.dump})")
      cli_failure(cli("doctor", "--watch", yaml: yaml), 2)
    end
  end

  def test_load_rejects_inline_yaml_merges_that_overwrite_fields
    ["watch:\n  <<: {version: 2}\n  version: 1\n  projects: []\n  relationships: []\n",
     YAML.dump(@data).sub(/^(\s*)url: (.*)$/) { |line| "#{Regexp.last_match(1)}<<: {url: https://github.com/different/repo}\n#{line}" },
     YAML.dump(@data).sub(/^(\s*)source: github$/) { |line| "#{Regexp.last_match(1)}<<: {source: rex}\n#{line}" }].each do |yaml|
      File.write(@manifest, yaml)
      invalid(code: "ArcanaWatch.load(#{@manifest.dump})")
      cli_failure(cli("doctor", "--watch", yaml: yaml), 2)
    end
  end

  def test_cli_json_is_exactly_registry_to_h_and_text_includes_disabled_relationships
    expected = valid
    assert_equal expected, JSON.parse(cli_success(cli("doctor", "--watch", "--format", "json")))
    [[], ["--format", "text"]].each do |format|
      text = cli_success(cli("doctor", "--watch", *format))
      assert_match(/watch.*valid|valid.*watch/i, text)
      %w[github rex alpha-github alpha-rex].each { |id| assert_includes text, id }
      assert_match(/disabled|enabled\s*[:=]\s*false/i, text)
      refute_match(/collected|collection complete|fetched|checked for updates/i, text)
    end
  end

  def test_cli_without_watch_section_returns_empty_registry
    @data.delete("watch")
    assert_equal({ "version" => 1, "projects" => [], "relationships" => [] },
                 JSON.parse(cli_success(cli("doctor", "--watch", "--format", "json"))))
  end

  def test_cli_invalid_invocations_are_exit_two_stderr_only
    [["--unknown"], ["--wat"], ["--for", "json"], ["--format"], ["--format", "yaml"],
     ["--format", "JSON"], ["extra"], ["--", "extra"], ["--dry-run"],
     ["--include-optional"], ["--no-casks"]].each do |arguments|
      cli_failure(cli("doctor", "--watch", *arguments), 2)
    end
    cli_failure(cli("doctor", "--wat"), 2)
  end

  def test_cli_configuration_errors_are_exit_two_and_do_not_leak_full_values
    watch["projects"][0]["url"] = "https://user:private-cli-secret@github.com/o/r"
    error = cli_failure(cli("doctor", "--watch", "--format", "json"), 2)
    refute_includes error, "private-cli-secret"
    error = cli_failure(cli("doctor", "--watch", yaml: "tap: [private-parser-secret\n"), 2)
    refute_includes error, "private-parser-secret"
    cli_failure(cli("doctor", "--watch", yaml: "watch:\n  version: 1\n  version: 1\n"), 2)
  end

  def test_help_is_scoped_and_does_not_read_manifest
    FileUtils.mkdir_p(@manifest)
    text = cli_success(cli("doctor", "--watch", "--help", yaml: nil))
    assert_match(/Usage:.*arcana doctor --watch/i, text)
    assert_includes text, "--format"
    assert_includes text, "json"
    assert_includes text, "text"
    refute_includes text, "--include-optional"
  end

  def test_manifest_io_failure_is_exit_one
    FileUtils.mkdir_p(@manifest)
    cli_failure(cli("doctor", "--watch", yaml: nil), 1)
  end

  def test_missing_or_empty_explicit_manifest_does_not_fall_back_to_bundled_data
    [File.join(@tmp, "missing.yaml"), ""].each do |path|
      cli_failure(cli("doctor", "--watch", env: { "ARCANA_TOOLS_YAML" => path }, yaml: nil), 1)
    end
  end

  # Layouts deliberately contain spaces and expose no brew prefix lookup.
  def layout(installed:, include_module: true)
    root = File.join(@tmp, installed ? "installed prefix" : "checkout copy")
    bin = File.join(root, installed ? "bin" : "scripts")
    share = installed ? File.join(root, "share", "arcana") : bin
    FileUtils.mkdir_p([bin, share])
    FileUtils.cp(ENTRYPOINT, File.join(bin, "arcana"))
    %w[arcana-source.rb arcana-dispatch.rb].each do |name|
      FileUtils.cp(File.join(SCRIPTS, name), File.join(share, name))
    end
    FileUtils.cp(MODULE_PATH, File.join(share, "arcana-watch.rb")) if include_module
    manifest = File.join(installed ? share : root, "tools.yaml")
    File.write(manifest, YAML.dump(@data))
    [File.join(bin, "arcana"), manifest]
  end

  def test_checkout_and_installed_share_discovery_use_existing_manifest_lookup
    expected = valid
    [false, true].each do |installed|
      script, = layout(installed: installed)
      out = cli_success(cli("doctor", "--watch", "--format", "json", script: script,
                            env: { "ARCANA_TOOLS_YAML" => nil }, yaml: nil))
      assert_equal expected, JSON.parse(out)
    end
  end

  def test_explicit_manifest_takes_precedence_over_installed_share_manifest
    script, = layout(installed: true)
    @data["watch"] = { "version" => 1, "projects" => [], "relationships" => [] }
    out = cli_success(cli("doctor", "--watch", "--format", "json", script: script))
    assert_equal @data.fetch("watch"), JSON.parse(out)
  end

  def test_normal_list_and_source_help_do_not_load_watch_module_or_validate_watch
    script, = layout(installed: true, include_module: false)
    @data["watch"] = { "version" => "deliberately invalid" }
    text = cli_success(cli("list", script: script))
    assert_includes text, "alpha"
    text = cli_success(cli("source", "--help", script: script))
    assert_match(/Usage: arcana source/, text)
  end

  def test_installed_share_discovery_through_symlink_public_entrypoint
    script, = layout(installed: true)
    public_bin = File.join(@tmp, "public bin")
    FileUtils.mkdir_p(public_bin)
    # Match Homebrew's public bin -> Cellar bin directory indirection.
    File.symlink(File.dirname(script), File.join(public_bin, "linked bin"))
    linked = File.join(public_bin, "linked bin", "arcana")
    out = cli_success(cli("doctor", "--watch", "--format", "json", script: linked,
                          env: { "ARCANA_TOOLS_YAML" => nil }, yaml: nil))
    assert_equal valid, JSON.parse(out)
  end

  def test_direct_file_symlink_entrypoint_discovers_installed_module
    script, = layout(installed: true)
    linked = File.join(@tmp, "public arcana")
    File.symlink(script, linked)
    out = cli_success(cli("doctor", "--watch", "--format", "json", script: linked,
                          env: { "ARCANA_TOOLS_YAML" => nil }, yaml: nil))
    assert_equal valid, JSON.parse(out)
  end

  def test_missing_module_fails_clearly_in_checkout_and_installed_layouts
    [false, true].each do |installed|
      script, = layout(installed: installed, include_module: false)
      error = cli_failure(cli("doctor", "--watch", script: script), 1)
      assert_match(/watch/i, error)
      assert_match(/missing|load|not found|cannot/i, error)
    end
  end

  def test_module_load_failure_is_exit_one
    script, = layout(installed: true, include_module: false)
    File.write(File.join(File.dirname(script), "..", "share", "arcana", "arcana-watch.rb"),
               "raise LoadError, 'watch module fixture unavailable'\n")
    error = cli_failure(cli("doctor", "--watch", script: script), 1)
    assert_match(/watch/i, error)
  end

  def test_formula_installs_watch_module_into_pkgshare
    formula = File.read(File.join(ROOT, "Formula", "arcana.rb"))
    assert_match(/pkgshare\.install\s+(?:(?!\n\s*(?:end|\w+\.install)).)*["']scripts\/arcana-watch\.rb["']/m, formula)
  end
end
