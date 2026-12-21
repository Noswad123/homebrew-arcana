# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "rbconfig"
require "socket"
require_relative "../scripts/arcana-brew-helper"

# Only these narrow doubles can mutate anything, and only beneath the fixture root.
module ArcanaBrewHelperTestDoubles
end

class ArcanaBrewHelperTestDoubles::Tab
  attr_accessor :source
  attr_reader :tabfile
  class << self
    attr_accessor :lose_field, :loss_on_canonical, :mutate_source_on_canonical, :writes

    def from_file_content(bytes, path)
      data = JSON.parse(bytes)
      data.fetch("source")["tap"] = data["tapped_from"] if data["tapped_from"]
      new(data, path)
    end
  end

  def initialize(data, path)
    @data = data
    @path = path
    @tabfile = path
    @source = data.fetch("source")
  end

  def to_json(*)
    source.delete("path") if self.class.mutate_source_on_canonical && source["tap"] == ArcanaBrewHelper::CANONICAL
    data = @data.merge("source" => source)
    data.delete("unknown") if self.class.lose_field || (self.class.loss_on_canonical && source["tap"] == ArcanaBrewHelper::CANONICAL)
    JSON.generate(data)
  end

  def write
    self.class.writes << @path.to_s
    File.write(@path, to_json)
  end
end

class ArcanaBrewHelperTestDoubles::Keg
  class << self
    attr_accessor :on_lock, :calls, :omit_link, :link_roots

    def keg_link_directories
      link_roots || %w[bin etc include lib sbin share var]
    end
  end

  def initialize(path)
    @path = path.to_s
    @name = File.basename(File.dirname(@path))
  end

  def lock
    callback = self.class.on_lock
    self.class.on_lock = nil
    callback&.call
    yield
  end

  def aliases
    JSON.parse(File.read(File.join(@path, "INSTALL_RECEIPT.json"))).fetch("aliases", [])
  end

  def oldname_opt_records
    Dir.glob(File.join(HOMEBREW_PREFIX, "opt", "*")).select do |path|
      File.symlink?(path) && File.basename(path) != @name && File.dirname(File.realpath(path)) == File.dirname(@path)
    end
  end

  def replace_link(path, target)
    FileUtils.mkdir_p(File.dirname(path))
    File.unlink(path) if File.symlink?(path)
    File.symlink(target, path)
  end

  def link(verbose: false, dry_run: false, overwrite: false)
    raise "dry run not used by helper" if dry_run
    raise "overwrite forbidden" if overwrite
    self.class.calls << ["link", @path]
    optlink(overwrite: false)
    %w[etc bin sbin include share lib Frameworks].each do |root|
      base = File.join(@path, root)
      next unless File.directory?(base)
      FileUtils.mkdir_p(File.join(HOMEBREW_PREFIX, root))
      Find.find(base) do |src|
        next if src == base
        relative = src.delete_prefix("#{base}/")
        dst = File.join(HOMEBREW_PREFIX, root, relative)
        Find.prune if dst == self.class.omit_link
        if File.directory?(src) && !File.symlink?(src)
          next if File.directory?(dst) && !File.symlink?(dst)
          if root == "etc" || (root == "share" && (relative.match?(%r{\A(?:man(?:/man\d)?|zsh(?:/.*)?|fish(?:/.*)?|doc)\z}))) ||
             (root == "lib" && relative == "pkgconfig") ||
             (root == "Frameworks" && relative.match?(%r{[^/]*\.framework(/Versions)?$}))
            FileUtils.mkdir_p(dst)
            next
          end
          Find.prune if %w[bin sbin].include?(root) || File.extname(src) == ".app"
          raise "collision" if File.exist?(dst) || File.symlink?(dst)
          replace_link(dst, src)
          Find.prune
        end
        raise "collision" if File.exist?(dst) || File.symlink?(dst)
        replace_link(dst, src)
      end
    end
    replace_link(File.join(HOMEBREW_PREFIX, "var/homebrew/linked", @name), @path)
  end

  def unlink(verbose: false, dry_run: false)
    raise "dry run not used by helper" if dry_run
    self.class.calls << ["unlink", @path]
    directories = []
    self.class.keg_link_directories.each do |root|
      base = File.join(@path, root)
      next unless File.exist?(base)
      Find.find(base) do |src|
        dst = File.join(HOMEBREW_PREFIX, src.delete_prefix("#{@path}/"))
        if File.symlink?(dst)
          next unless File.expand_path(File.readlink(dst), File.dirname(dst)) == src
          File.unlink(dst)
          Find.prune if File.directory?(src)
        elsif File.directory?(dst)
          directories << dst unless self.class.keg_link_directories.include?(src.delete_prefix("#{@path}/"))
        end
      end
    end
    directories.reverse_each { |dir| Dir.rmdir(dir) if Dir.empty?(dir) }
    File.unlink(File.join(HOMEBREW_PREFIX, "var/homebrew/linked", @name))
  end

  def optlink(verbose: false, dry_run: false, overwrite: false)
    raise "dry run not used by helper" if dry_run
    raise "overwrite forbidden" if overwrite
    self.class.calls << ["optlink", @path]
    ([@name] + aliases).each { |name| replace_link(File.join(HOMEBREW_PREFIX, "opt", name), @path) }
  end

  def remove_opt_record
    self.class.calls << ["remove_opt_record", @path]
    File.unlink(File.join(HOMEBREW_PREFIX, "opt", @name))
  end
end

class ArcanaBrewHelperTestDoubles::Tap
  Entry = Struct.new(:name, :path, :formula_files) do
    def installed?
      path.directory?
    end
  end
  class << self
    attr_accessor :entries, :expected_paths

    def each(&block)
      entries.values.each(&block)
    end

    def fetch(name)
      entries[name] || Entry.new(name, Pathname.new(expected_paths.fetch(name)), [])
    end
  end
end

module ArcanaBrewHelperTestDoubles::Formulary
  class << self
    attr_accessor :identity

    def factory(path)
      Struct.new(:name, :tap, :path).new(identity || File.basename(path, ".rb"),
                                        Tap.fetch(ArcanaBrewHelper::CANONICAL), path)
    end
  end
end

class ArcanaBrewHelperTest < Minitest::Test
  HELPER = ArcanaBrewHelper
  OLD = HELPER::LEGACY
  NEW = HELPER::CANONICAL

  def setup
    @tmp = Dir.mktmpdir("arcana-helper-", ENV.fetch("TMPDIR"))
    @prefix = File.join(@tmp, "prefix")
    @cellar = File.join(@prefix, "Cellar")
    FileUtils.mkdir_p([@cellar, File.join(@prefix, "bin"), File.join(@prefix, "opt"),
                      File.join(@prefix, "var/homebrew/linked")])
    @original_constants = {}
    { HOMEBREW_PREFIX: @prefix, HOMEBREW_CELLAR: @cellar, HOMEBREW_CASKROOM: File.join(@prefix, "Caskroom"),
      HOMEBREW_REPOSITORY: File.join(@tmp, "repository"), HOMEBREW_VERSION: "test-version",
      Tab: ArcanaBrewHelperTestDoubles::Tab, Keg: ArcanaBrewHelperTestDoubles::Keg,
      Tap: ArcanaBrewHelperTestDoubles::Tap, Formulary: ArcanaBrewHelperTestDoubles::Formulary }.each do |key, value|
      @original_constants[key] = if (autoload = Object.autoload?(key))
        [:autoload, autoload]
      elsif Object.const_defined?(key, false)
        [:value, Object.const_get(key, false)]
      else
        [:undefined, nil]
      end
      Object.send(:remove_const, key) if Object.const_defined?(key, false)
      Object.const_set(key, value)
    end
    @git = {}
    Tap.entries = {}
    Tap.expected_paths = {}
    [OLD, NEW, "other/tap"].each do |name|
      root = File.join(@tmp, name)
      FileUtils.mkdir_p(File.join(root, "Formula"))
      formula = File.join(root, "Formula", "yggdrasil.rb")
      File.write(formula, "class Yggdrasil < Formula; end\n")
      Tap.entries[name] = Tap::Entry.new(name, Pathname.new(root), [Pathname.new(formula)])
      Tap.expected_paths[name] = root
      @git[root] = { "status" => "", "stash" => "", "rev-parse" => "upstream",
                     "rev-list" => "0", "remote" => "https://github.com/Noswad123/homebrew-arcana.git" }
    end
    @original_git = HELPER.method(:git)
    data = @git
    HELPER.define_singleton_method(:git) { |path, *args, **_| data.fetch(path).fetch(args.first) }
    Tab.lose_field = false
    Tab.loss_on_canonical = false
    Tab.mutate_source_on_canonical = false
    Tab.writes = []
    Formulary.identity = nil
    Keg.on_lock = nil
    Keg.calls = []
    Keg.omit_link = nil
    Keg.link_roots = nil
    make_keg("1.0")
    make_keg("2.0")
  end

  def teardown
    HELPER.define_singleton_method(:git, @original_git) if @original_git
    @original_constants&.each do |key, (kind, value)|
      Object.send(:remove_const, key) if Object.const_defined?(key, false)
      Object.const_set(key, value) if kind == :value
      Object.autoload(key, value) if kind == :autoload
    end
  ensure
    FileUtils.remove_entry(@tmp) if @tmp
  end

  def make_keg(version, name = "yggdrasil", tap = OLD)
    path = File.join(@cellar, name, version)
    FileUtils.mkdir_p(File.join(path, "bin"))
    File.write(File.join(path, "bin", "ygg"), "#!/bin/sh\n")
    File.chmod(0o755, File.join(path, "bin", "ygg"))
    %w[sbin/ygg-admin share/man/man1/ygg.1 share/zsh/site-functions/_ygg
       share/fish/vendor_completions.d/ygg.fish etc/bash_completion.d/ygg
       lib/pkgconfig/ygg.pc include/yggdrasil/ygg.h].each do |relative|
      FileUtils.mkdir_p(File.dirname(File.join(path, relative)))
      File.write(File.join(path, relative), "fixture #{version}\n")
    end
    source = File.join(Tap.fetch(OLD).path, "Formula", "#{name}.rb")
    File.write(File.join(path, HELPER::RECEIPT), JSON.generate("source" => { "tap" => tap, "path" => source }, "unknown" => [1, { "keep" => true }]))
    path
  end

  def request(operation, **fields)
    HELPER.run({ "protocol" => 1, "operation" => operation }.merge(fields.transform_keys(&:to_s)))
  end

  def inventory(names = ["yggdrasil"])
    request("inventory", names: names)
  end

  def record
    inventory.fetch("receipts").find { |entry| entry["name"] == "yggdrasil" && entry["version"] == "1.0" }
  end

  def snapshot
    inventory.fetch("kegs").fetch("yggdrasil")
  end

  def link(version)
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil", version))).link
  end

  def restore(before, expected = snapshot)
    request("restore_links", name: "yggdrasil", before: before, expected: expected)
  end

  def with_directory_groups(gids, groups: Process.groups)
    original_lstat = File.method(:lstat)
    original_groups = Process.method(:groups)
    File.define_singleton_method(:lstat) do |path|
      stat = original_lstat.call(path)
      gid = gids[path]
      stat.define_singleton_method(:gid) { gid } if stat.directory? && gid
      stat
    end
    Process.define_singleton_method(:groups) { groups }
    yield
  ensure
    File.define_singleton_method(:lstat, original_lstat)
    Process.define_singleton_method(:groups, original_groups)
  end

  def test_protocol_and_path_traversal_rejected
    assert_raises(HELPER::Error) { HELPER.run("protocol" => 2) }
    ["../oops", "/abs", "a/b", ".", "", "a\n"].each do |name|
      assert_raises(HELPER::Error) { inventory([name]) }
    end
    assert_raises(HELPER::Error) { request("arbitrary") }
    assert_raises(HELPER::Error) { request("inventory", names: [], extra: "x" * HELPER::LIMIT) }
  end

  def test_fixture_restores_exact_globals_and_uses_independent_doubles
    originals = @original_constants.keys.to_h { |key| [key, Object.const_get(key, false)] }
    fixture = self.class.new("nested fixture")
    begin
      fixture.setup
      prefix = fixture.instance_variable_get(:@prefix)
      assert_equal prefix, HOMEBREW_PREFIX
      assert_equal File.join(prefix, "Caskroom"), HOMEBREW_CASKROOM
      assert_equal File.join(prefix, "Cellar"), HOMEBREW_CELLAR
      assert_equal File.join(fixture.instance_variable_get(:@tmp), "repository"), HOMEBREW_REPOSITORY
      assert_equal "test-version", HOMEBREW_VERSION
      %i[Tab Keg Tap].each do |key|
        assert_same Object, Object.const_get(key, false).superclass
      end
    ensure
      fixture.teardown
    end
    originals.each { |key, value| assert_same value, Object.const_get(key, false), key.to_s }
  end

  def test_inventory_includes_all_retained_owned_receipts_and_real_alias_command
    make_keg("3.0", "unlisted")
    link("1.0")
    result = inventory
    assert_empty result.fetch("blockers")
    assert_equal 3, result.fetch("receipts").size
    assert_equal %w[1.0 2.0], result.dig("kegs", "yggdrasil", "versions")
    assert_includes snapshot.fetch("links").keys, File.join(@prefix, "bin/ygg")
    assert_includes snapshot.fetch("links").keys, File.join(@prefix, "share/man/man1/ygg.1")
    assert_equal({ "receipt_api" => true, "exact_links" => true }, result.fetch("capabilities"))
    Tap.entries.delete(NEW)
    assert_equal({ "installed" => false, "path" => Tap.expected_paths.fetch(NEW) }, inventory.fetch("taps").fetch(NEW))
  end

  def with_no_entry_reads(paths)
    originals = %i[open read binread realpath stat exist? directory? file?].to_h { |method| [method, File.method(method)] }
    children = Dir.method(:children)
    originals.each do |method, original|
      File.define_singleton_method(method) do |path, *args, **kwargs, &block|
        raise "unexpected entry access: #{path}" if paths.include?(path.to_s)
        original.call(path, *args, **kwargs, &block)
      end
    end
    Dir.define_singleton_method(:children) do |path, *args, **kwargs|
      raise "unexpected entry traversal: #{path}" if paths.include?(path.to_s)
      children.call(path, *args, **kwargs)
    end
    yield
  ensure
    originals.each { |method, original| File.define_singleton_method(method, original) }
    Dir.define_singleton_method(:children, children)
  end

  def test_inventory_ignores_regular_metadata_files_at_both_levels_without_reads
    expected = inventory
    markers = [@cellar, File.join(@cellar, "yggdrasil")].flat_map do |root|
      %w[.keepme .DS_Store README].map do |name|
        path = File.join(root, name)
        bytes = "housekeeping #{name}\x00\xff".b
        File.binwrite(path, bytes)
        File.chmod(0o640, path)
        [path, bytes, File.lstat(path).mode]
      end
    end
    with_no_entry_reads(markers.map(&:first)) do
      result = inventory
      assert_empty result.fetch("blockers")
      assert_equal expected.fetch("receipts"), result.fetch("receipts")
      assert_equal expected.fetch("kegs"), result.fetch("kegs")
    end
    markers.each do |path, bytes, mode|
      assert_equal bytes, File.binread(path)
      assert_equal mode, File.lstat(path).mode
    end
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_marker_only_cellar_allows_missing_package_empty_snapshot
    FileUtils.remove_entry(File.join(@cellar, "yggdrasil"))
    markers = %w[.keepme .DS_Store README].map do |name|
      path = File.join(@cellar, name)
      File.write(path, "keep #{name}")
      [path, File.binread(path), File.lstat(path).mode]
    end
    with_no_entry_reads(markers.map(&:first)) do
      result = inventory(["arcana"])
      assert_empty result.fetch("blockers")
      assert_empty result.fetch("receipts")
      state = result.fetch("kegs").fetch("arcana")
      expected = { "versions" => [], "linked" => nil, "opt" => nil, "receipts" => {},
                   "links" => {}, "link_state" => {}, "opt_links" => {} }
      assert_equal expected, state.reject { |key, _| key == "fingerprint" }
      HELPER.send(:validate_snapshot!, state)
    end
    markers.each do |path, bytes, mode|
      assert_equal bytes, File.binread(path)
      assert_equal mode, File.lstat(path).mode
    end
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_metadata_named_symlinks_are_blocked_without_following_at_both_levels
    outside = File.join(@tmp, "outside")
    FileUtils.mkdir_p(outside)
    sentinel = File.join(outside, "sentinel")
    File.write(sentinel, "outside untouched")
    mode = File.lstat(sentinel).mode
    [@cellar, File.join(@cellar, "yggdrasil")].each do |root|
      [outside, sentinel, File.join(outside, "missing")].each do |target|
        path = File.join(root, ".keepme")
        File.symlink(target, path)
        with_no_entry_reads([path, outside, sentinel, target]) do
          result = inventory
          assert_includes result.fetch("blockers"), "#{root == @cellar ? '.keepme' : 'yggdrasil/.keepme'}: symlink refused: #{path}"
          if root != @cellar
            error = assert_raises(HELPER::Error) { HELPER.send(:snapshot, "yggdrasil") }
            assert_match(/symlink refused/, error.message)
          end
        end
        assert_equal target, File.readlink(path)
        assert_equal "outside untouched", File.read(sentinel)
        assert_equal mode, File.lstat(sentinel).mode
        refute File.exist?(File.join(outside, "missing"))
        File.unlink(path)
      end
    end
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_unexpected_fifo_and_socket_entries_are_blocked_at_both_levels
    [@cellar, File.join(@cellar, "yggdrasil")].each do |root|
      path = File.join(root, ".keepme")
      [:fifo, :socket].each do |type|
        server = nil
        if type == :fifo
          File.mkfifo(path)
        else
          server = Dir.chdir(root) { UNIXServer.new(".keepme") }
        end
        with_no_entry_reads([path]) do
          result = inventory
          assert result.fetch("blockers").any? { |message| message.include?("unexpected Cellar entry") && message.include?(path) }
        end
        assert_equal type.to_s, File.lstat(path).ftype
      ensure
        server&.close
        File.unlink(path) if File.exist?(path)
      end
    end
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_invalid_directory_names_are_not_ignored_as_metadata
    [@cellar, File.join(@cellar, "yggdrasil")].each do |root|
      path = File.join(root, ".keepme")
      Dir.mkdir(path)
      result = inventory
      assert result.fetch("blockers").any? { |message| message.include?(".keepme: invalid") }
      assert File.lstat(path).directory?
      Dir.rmdir(path)
    end
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_metadata_does_not_hide_missing_or_malformed_version_receipts
    rack = File.join(@cellar, "yggdrasil")
    marker = File.join(rack, ".keepme")
    File.write(marker, "keep")
    mode = File.lstat(marker).mode
    version = File.join(rack, "3.0")
    Dir.mkdir(version)
    receipt = File.join(version, HELPER::RECEIPT)
    [nil, "not json"].each do |bytes|
      File.write(receipt, bytes) if bytes
      with_no_entry_reads([marker]) do
        result = inventory
        assert result.fetch("blockers").any? { |message| message.start_with?("yggdrasil/3.0:") }
        refute result.fetch("kegs").key?("yggdrasil")
      end
    end
    assert_equal "keep", File.read(marker)
    assert_equal mode, File.lstat(marker).mode
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_explicitly_selected_regular_file_rack_is_blocked_not_missing
    rack = File.join(@cellar, "arcana")
    File.write(rack, "not a rack")
    File.chmod(0o640, rack)
    mode = File.lstat(rack).mode
    with_no_entry_reads([rack]) do
      result = inventory(["arcana"])
      assert_includes result.fetch("blockers"), "arcana: not a directory: #{rack}"
      refute result.fetch("kegs").key?("arcana")
    end
    assert_equal "not a rack", File.read(rack)
    assert_equal mode, File.lstat(rack).mode
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_all_taps_checked_for_local_work_and_origin_is_exact
    root = Tap.fetch("other/tap").path.to_s
    @git[root]["status"] = "?? local"
    @git[root]["stash"] = "stash-id"
    @git[root]["rev-list"] = "2"
    assert_equal 3, inventory.fetch("taps").fetch("other/tap").fetch("problems").size
    canonical = @git.fetch(Tap.fetch(NEW).path.to_s)
    %w[https://github.com/Noswad123/homebrew-arcana.git.evil https://evil/github.com/Noswad123/homebrew-arcana.git https://github.com/Noswad123/homebrew-jamal-arcana.git].each do |remote|
      canonical["remote"] = remote
      assert_includes inventory.dig("taps", NEW, "problems"), "unexpected origin remote"
    end
    canonical["remote"] = "git@github.com:Noswad123/homebrew-arcana.git"
    assert inventory.dig("taps", NEW, "clean")
    @git[Tap.fetch(OLD).path.to_s]["remote"] = "https://github.com/Noswad123/homebrew-jamal-arcana.git"
    assert inventory.dig("taps", OLD, "clean")
  end

  def test_virtual_core_taps_are_skipped_without_requiring_checkouts
    %w[homebrew/core homebrew/cask other/absent].each do |name|
      path = Pathname.new(File.join(@tmp, "virtual", name))
      Tap.entries[name] = Tap::Entry.new(name, path, [])
    end
    @git.fetch(Tap.fetch(NEW).path.to_s)["status"] = " M scripts/arcana-brew-helper.rb"
    result = inventory
    assert_equal 1, result.fetch("protocol")
    refute result.key?("error")
    assert_includes result.fetch("blockers"), "#{NEW}: dirty, staged, untracked or unmerged files"
    %w[homebrew/core homebrew/cask other/absent].each do |name|
      refute result.fetch("taps").key?(name)
      refute Tap.fetch(name).path.exist?
    end
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_enumerated_absent_arcana_taps_keep_trusted_expected_paths
    [OLD, NEW].each { |name| FileUtils.remove_entry(Tap.fetch(name).path) }
    result = inventory
    [OLD, NEW].each do |name|
      assert_equal({ "installed" => false, "path" => Tap.expected_paths.fetch(name) }, result.fetch("taps").fetch(name))
      refute Tap.fetch(name).path.exist?
    end
    assert_empty result.fetch("blockers")
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_unsafe_caskroom_is_an_inventory_blocker_not_a_protocol_failure
    root = File.join(@prefix, "Caskroom")
    FileUtils.mkdir_p(root)
    File.chmod(0o777, root)
    result = inventory
    assert_equal 1, result.fetch("protocol")
    refute result.key?("error")
    assert_includes result.fetch("blockers"), "cask receipts: unsafe owner or writable path: #{root}"
    assert result.fetch("kegs").key?("yggdrasil")
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_trusted_group_writable_homebrew_directories_are_supported
    link("1.0")
    directories = [@prefix, @cellar] + %w[bin opt Caskroom].map { |name| File.join(@prefix, name) }
    FileUtils.mkdir_p(directories)
    directories.each { |path| File.chmod(0o775, path) }
    Keg.calls = []
    result = inventory
    assert_empty result.fetch("blockers")
    assert_equal "1.0", result.dig("kegs", "yggdrasil", "linked")
    assert_equal 2, result.fetch("receipts").size
    receipt = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    assert_equal 0o644, File.stat(receipt).mode & 0o777
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_supplementary_prefix_group_is_supported
    directories = [@prefix, @cellar] + %w[bin opt Caskroom].map { |name| File.join(@prefix, name) }
    FileUtils.mkdir_p(directories)
    directories.each { |path| File.chmod(0o775, path) }
    admin_gid = (Process.groups + [Process.gid, Process.egid]).max + 1
    refute_equal Process.gid, admin_gid
    refute_equal Process.egid, admin_gid
    with_directory_groups(directories.to_h { |path| [path, admin_gid] }, groups: Process.groups + [admin_gid]) do
      result = inventory
      assert_empty result.fetch("blockers")
      assert result.fetch("kegs").key?("yggdrasil")
      assert_equal 2, result.fetch("receipts").size
      assert_empty Keg.calls
      assert_empty Tab.writes
    end
  end

  def test_group_writable_directory_must_match_prefix_group_even_if_process_is_member
    File.chmod(0o775, @cellar)
    foreign_gid = (Process.groups + [Process.gid, Process.egid]).max + 1
    [Process.groups, Process.groups + [foreign_gid]].each do |groups|
      with_directory_groups({ @cellar => foreign_gid }, groups: groups) do
        result = inventory
        assert result.fetch("blockers").any? { |message| message.include?("unsafe owner or writable path: #{@cellar}") }
        refute result.fetch("kegs").key?("yggdrasil")
        assert_empty Keg.calls
        assert_empty Tab.writes
      end
    end
  end

  def test_prefix_group_membership_is_required_even_without_group_write
    File.chmod(0o755, @prefix)
    foreign_gid = (Process.groups + [Process.gid, Process.egid]).max + 1
    with_directory_groups({ @prefix => foreign_gid }) do
      error = assert_raises(HELPER::Error) { inventory }
      assert_match(/unsafe Homebrew prefix/, error.message)
      assert_empty Keg.calls
      assert_empty Tab.writes
    end
  end

  def test_world_writable_directories_and_prefix_remain_refused
    directories = [@cellar] + %w[bin opt Caskroom].map { |name| File.join(@prefix, name) }
    FileUtils.mkdir_p(directories)
    directories.each do |path|
      mode = File.stat(path).mode & 0o777
      File.chmod(0o777, path)
      result = inventory
      assert result.fetch("blockers").any? { |message| message.include?("unsafe owner or writable path: #{path}") }
      assert_empty Keg.calls
      assert_empty Tab.writes
      File.chmod(mode, path)
    end
    File.chmod(0o777, @prefix)
    error = assert_raises(HELPER::Error) { inventory }
    assert_match(/unsafe Homebrew prefix/, error.message)
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_trusted_group_writable_receipt_file_is_still_refused
    original = record
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    File.chmod(0o664, path)
    result = inventory
    assert result.fetch("blockers").any? { |message| message.include?("unsafe owner or writable path: #{path}") }
    assert_raises(HELPER::Error) { request("reconcile", record: original) }
    assert_equal original.fetch("bytes"), File.read(path)
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_foreign_prefix_owner_is_refused
    original = File.method(:lstat)
    prefix = @prefix
    File.define_singleton_method(:lstat) do |path|
      stat = original.call(path)
      stat.define_singleton_method(:uid) { Process.uid + 1 } if path == prefix
      stat
    end
    error = assert_raises(HELPER::Error) { inventory }
    assert_match(/unsafe Homebrew prefix/, error.message)
    assert_empty Keg.calls
    assert_empty Tab.writes
  ensure
    File.define_singleton_method(:lstat, original) if original
  end

  def test_reconcile_and_compare_swap_restore_preserve_unrelated_fields
    original = record
    post = request("reconcile", record: original).fetch("receipt")
    assert_equal NEW, post.fetch("tap")
    assert_equal JSON.parse(original["bytes"])["unknown"], JSON.parse(post["bytes"])["unknown"]
    assert_equal original["id"], post["id"]
    assert_raises(HELPER::Error) { request("reconcile", record: original) }
    assert_raises(HELPER::Error) { request("restore_receipt", record: original, expected_sha256: "0" * 64) }
    restored = request("restore_receipt", record: original, expected_sha256: post["sha256"]).fetch("receipt")
    assert_equal JSON.parse(original["bytes"]), JSON.parse(restored["bytes"])
  end

  def test_roundtrip_field_loss_refuses_before_write
    original = record
    Tab.lose_field = true
    error = assert_raises(HELPER::Error) { request("reconcile", record: original) }
    assert_match(/round trip/, error.message)
    assert_equal original, record
  end

  def test_inventory_preflights_all_legacy_tabs_before_canonical_tap_exists
    make_keg("3.0", "unscoped")
    expected = inventory([]).fetch("receipts")
    FileUtils.remove_entry(Tap.fetch(NEW).path)
    Tap.entries.delete(NEW)
    ["lose_field", "loss_on_canonical"].each do |mode|
      Tab.lose_field = false
      Tab.loss_on_canonical = false
      Tab.public_send("#{mode}=", true)
      result = inventory([])
      assert_equal expected, result.fetch("receipts")
      assert_equal 3, result.fetch("blockers").count { |message| message.include?("receipt preflight") }
      assert result.fetch("blockers").any? { |message| message.include?("formula/unscoped/3.0") }
      assert_equal({ "installed" => false, "path" => Tap.expected_paths.fetch(NEW) }, result.fetch("taps").fetch(NEW))
      refute File.exist?(Tap.expected_paths.fetch(NEW))
      assert_empty Tab.writes
      assert_empty Keg.calls
      expected.each do |record|
        assert_equal record["bytes"], File.read(File.join(@cellar, record["name"], record["version"], HELPER::RECEIPT))
      end
    end
  end

  def test_tab_cannot_mutate_the_planned_source_to_hide_field_loss
    original = record
    Tab.mutate_source_on_canonical = true
    result = inventory([])
    assert_equal 2, result.fetch("blockers").count { |message| message.include?("Tab serialization changes unrelated receipt fields") }
    assert_equal original, result.fetch("receipts").find { |entry| entry["version"] == "1.0" }
    assert_raises(HELPER::Error) { request("reconcile", record: original) }
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_inventory_blocks_unsupported_tab_api_globally
    Tab.send(:private, :write)
    result = inventory([])
    refute result.dig("capabilities", "receipt_api")
    assert_equal 2, result.fetch("blockers").count { |message| message.include?("unsupported receipt API") }
    assert_empty Keg.calls
    assert_empty Tab.writes
  ensure
    Tab.send(:public, :write)
  end

  def test_inventory_blocks_unsupported_receipt_lock_api_even_without_scoped_kegs
    Keg.send(:private, :lock)
    result = inventory([])
    refute result.dig("capabilities", "receipt_api")
    assert_equal 2, result.fetch("blockers").count { |message| message.include?("unsupported receipt API") }
    assert_empty Keg.calls
    assert_empty Tab.writes
  ensure
    Keg.send(:public, :lock)
  end

  def test_absent_legacy_tap_path_is_trusted_and_allows_canonical_only_repair
    legacy_path = Tap.fetch(OLD).path.to_s
    FileUtils.remove_entry(legacy_path)
    Tap.entries.delete(OLD)
    result = inventory
    assert_empty result.fetch("blockers")
    assert_equal({ "installed" => false, "path" => legacy_path }, result.fetch("taps").fetch(OLD))
    refute File.exist?(legacy_path)
    original = result.fetch("receipts").find { |entry| entry["version"] == "1.0" }
    repaired = request("reconcile", record: original).fetch("receipt")
    assert_equal NEW, repaired.fetch("tap")
    assert_equal File.join(Tap.fetch(NEW).path, "Formula/yggdrasil.rb"), repaired.fetch("source_path")
    assert_equal legacy_path, result.dig("taps", OLD, "path")
    assert_equal OLD, JSON.parse(original.fetch("bytes")).dig("source", "tap")
    assert_empty Keg.calls
  end

  def test_absent_legacy_path_is_not_inferred_from_untrusted_receipt_path
    legacy_path = Tap.fetch(OLD).path.to_s
    FileUtils.remove_entry(legacy_path)
    Tap.entries.delete(OLD)
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    data = JSON.parse(File.read(path))
    data.fetch("source")["path"] = "/untrusted/Formula/yggdrasil.rb"
    bytes = JSON.generate(data)
    File.write(path, bytes)
    result = inventory
    assert_equal({ "installed" => false, "path" => legacy_path }, result.fetch("taps").fetch(OLD))
    assert result.fetch("blockers").any? { |message| message.include?("unsupported receipt source.path") }
    assert_equal bytes, File.read(path)
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_nil_source_path_supported_but_unrelated_path_and_unknown_identity_refused
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    data = JSON.parse(File.read(path))
    data["source"]["path"] = "/unrelated/source.rb"
    File.write(path, JSON.generate(data))
    assert_raises(HELPER::Error) { request("reconcile", record: record) }
    data["source"]["path"] = nil
    File.write(path, JSON.generate(data))
    Formulary.identity = "different"
    assert_raises(HELPER::Error) { request("reconcile", record: record) }
    Formulary.identity = nil
    assert_nil request("reconcile", record: record).dig("receipt", "source_path")
    make_keg("1", "unknown")
    unknown = inventory.fetch("receipts").find { |entry| entry["name"] == "unknown" }
    assert_raises(HELPER::Error) { request("reconcile", record: unknown) }
  end

  def test_receipt_digest_and_id_cannot_select_an_arbitrary_destination
    original = record
    assert_raises(HELPER::Error) { request("reconcile", record: original.merge("bytes" => "{}")) }
    assert_raises(HELPER::Error) { request("reconcile", record: original.merge("version" => "../x")) }
    assert_raises(HELPER::Error) { request("reconcile", record: original.merge("id" => "/arbitrary")) }
    assert_raises(HELPER::Error) { request("reconcile", record: original.merge("tap" => "other/tap")) }
    [nil, false, "", "not a digest"].each do |sha|
      assert_raises(HELPER::Error) { request("restore_receipt", record: original, expected_sha256: sha) }
    end
  end

  def test_malformed_symlink_and_writable_receipts_are_blockers
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    original = File.read(path)
    File.write(path, "not json")
    assert inventory.fetch("blockers").any? { |message| message.include?("malformed") }
    File.write(path, original)
    File.chmod(0o666, path)
    assert inventory.fetch("blockers").any? { |message| message.include?("unsafe owner") }
    File.chmod(0o644, path)
    other = File.join(@tmp, "outside.json")
    File.write(other, original)
    File.unlink(path)
    File.symlink(other, path)
    assert inventory.fetch("blockers").any? { |message| message.include?("symlink refused") }
  end

  def test_lock_time_receipt_change_is_not_overwritten
    original = record
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    Keg.on_lock = -> { File.write(path, original["bytes"] + "\n") }
    assert_raises(HELPER::Error) { request("reconcile", record: original) }
    assert_equal original["bytes"] + "\n", File.read(path)
  end

  def test_foreign_receipt_uid_refused
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    original = File.method(:lstat)
    File.define_singleton_method(:lstat) do |candidate|
      stat = original.call(candidate)
      stat.define_singleton_method(:uid) { Process.uid + 1 } if candidate == path
      stat
    end
    assert inventory.fetch("blockers").any? { |message| message.include?("unsafe owner") }
  ensure
    File.define_singleton_method(:lstat, original) if original
  end

  def test_restores_exact_older_version_and_retains_newer_keg
    link("1.0")
    before = snapshot
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    restored = restore(before).fetch("keg")
    assert_equal before, restored
    assert File.directory?(File.join(@cellar, "yggdrasil/2.0"))
    assert_equal File.join(@cellar, "yggdrasil/1.0/bin/ygg"), File.realpath(File.join(@prefix, "bin/ygg"))
    %w[share/man/man1/ygg.1 share/zsh/site-functions/_ygg share/fish/vendor_completions.d/ygg.fish
       etc/bash_completion.d/ygg sbin/ygg-admin lib/pkgconfig/ygg.pc].each do |relative|
      assert_equal File.join(@cellar, "yggdrasil/1.0", relative), File.realpath(File.join(@prefix, relative))
    end
    branch = File.join(@prefix, "include/yggdrasil")
    assert_equal File.join(@cellar, "yggdrasil/1.0/include/yggdrasil"), restored.fetch("link_state").fetch(branch)
    refute restored.fetch("link_state").key?(File.join(branch, "ygg.h")), "owned directory branches must be pruned"
  end

  def test_internal_executable_symlinks_belong_to_the_expected_keg
    %w[1.0 2.0].each do |version|
      root = File.join(@cellar, "yggdrasil", version)
      FileUtils.mkdir_p(File.join(root, "libexec"))
      FileUtils.mv(File.join(root, "bin/ygg"), File.join(root, "libexec/ygg"))
      File.symlink("../libexec/ygg", File.join(root, "bin/ygg"))
    end
    link("1.0")
    before = snapshot
    assert_equal File.join(@cellar, "yggdrasil/1.0/libexec/ygg"), before.fetch("links").values.first
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    assert_equal before, restore(before).fetch("keg")
  end

  def test_restore_retains_added_keg_and_removes_its_extra_prefix_links
    FileUtils.remove_entry(File.join(@cellar, "yggdrasil/2.0"))
    link("1.0")
    before = snapshot
    make_keg("2.0")
    extra = "share/man/man1/ygg-extra.1"
    File.write(File.join(@cellar, "yggdrasil/2.0", extra), "extra manpage")
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    fresh = restore(before).fetch("keg")
    assert_equal %w[1.0 2.0], fresh.fetch("versions")
    assert_equal before.fetch("links"), fresh.fetch("links")
    assert_equal "1.0", fresh.fetch("linked")
    assert_nil fresh.fetch("link_state").fetch(File.join(@prefix, extra))
    assert File.directory?(File.join(@cellar, "yggdrasil/2.0"))
  end

  def test_restores_originally_unlinked_opt_absent_and_retained
    before = snapshot
    link("2.0")
    assert_equal before, restore(before).fetch("keg")
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).optlink
    before = snapshot
    link("2.0")
    assert_equal before, restore(before).fetch("keg")
  end

  def test_concurrent_link_change_and_retained_receipt_change_refused
    link("1.0")
    before = snapshot
    expected = snapshot
    Keg.on_lock = -> { Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink }
    Keg.calls = []
    assert_raises(HELPER::Error) { restore(before, expected) }
    assert_equal ["unlink"], Keg.calls.map(&:first)
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    File.write(path, File.read(path) + "\n")
    Keg.calls = []
    assert_raises(HELPER::Error) { restore(before) }
    assert_empty Keg.calls
  end

  def test_foreign_bin_and_opt_alias_files_are_not_clobbered
    before = snapshot
    foreign = File.join(@prefix, "bin/ygg")
    File.write(foreign, "foreign")
    Keg.calls = []
    assert inventory.fetch("blockers").any? { |message| message.include?("foreign prefix file") }
    assert_raises(HELPER::Error) { restore(before, before) }
    assert_equal "foreign", File.read(foreign)
    assert_empty Keg.calls
    File.unlink(foreign)
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    data = JSON.parse(File.read(path)).merge("aliases" => ["tree"])
    File.write(path, JSON.generate(data))
    before = snapshot
    File.write(File.join(@prefix, "opt/tree"), "foreign")
    assert_raises(HELPER::Error) { restore(before) }
    assert_equal "foreign", File.read(File.join(@prefix, "opt/tree"))
    assert_empty Keg.calls
  end

  def test_cask_metadata_identifiers_unique_and_mutation_explicitly_unsupported
    %w[20260101 20260202].each do |token|
      path = File.join(@prefix, "Caskroom/cloud/.metadata/1.0", token)
      FileUtils.mkdir_p(path)
      File.write(File.join(path, HELPER::RECEIPT), JSON.generate("source" => { "tap" => OLD, "path" => nil }))
    end
    File.write(File.join(@prefix, "Caskroom/cloud/.metadata", HELPER::RECEIPT),
               JSON.generate("source" => { "tap" => OLD, "path" => nil, "version" => "1.0" }))
    result = inventory
    casks = result.fetch("receipts").select { |entry| entry["kind"] == "cask" }
    assert_equal 3, casks.map { |entry| entry["id"] }.uniq.size
    assert_equal 3, result.fetch("blockers").count { |message| message.include?("legacy cask") }
    assert_raises(HELPER::Error) { request("reconcile", record: casks.first) }
  end

  def test_symlinked_prefix_parent_refused_without_native_calls
    before = snapshot
    other = File.join(@tmp, "other-bin")
    FileUtils.mkdir_p(other)
    Dir.rmdir(File.join(@prefix, "bin"))
    File.symlink(other, File.join(@prefix, "bin"))
    Keg.calls = []
    assert_raises(HELPER::Error) { restore(before, before) }
    assert_empty Keg.calls
    assert_empty Dir.children(other)
  end

  def test_native_historical_alias_cleanup_directory_refused
    link("1.0")
    before = snapshot
    old = File.join(@prefix, "opt/noswad123")
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "keep"), "untouched")
    Keg.calls = []
    assert inventory.fetch("blockers").any? { |message| message.include?("native Keg alias cleanup") }
    assert_empty Keg.calls
    assert_empty Tab.writes
    assert_raises(HELPER::Error) { restore(before) }
    assert_equal "untouched", File.read(File.join(old, "keep"))
    assert_empty Keg.calls
  end

  def test_missing_arcana_is_blocked_by_prospective_owner_cleanup_without_receipts_or_taps
    FileUtils.remove_entry(File.join(@cellar, "yggdrasil"))
    [OLD, NEW].each do |tap|
      FileUtils.remove_entry(Tap.fetch(tap).path)
      Tap.entries.delete(tap)
    end
    obsolete = File.join(@prefix, "opt/noswad123")
    FileUtils.mkdir_p(obsolete)
    sentinel = File.join(obsolete, "keep")
    File.write(sentinel, "unrelated data")
    rack = File.join(@cellar, "arcana")
    refute File.exist?(rack)
    [false, true].each do |empty_rack|
      Dir.mkdir(rack) if empty_rack
      result = inventory(["arcana"])
      assert_equal 1, result.fetch("protocol")
      assert_includes result.fetch("blockers"),
                      "prospective canonical installation: native Keg alias cleanup would touch unrelated path: #{obsolete}"
      assert_empty result.fetch("receipts")
      assert_empty result.dig("kegs", "arcana", "versions")
      assert_nil result.dig("kegs", "arcana", "linked")
      assert_nil result.dig("kegs", "arcana", "opt")
      assert_equal "unrelated data", File.read(sentinel)
      assert_equal empty_rack, File.directory?(rack)
      assert_empty Keg.calls
      assert_empty Tab.writes
    end
  end

  def test_normal_missing_arcana_has_an_allowed_empty_snapshot
    FileUtils.remove_entry(File.join(@cellar, "yggdrasil"))
    rack = File.join(@cellar, "arcana")
    refute File.exist?(rack)
    result = inventory(["arcana"])
    assert_empty result.fetch("blockers")
    assert_empty result.fetch("receipts")
    expected = { "versions" => [], "linked" => nil, "opt" => nil, "receipts" => {},
                 "links" => {}, "link_state" => {}, "opt_links" => {} }
    assert_equal expected, result.fetch("kegs").fetch("arcana").reject { |key, _| key == "fingerprint" }
    refute File.exist?(rack)
    refute File.exist?(File.join(@prefix, "opt/noswad123"))
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_inventory_rejects_effective_cleanup_tap_normalization_for_canonical_kegs
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    data = JSON.parse(File.read(path))
    data.fetch("source")["tap"] = NEW
    data["tapped_from"] = "other-user/tap"
    bytes = JSON.generate(data)
    File.write(path, bytes)
    old = File.join(@prefix, "opt/other-user")
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "keep"), "untouched")
    result = inventory
    assert result.fetch("blockers").any? { |message| message.include?("Tab round trip") }
    assert_equal "untouched", File.read(File.join(old, "keep"))
    assert_equal bytes, File.read(path)
    assert_empty Tab.writes
    assert_empty Keg.calls
  end

  def test_partial_prior_bin_links_refused_before_mutation
    link("1.0")
    File.unlink(File.join(@prefix, "bin/ygg"))
    before = snapshot
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    Keg.calls = []
    assert_raises(HELPER::Error) { restore(before) }
    assert_empty Keg.calls
    assert_equal "2.0", snapshot.fetch("linked")
  end

  def test_inventory_blocks_sparse_manpages_completions_and_other_native_roots
    link("1.0")
    %w[bin/ygg share/man/man1/ygg.1 share/zsh/site-functions/_ygg
       share/fish/vendor_completions.d/ygg.fish etc/bash_completion.d/ygg
       sbin/ygg-admin lib/pkgconfig/ygg.pc].each do |relative|
      path = File.join(@prefix, relative)
      File.unlink(path)
      Keg.calls = []
      result = inventory
      state = result.dig("kegs", "yggdrasil")
      assert_nil state.fetch("link_state").fetch(path)
      refute state.fetch("links").key?(path)
      assert result.fetch("blockers").any? { |message| message.include?("prior prefix links") }, relative
      assert_raises(HELPER::Error) { restore(state, state) }
      refute File.exist?(path)
      assert_empty Keg.calls
      assert_empty Tab.writes
      File.symlink(File.join(@cellar, "yggdrasil/1.0", relative), path)
    end
  end

  def test_restore_verifies_manpage_and_completion_postimage_not_just_bin
    %w[share/man/man1/ygg.1 share/zsh/site-functions/_ygg].each do |relative|
      link("1.0")
      before = snapshot
      Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
      link("2.0")
      Keg.omit_link = File.join(@prefix, relative)
      error = assert_raises(HELPER::Error) { restore(before) }
      assert_match(/link restoration verification failed/, error.message)
      assert_equal File.join(@cellar, "yggdrasil/1.0/bin/ygg"), File.realpath(File.join(@prefix, "bin/ygg"))
      refute File.symlink?(File.join(@prefix, relative))
      Keg.omit_link = nil
      Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    end
  end

  def test_non_bin_concurrent_change_is_part_of_expected_fingerprint
    link("1.0")
    before = snapshot
    path = File.join(@prefix, "share/man/man1/ygg.1")
    File.unlink(path)
    current = snapshot
    refute_equal before.fetch("fingerprint"), current.fetch("fingerprint")
    assert_equal before.dig("links", File.join(@prefix, "bin/ygg")), current.dig("links", File.join(@prefix, "bin/ygg"))
    Keg.calls = []
    assert_raises(HELPER::Error) { restore(before, before) }
    assert_empty Keg.calls
  end

  def test_foreign_manpage_link_is_blocked_in_inventory
    link("1.0")
    path = File.join(@prefix, "share/man/man1/ygg.1")
    foreign = File.join(@tmp, "foreign-manpage")
    File.write(foreign, "keep")
    File.unlink(path)
    File.symlink(foreign, path)
    Keg.calls = []
    assert inventory.fetch("blockers").any? { |message| message.include?("prefix link disagrees") }
    assert_equal foreign, File.readlink(path)
    assert_equal "keep", File.read(foreign)
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_omitted_absent_link_state_is_refused_before_native_mutation
    before = snapshot
    before.fetch("link_state").delete(File.join(@prefix, "share/man/man1/ygg.1"))
    before["fingerprint"] = Digest::SHA256.hexdigest(JSON.generate(before.reject { |key, _| key == "fingerprint" }))
    link("2.0")
    Keg.calls = []
    error = assert_raises(HELPER::Error) { restore(before) }
    assert_match(/omits absent paths/, error.message)
    assert_empty Keg.calls
    assert_equal "2.0", snapshot.fetch("linked")
  end

  def test_framework_links_are_snapshotted_pruned_and_restored
    Keg.link_roots = %w[bin etc include lib sbin share var Frameworks]
    %w[1.0 2.0].each do |version|
      root = File.join(@cellar, "yggdrasil", version, "Frameworks/Ygg.framework")
      FileUtils.mkdir_p(File.join(root, "Versions/A"))
      File.write(File.join(root, "Versions/A/Ygg"), version)
      File.symlink("A", File.join(root, "Versions/Current"))
      File.symlink("Versions/Current/Ygg", File.join(root, "Ygg"))
    end
    link("1.0")
    before = snapshot
    assert_empty inventory.fetch("blockers")
    branch = File.join(@prefix, "Frameworks/Ygg.framework/Versions/A")
    assert before.fetch("link_state").key?(branch)
    refute before.fetch("link_state").key?(File.join(branch, "Ygg"))
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    assert_equal before, restore(before).fetch("keg")
  end

  def test_owned_link_branch_can_change_between_directory_and_file
    old = File.join(@cellar, "yggdrasil/1.0/include/shape")
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "old.h"), "old header")
    File.write(File.join(@cellar, "yggdrasil/2.0/include/shape"), "new header")
    link("1.0")
    before = snapshot
    Keg.new(Pathname.new(File.join(@cellar, "yggdrasil/1.0"))).unlink
    link("2.0")
    assert_empty inventory.fetch("blockers")
    current = snapshot
    refute current.fetch("link_state").key?(File.join(@prefix, "include/shape/old.h"))
    assert_equal before, restore(before, current).fetch("keg")
  end

  def test_unlink_only_var_links_and_unknown_native_roots_block_inventory
    link("1.0")
    root = File.join(@cellar, "yggdrasil/1.0/var/log")
    FileUtils.mkdir_p(root)
    File.write(File.join(root, "ygg"), "log")
    FileUtils.mkdir_p(File.join(@prefix, "var/log"))
    File.symlink(File.join(root, "ygg"), File.join(@prefix, "var/log/ygg"))
    Keg.calls = []
    result = inventory
    assert result.dig("kegs", "yggdrasil", "links").key?(File.join(@prefix, "var/log/ygg"))
    refute_empty result.fetch("blockers")
    assert_empty Keg.calls
    Keg.link_roots = Keg.keg_link_directories + ["unknown-root"]
    assert inventory.fetch("blockers").any? { |message| message.include?("unsupported native Keg link roots") }
    assert_empty Keg.calls
  end

  def test_expanded_directory_shape_is_blocked_in_inventory
    link("1.0")
    path = File.join(@prefix, "include/yggdrasil")
    File.unlink(path)
    Dir.mkdir(path)
    File.symlink(File.join(@cellar, "yggdrasil/1.0/include/yggdrasil/ygg.h"), File.join(path, "ygg.h"))
    Keg.calls = []
    assert inventory.fetch("blockers").any? { |message| message.include?("expanded prefix directory") }
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_old_name_and_wildcard_alias_cleanup_are_blocked_in_inventory
    link("1.0")
    old = File.join(@prefix, "opt/old-name")
    File.symlink(File.join(@cellar, "yggdrasil/1.0"), old)
    Keg.calls = []
    assert inventory.fetch("blockers").any? { |message| message.include?("old-name opt records unsupported") }
    assert_empty Keg.calls
    File.unlink(old)
    wildcard = File.join(@prefix, "opt/yggdrasil@stale")
    File.write(wildcard, "keep")
    assert inventory.fetch("blockers").any? { |message| message.include?("foreign alias collision") }
    assert_equal "keep", File.read(wildcard)
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_declared_but_absent_opt_alias_is_blocked_before_installation
    path = File.join(@cellar, "yggdrasil/1.0", HELPER::RECEIPT)
    data = JSON.parse(File.read(path)).merge("aliases" => ["tree"])
    File.write(path, JSON.generate(data))
    result = inventory
    assert_nil result.dig("kegs", "yggdrasil", "opt")
    assert result.fetch("blockers").any? { |message| message.include?("native opt aliases are not safely restorable") }
    refute File.exist?(File.join(@prefix, "opt/tree"))
    assert_empty Keg.calls
    assert_empty Tab.writes
  end

  def test_unsupported_native_api_refuses_before_mutation
    before = snapshot
    Keg.send(:private, :remove_opt_record)
    refute inventory.dig("capabilities", "exact_links")
    assert_raises(HELPER::Error) { restore(before) }
    assert_empty Keg.calls
  ensure
    Keg.send(:public, :remove_opt_record)
  end

  def test_cli_errors_are_json_with_plain_diagnostics_and_size_limit
    original_require = HELPER.method(:require)
    own_require = original_require.owner == HELPER.singleton_class
    HELPER.define_singleton_method(:require) do |library|
      raise LoadError, "unexpected native dependency: #{library}" unless %w[formula keg tab tap].include?(library)
      true
    end
    ["{broken", JSON.generate("protocol" => 2), "x" * (HELPER::LIMIT + 1)].each do |bytes|
      output = StringIO.new
      errors = StringIO.new
      assert_equal 1, HELPER.cli(StringIO.new(bytes), output, errors)
      response = JSON.parse(output.string)
      assert_equal 1, response.fetch("protocol")
      assert_kind_of String, response.fetch("error")
      assert_equal "invalid protocol", response.fetch("error") if bytes == JSON.generate("protocol" => 2)
      assert_match(/arcana helper:/, errors.string)
    end
  ensure
    if own_require
      HELPER.define_singleton_method(:require, original_require)
    else
      HELPER.singleton_class.send(:remove_method, :require)
    end
  end

  def test_cli_captures_ruby_and_native_output_without_loading_homebrew
    helper = File.expand_path("../scripts/arcana-brew-helper.rb", __dir__)
    code = <<~RUBY
      require #{helper.inspect}
      def ArcanaBrewHelper.require(_library); true; end
      def ArcanaBrewHelper.run(_request)
        $stdout.puts "ruby diagnostic"
        STDOUT.puts "native diagnostic"
        { "protocol" => 1, "ok" => true }
      end
      exit ArcanaBrewHelper.cli
    RUBY
    out, err, result = Open3.capture3(RbConfig.ruby, "-e", code, stdin_data: '{"protocol":1}')
    assert result.success?, err
    assert_equal({ "protocol" => 1, "ok" => true }, JSON.parse(out))
    assert_includes err, "ruby diagnostic"
    assert_includes err, "native diagnostic"
    failing = code.sub('{ "protocol" => 1, "ok" => true }', 'abort "native refusal"')
    out, err, result = Open3.capture3(RbConfig.ruby, "-e", failing, stdin_data: '{"protocol":1}')
    assert_equal 1, result.exitstatus
    assert_equal 1, JSON.parse(out).fetch("protocol")
    assert_kind_of String, JSON.parse(out).fetch("error")
    assert_includes err, "native refusal"
  end
end
