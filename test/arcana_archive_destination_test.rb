# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "support/method_stub"
require_relative "../scripts/arcana-archive-destination"

class ArcanaArchiveDestinationTest < Minitest::Test
  include ArcanaTestMethodStub

  def setup
    @tmp = Dir.mktmpdir("arcana-destination-", ENV.fetch("TMPDIR"))
    @home = File.join(@tmp, "home one")
    @notes = File.join(@tmp, "notes vault")
    FileUtils.mkdir_p(@notes)
    @store = Struct.new(:path).new(File.join(@tmp, "state", "updates", "state.json"))
    @default = File.join(File.dirname(@store.path), "changelogs")
    @data = {
      "formulae" => [{ "name" => "alpha" }],
      "watch" => {
        "version" => 1,
        "projects" => [{ "id" => "upstream", "adapter" => "github-releases", "url" => "https://github.com/owner/repo" }],
        "relationships" => [{ "id" => "alpha-upstream", "app" => "alpha", "source" => "upstream",
                              "type" => "upstream", "rationale" => "Release notes", "enabled" => true }]
      }
    }
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  end

  def registry(value = nil)
    data = Marshal.load(Marshal.dump(@data))
    data["watch"]["archive_directory"] = value unless value.nil?
    ArcanaWatch.registry(data)
  end

  def resolve(value = nil, env: {}, home: @home)
    ArcanaArchive::Destination.resolve(registry: registry(value), store: @store, env: env, home: home)
  end

  def freeze_tree(value)
    case value
    when Hash then value.each { |key, item| freeze_tree(key); freeze_tree(item) }
    when Array then value.each { |item| freeze_tree(item) }
    end
    value.freeze
  end

  def test_old_configuration_and_constructor_output_are_unchanged
    current = registry
    assert_nil current.archive_directory
    assert_equal %w[projects relationships version], current.to_h.keys.sort
    assert_equal current.to_h, ArcanaWatch::Registry.new(current.projects.values, current.relationships.values).to_h
    assert_equal({ "version" => 1, "projects" => [], "relationships" => [] }, ArcanaWatch.registry({}).to_h)
    assert_equal({ "root" => @default, "configured" => false }, resolve)
  end

  def test_literal_metacharacters_in_resolved_filesystem_bases_are_not_expansions
    home = File.join(@tmp, 'home $literal`name')
    notes = File.join(@tmp, 'notes $literal`name')
    FileUtils.mkdir_p(notes)
    assert_equal File.join(home, "archives"), resolve("~/archives", home: home)["root"]
    assert_equal File.join(notes, "archives"), resolve('${NOTES_DIR}/archives', env: { "NOTES_DIR" => notes })["root"]
    @store.path = File.join(home, "state/state.json")
    assert_equal File.join(home, "state/changelogs"), resolve["root"]
  end

  def test_configuration_is_detached_and_accepts_frozen_inputs
    value = +"~/Darkness/archives"
    @data["watch"]["archive_directory"] = value
    current = ArcanaWatch.registry(@data)
    refute value.frozen?
    value.replace("/different")
    assert_equal "~/Darkness/archives", current.archive_directory
    assert current.archive_directory.frozen?
    assert_equal current.archive_directory, current.to_h["archive_directory"]
    frozen = freeze_tree(Marshal.load(Marshal.dump(@data)))
    assert_equal "/different", ArcanaWatch.registry(frozen).archive_directory
    direct = ArcanaWatch::Registry.new([], [], archive_directory: "~/archives".freeze)
    assert_equal "~/archives", direct.archive_directory
  end

  def test_destination_changes_neither_coverage_nor_origins
    original = registry
    ["/archives", "~/Darkness/archives", '${NOTES_DIR}/Darkness/archives'].each do |value|
      changed = registry(value)
      assert_equal original.source_origins, changed.source_origins
      assert_equal original.coverage_generation("alpha-upstream"), changed.coverage_generation("alpha-upstream")
    end
  end

  def test_unknown_fields_and_explicit_nil_still_fail
    @data["watch"]["unknown"] = true
    assert_raises(ArcanaWatch::Error) { ArcanaWatch.registry(@data) }
    @data["watch"].delete("unknown")
    @data["watch"]["archive_directory"] = nil
    assert_raises(ArcanaWatch::Error) { ArcanaWatch.registry(@data) }
  end

  def test_portable_validation_is_lexical_and_returns_the_original_string
    forbidden = ->(*) { flunk "lexical validation must not consult filesystem or environment" }
    with_stub(File, :expand_path, forbidden) do
      with_stub(File, :directory?, forbidden) do
        with_stub(ENV, :[], forbidden) do
          ["/", "/archives with spaces", "~", "~/Darkness/archives", '${NOTES_DIR}/Darkness/archives',
           "/" + "a" * 4095, "/notes/\u00e9"].each do |value|
            assert_same value, ArcanaWatch.archive_directory!(value)
            assert_equal value, registry(value).archive_directory
          end
        end
      end
    end
  end

  def test_lexical_rejections_do_not_disclose_authored_values
    invalid = [nil, false, 4, "", " ", "relative", "./notes", "~other/notes", "~/", '${NOTES_DIR}/',
               '${NOTES_DIR}', '$NOTES_DIR/notes', '${OTHER}/notes', '/notes/$OTHER', '/notes/$(secret)',
               '/notes/`secret`', "/notes/", "/notes//archive", "//notes", "/notes/./archive",
               "/notes/../archive", "~/../archive", '${NOTES_DIR}/../archive', "/notes\nprivate",
               "/notes\u200bprivate", "/" + "a" * 4096, "/bad\xff".dup.force_encoding("UTF-8")]
    invalid.each do |value|
      error = assert_raises(ArcanaWatch::Error) { ArcanaWatch.archive_directory!(value) }
      refute_includes error.message, "secret"
      error = assert_raises(ArcanaArchive::UsageError) { resolve(env: { "ARCANA_CHANGELOG_DIR" => value }) }
      refute_includes error.message, "secret"
    end
  end

  def test_override_precedence_and_explicit_default_are_configured
    override = File.join(@tmp, "override")
    assert_equal({ "root" => override, "configured" => true },
                 resolve("/configured", env: { "ARCANA_CHANGELOG_DIR" => override }))
    assert_equal({ "root" => "/configured", "configured" => true }, resolve("/configured"))
    assert_equal({ "root" => @default, "configured" => true }, resolve(@default))
    assert_equal({ "root" => @default, "configured" => true }, resolve(env: { "ARCANA_CHANGELOG_DIR" => @default }))
    ["", nil, "relative"].each do |value|
      assert_raises(ArcanaArchive::UsageError) { resolve("/configured", env: { "ARCANA_CHANGELOG_DIR" => value }) }
    end
  end

  def test_home_relocation_keeps_portable_configuration
    value = "~/Darkness/archives"
    config = registry(value)
    [@home, File.join(@tmp, "home two")].each do |home|
      result = ArcanaArchive::Destination.resolve(registry: config, store: @store, env: {}, home: home)
      assert_equal({ "root" => File.join(home, "Darkness", "archives"), "configured" => true }, result)
      refute File.exist?(home)
    end
    assert_equal value, config.archive_directory
    assert_equal @home, resolve("~")["root"]
    assert_equal "/archives", resolve("~/archives", home: "/")["root"]
    ["relative", "~/nested", "/home/../other", ""].each do |home|
      assert_raises(ArcanaArchive::UsageError) { resolve(value, home: home) }
    end
  end

  def test_notes_prefix_requires_an_existing_absolute_normalized_vault_without_creating_it
    portable = '${NOTES_DIR}/Darkness/archives'
    assert_equal({ "root" => File.join(@notes, "Darkness", "archives"), "configured" => true },
                 resolve(portable, env: { "NOTES_DIR" => @notes }))
    assert_equal File.join(@notes, "Darkness", "archives"),
                 resolve(env: { "ARCANA_CHANGELOG_DIR" => portable, "NOTES_DIR" => @notes })["root"]
    refute File.exist?(File.join(@notes, "Darkness"))
    missing = File.join(@tmp, "missing vault")
    [nil, "", missing, __FILE__, "relative", "~/notes", @notes + "/", @notes + "/../notes"].each do |notes|
      assert_raises(ArcanaArchive::UsageError) { resolve(portable, env: { "NOTES_DIR" => notes }) }
      refute File.exist?(missing)
    end
    assert_raises(ArcanaArchive::UsageError) { resolve(portable) }
    with_stub(File, :directory?, ->(*) { raise Errno::EACCES, "private-authored-value" }) do
      error = assert_raises(ArcanaArchive::UsageError) { resolve(portable, env: { "NOTES_DIR" => @notes }) }
      refute_includes error.message, "private-authored-value"
    end
  end

  def test_default_and_non_notes_override_ignore_global_notes_root
    with_stub(File, :directory?, ->(*) { flunk "unused NOTES_DIR must not be inspected" }) do
      [@notes, "", "/missing"].each do |notes|
        assert_equal({ "root" => @default, "configured" => false }, resolve(env: { "NOTES_DIR" => notes }))
        assert_equal({ "root" => "/explicit", "configured" => true },
                     resolve(env: { "NOTES_DIR" => notes, "ARCANA_CHANGELOG_DIR" => "/explicit" }))
      end
      assert_equal File.join(@home, "archives"), resolve(env: { "ARCANA_CHANGELOG_DIR" => "~/archives" })["root"]
    end
    refute File.exist?(File.dirname(@store.path))
  end
end
