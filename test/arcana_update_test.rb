# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "yaml"
require_relative "../scripts/arcana-update"

class ArcanaUpdateTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  NEW = ArcanaUpdate::CANONICAL
  OLD = ArcanaUpdate::LEGACY
  # Deliberately outside StandardError: model process death, not a failed build.
  class Interrupted < Exception; end
  class Transfer < Exception; end
  Options = Struct.new(:repair, :yes, :resume, :dry_run, :include_casks, :include_optional, keyword_init: true)

  class Terminal < StringIO
    def tty? = true
  end

  # No subprocesses. Receipts, bundle files and links are the source of truth;
  # inventory is regenerated from disk rather than returned from mutation inputs.
  class FakeBackend
    attr_reader :prefix, :cellar, :taps, :calls, :mutations, :root, :handoffs, :blockers, :casks
    attr_accessor :hook, :info_hook, :inventory_hook, :omit_legacy, :changed_bundle,
                  :fail_build, :partial_build, :dependency_failure, :api, :cask_info_hook

    def initialize(root)
      @root = root
      @api = ArcanaUpdate
      @prefix = File.join(root, "prefix")
      @cellar = File.join(prefix, "Cellar")
      @calls, @mutations, @handoffs = [], [], []
      @blockers = []
      @casks = {}
      FileUtils.mkdir_p([cellar, File.join(prefix, "bin"), File.join(prefix, "opt"),
                        File.join(prefix, "var/homebrew/linked")])
      @taps = [NEW, OLD].to_h do |name|
        user, repository = name.split("/")
        path = File.join(root, "repository/Library/Taps", user, "homebrew-#{repository}")
        FileUtils.mkdir_p(File.join(path, "Formula"))
        [name, { "installed" => name == NEW, "path" => path,
                 "remote" => "https://github.com/#{name}.git", "head" => "a" * 40,
                 "clean" => true, "problems" => [], "fingerprint" => "b" * 64 }]
      end
    end

    def recipe(name)
      taps.each_value do |tap|
        File.write(File.join(tap.fetch("path"), "Formula", "#{name}.rb"), "class Fixture < Formula; end\n")
      end
    end

    def keg(name, version) = File.join(cellar, name, version)
    def receipt_path(name, version) = File.join(keg(name, version), "INSTALL_RECEIPT.json")

    def add(name, version, owner: NEW)
      recipe(name)
      base = keg(name, version)
      FileUtils.mkdir_p(File.join(base, "bin"))
      File.write(File.join(base, "bin", name), "#!/bin/sh\n# ArcanaUpdate.run\n")
      File.chmod(0o755, File.join(base, "bin", name))
      File.write(receipt_path(name, version), JSON.generate(
        "source" => { "tap" => owner, "path" => File.join(taps.fetch(owner)["path"], "Formula", "#{name}.rb"),
                      "spec" => version.start_with?("HEAD-") ? "head" : "stable", "versions" => { "stable" => "1.0" } },
        "built_as_bottle" => false, "time" => 123, "unknown" => ["retain", { "nested" => true }]
      ))
      if name == "arcana"
        share = File.join(base, "share/arcana")
        FileUtils.mkdir_p(share)
        %w[arcana-update.rb arcana-brew-helper.rb arcana-source.rb arcana-dispatch.rb
           arcana-watch.rb arcana-collect.rb arcana-collect-state.rb arcana-collect-adapters.rb].each do |file|
          FileUtils.cp(File.join(ROOT, "scripts", file), File.join(share, file))
        end
        FileUtils.cp(File.join(ROOT, "tools.yaml"), File.join(share, "tools.yaml"))
      end
      base
    end

    def replace_link(path, target)
      File.unlink(path) if File.symlink?(path)
      File.symlink(target, path) if target
    end

    def select(name, version)
      base = version && keg(name, version)
      snapshot(name)["link_state"].each_key { |path| replace_link(path, nil) }
      if base
        Dir.children(File.join(base, "bin")).sort.each do |command|
          replace_link(File.join(prefix, "bin", command), File.join(base, "bin", command))
        end
      end
      replace_link(File.join(prefix, "var/homebrew/linked", name), base)
      replace_link(File.join(prefix, "opt", name), base)
    end

    def record(name, version)
      bytes = File.binread(receipt_path(name, version))
      source = JSON.parse(bytes).fetch("source")
      { "id" => "formula/#{name}/#{version}", "name" => name, "version" => version,
        "kind" => "formula", "tap" => source.fetch("tap"), "source_path" => source["path"],
        "metadata" => nil, "bytes" => bytes, "sha256" => Digest::SHA256.hexdigest(bytes) }
    end

    def cask_receipt_path(name, version, metadata = "main")
      base = File.join(prefix, "Caskroom", name, ".metadata")
      base = File.join(base, version, metadata.delete_prefix("timestamp-")) unless metadata == "main"
      File.join(base, "INSTALL_RECEIPT.json")
    end

    def add_cask(name, version, metadata: "main", owner: NEW)
      recipe_path = File.join(taps.fetch(owner)["path"], "Casks", "#{name}.rb")
      FileUtils.mkdir_p(File.dirname(recipe_path))
      File.write(recipe_path, "cask '#{name}' do\nend\n")
      casks[name] ||= { "token" => name, "full_token" => "#{NEW}/#{name}", "tap" => NEW,
                        "version" => "2.0", "installed" => nil,
                        "url" => "https://example.invalid/#{name}-2.0.dmg", "sha256" => "c" * 64,
                        "depends_on" => { "macos" => [">= :ventura"] },
                        "artifacts" => [{ "app" => ["#{name}.app"] }] }
      casks[name]["installed"] = version if metadata == "main"
      path = cask_receipt_path(name, version, metadata)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate("source" => { "tap" => owner, "path" => recipe_path, "version" => version },
                                     "time" => 123, "unknown" => { "retain" => [1, true] }))
      path
    end

    def cask_receipts(name = nil)
      Dir.glob(File.join(prefix, "Caskroom", "*", ".metadata", "**", "INSTALL_RECEIPT.json")).sort.filter_map do |path|
        parts = path.delete_prefix("#{prefix}/Caskroom/").split("/")
        next if name && parts.first != name
        bytes = File.binread(path)
        source = JSON.parse(bytes).fetch("source")
        main = parts.size == 3
        version = main ? source.fetch("version") : parts[2]
        metadata = main ? "main" : "timestamp-#{parts[3]}"
        { "id" => "cask/#{parts.first}/#{version}/#{metadata}", "kind" => "cask", "name" => parts.first,
          "version" => version, "metadata" => metadata, "tap" => source.fetch("tap"), "source_path" => source["path"],
          "bytes" => bytes, "sha256" => Digest::SHA256.hexdigest(bytes) }
      end.sort_by { |record| record["id"] }
    end

    def snapshot(name)
      rack = File.join(cellar, name)
      versions = Dir.exist?(rack) ? Dir.children(rack).sort : []
      linked_path = File.join(prefix, "var/homebrew/linked", name)
      opt_path = File.join(prefix, "opt", name)
      links = {}
      commands = versions.flat_map { |v| Dir.children(File.join(keg(name, v), "bin")) }.uniq.sort
      link_state = commands.to_h do |command|
        path = File.join(prefix, "bin", command)
        links[path] = File.realpath(path) if File.symlink?(path)
        [path, File.symlink?(path) ? File.expand_path(File.readlink(path), File.dirname(path)) : nil]
      end
      opt_links = %w[opt var/homebrew/linked].flat_map do |dir|
        Dir.glob(File.join(prefix, dir, "*")).filter_map do |path|
          [path, File.realpath(path)] if File.symlink?(path) && File.realpath(path).start_with?("#{rack}/")
        end
      end.to_h
      state = { "versions" => versions,
                "linked" => File.symlink?(linked_path) ? File.basename(File.realpath(linked_path)) : nil,
                "opt" => File.symlink?(opt_path) ? File.basename(File.realpath(opt_path)) : nil,
                "receipts" => versions.to_h { |v| [v, record(name, v).fetch("sha256")] },
                "links" => links, "link_state" => link_state, "opt_links" => opt_links }
      state.merge("fingerprint" => Digest::SHA256.hexdigest(JSON.generate(state)))
    end

    def inventory(names)
      receipts = Dir.glob(File.join(cellar, "*", "*", "INSTALL_RECEIPT.json")).sort.map do |path|
        record(File.basename(File.dirname(File.dirname(path))), File.basename(File.dirname(path)))
      end
      receipts.concat(cask_receipts)
      tap_inventory = taps.to_h do |name, tap|
        [name, tap["installed"] ? Marshal.load(Marshal.dump(tap)) : tap.slice("installed", "path")]
      end
      safety_blockers = blockers + tap_inventory.flat_map do |name, tap|
        Array(tap["problems"]).map { |problem| "#{name}: #{problem}" }
      end
      receipts.each do |record|
        safety_blockers << "#{record['id']}: legacy cask receipt mutation unsupported (Cask::Tab lock API)" if record["kind"] == "cask" && record["tap"] == OLD
      end
      value = { "protocol" => 1, "prefix" => prefix, "cellar" => cellar,
                "repository" => File.join(root, "repository"), "brew_version" => "test-4.0",
                "taps" => tap_inventory, "receipts" => receipts.select { |record| [NEW, OLD].include?(record["tap"]) },
                "kegs" => names.to_h { |name| [name, snapshot(name)] }, "blockers" => safety_blockers,
                "capabilities" => { "receipt_api" => true, "exact_links" => true } }
      inventory_hook&.call(value)
      value
    end

    def helper(operation, **fields)
      calls << [:helper, operation, fields]
      return inventory(fields.fetch(:names)) if operation == "inventory"
      mutations << [:helper, operation, fields]
      hook&.call(:before, operation, fields)
      result = case operation
      when "reconcile"
        old = fields.fetch(:record)
        raise api::Error, "receipt race" unless record(old["name"], old["version"]) == old
        data = JSON.parse(old.fetch("bytes"))
        data.fetch("source")["tap"] = NEW
        if data["source"]["path"]
          data["source"]["path"] = data["source"]["path"].sub("#{taps[OLD]['path']}/", "#{taps[NEW]['path']}/")
        end
        File.write(receipt_path(old["name"], old["version"]), JSON.generate(data))
        { "protocol" => 1, "receipt" => record(old["name"], old["version"]) }
      when "restore_links"
        name, before = fields.values_at(:name, :before)
        raise api::Error, "restore race" unless snapshot(name) == fields.fetch(:expected)
        current = snapshot(name)
        (current["links"].keys + current["opt_links"].keys).each { |path| File.unlink(path) }
        before["link_state"].merge(before["opt_links"]).each { |path, target| replace_link(path, target) }
        { "protocol" => 1, "state" => snapshot(name) }
      else
        raise "unexpected helper #{operation}"
      end
      hook&.call(:after, operation, fields)
      result
    end

    def json(*args)
      calls << [:json, *args]
      if args == ["outdated", "--cask", "--json=v2"]
        return { "casks" => casks.values.select { |cask| cask["installed"] && cask["installed"] != cask["version"] }.map { |cask| { "token" => cask["token"] } } }
      end
      if args[0, 3] == ["info", "--json=v2", "--cask"]
        name = File.basename(args.last, ".rb")
        info = Marshal.load(Marshal.dump(casks.fetch(name)))
        info["outdated"] = !!(info["installed"] && info["installed"] != info["version"])
        cask_info_hook&.call(name, info)
        return { "casks" => [info] }
      end
      raise "unexpected JSON query #{args.inspect}" unless args[0, 3] == ["info", "--json=v2", "--formula"]
      name = File.basename(args.last, ".rb")
      state = snapshot(name)
      rows = state["versions"].reject { |v| omit_legacy && record(name, v)["tap"] == OLD }
      info = { "name" => name, "tap" => NEW, "installed" => rows.map { |v| { "version" => v } },
               "linked_keg" => rows.include?(state["linked"]) ? state["linked"] : nil,
               "versions" => { "head" => "HEAD" }, "urls" => { "head" => { "url" => "https://example.invalid/#{name}.git", "branch" => "main" } },
               "dependencies" => ["libfixture"], "build_dependencies" => ["compiler"], "requirements" => [] }
      info_hook&.call(name, info)
      { "formulae" => [info] }
    end

    def execute(args, **_)
      calls << [:execute, *args]
      if args == ["list", "--cask", "-1"]
        return casks.values.select { |cask| cask["installed"] }.map { |cask| cask["token"] }.sort.join("\n")
      end
      unless args.first == "deps" || args.include?("--dry-run")
        raise "unexpected read-only command #{args.inspect}"
      end
      hook&.call(:preview, args.first, args)
      raise api::Error, "missing build dependency" if dependency_failure == File.basename(args.last)
      ""
    end

    def mutate(*args)
      calls << [:mutate, *args]
      mutations << [:mutate, *args]
      hook&.call(:before, args.first, args)
      name = File.basename(args.last)
      case args.first
      when "tap", "untap"
        taps.fetch(args.last)["installed"] = args.first == "tap"
      when "update"
        # A no-op fetch must not manufacture a different manager bundle.
      when "unlink"
        snapshot(name)["links"].each_key { |path| replace_link(path, nil) }
        replace_link(File.join(prefix, "var/homebrew/linked", name), nil)
      when "install", "upgrade"
        if args.include?("--cask")
          raise api::Error, "cask command failed for #{name}" if fail_build == name
          add_cask(name, casks.fetch(name).fetch("version"))
        else
          if fail_build == name
            if partial_build
              add(name, "HEAD-uncertain")
              select(name, "HEAD-uncertain")
            end
            raise api::Error, "compiler failed for #{name}"
          end
          unless args.first == "upgrade"
            add(name, "HEAD-new")
            select(name, "HEAD-new")
          end
          if name == "arcana" && changed_bundle
            path = File.join(keg(name, snapshot(name)["linked"]), "bin/arcana")
            File.open(path, "a") { |io| io.puts "# refreshed manager" }
          end
        end
      else
        raise "unexpected mutation #{args.inspect}"
      end
      hook&.call(:after, args.first, args)
      ""
    end

    def handoff(entrypoint, args, env:)
      handoffs << { entrypoint: entrypoint, args: args, env: env }
      raise Transfer
    end
  end

  def setup
    @saved_env = ENV.to_h
    @tmp = Dir.mktmpdir("arcana-update-", ENV.fetch("TMPDIR"))
    File.chmod(0o700, @tmp)
    ENV["HOME"] = File.join(@tmp, "home")
    ENV["XDG_STATE_HOME"] = File.join(@tmp, "state")
    ENV["ARCANA_PLATFORM"] = "linux"
    %w[ARCANA_UPDATE_HANDOFF_TOKEN ARCANA_UPDATE_REEXECED ARCANA_TOOLS_YAML].each { |key| ENV.delete(key) }
    FileUtils.mkdir_p(ENV.fetch("HOME"), mode: 0o700)
    @backend = FakeBackend.new(@tmp)
    @backend.add("arcana", "HEAD-manager")
    @backend.select("arcana", "HEAD-manager")
    @backend.recipe("library")
    @data = { "tap" => NEW, "formulae" => %w[arcana library].map { |name| { "name" => name, "update_channel" => "head" } } }
    @root = File.join(@tmp, "bundle")
    FileUtils.mkdir_p(File.join(@root, "Formula"))
    %w[arcana library].each { |name| FileUtils.cp(File.join(@backend.taps[NEW]["path"], "Formula", "#{name}.rb"), File.join(@root, "Formula")) }
    @manifest = File.join(@root, "tools.yaml")
    File.write(@manifest, YAML.dump(@data))
    FileUtils.cp(@manifest, File.join(@backend.prefix, "opt/arcana/share/arcana/tools.yaml"))
    @program = File.join(@backend.prefix, "opt/arcana/bin/arcana")
    @api = ArcanaUpdate
    @output = StringIO.new
    @input = StringIO.new
    @sentinels = {}
    [File.join(ENV["HOME"], "payload"), File.join(ENV["HOME"], ".config/arcana/selection")].each do |path|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "do not change\n")
      @sentinels[path] = File.binread(path)
    end
  end

  def teardown
    @sentinels&.each { |path, bytes| assert_equal bytes, File.binread(path), "payload/source sentinel changed: #{path}" }
  ensure
    ENV.replace(@saved_env) if @saved_env
    FileUtils.remove_entry(@tmp) if @tmp && File.exist?(@tmp)
  end

  def options(**flags)
    Options.new(**{ repair: false, yes: false, resume: false, dry_run: false,
                    include_casks: false, include_optional: false }.merge(flags))
  end

  def workflow(command: "install", **flags)
    @api::Workflow.new(command: command, data: @data, options: options(**flags),
                       root: @root, manifest_path: @manifest, program: @program,
                       backend: @backend, input: @input, output: @output)
  end

  def run_workflow(**flags) = workflow(**flags).run
  def journal_path = @api::Journal.new(@backend.prefix).path
  def journal = JSON.parse(File.binread(journal_path))

  def stable(owner: NEW, linked: "1.0")
    %w[1.0 2.0].each { |v| @backend.add("library", v, owner: owner) }
    @backend.select("library", linked) if linked
  end

  def no_changes
    assert_empty @backend.mutations
    refute File.exist?(journal_path)
    refute Dir.exist?(ENV.fetch("XDG_STATE_HOME"))
  end

  def refused(pattern, runner: nil, **flags)
    error = assert_raises(@api::Error) { (runner || workflow(**flags)).run }
    assert_match pattern, error.message
    error
  end

  def rewrite_journal
    data = journal
    yield data
    File.write(journal_path, JSON.generate(data))
  end

  def interrupt_after(operation)
    @backend.hook = lambda do |phase, op, _|
      raise Interrupted if phase == :after && op == operation
    end
    assert_raises(Interrupted) { run_workflow(repair: true, yes: true) }
    @backend.hook = nil
  end

  def watch_journal(runner, &observer)
    path = journal_path
    runner.define_singleton_method(:persist) do
      super()
      observer.call(JSON.parse(File.binread(path)))
    end
    runner
  end

  def interrupt_after_command_success
    runner = watch_journal(workflow(repair: true, yes: true)) do |data|
      op = data["operations"].last
      raise Interrupted if op && op["name"] == "library" && op["stage"] == "command_succeeded"
    end
    assert_raises(Interrupted) { runner.run }
    assert_equal "command_succeeded", journal["operations"].last["stage"]
    assert_equal 0, journal["operations"].last["command_status"]
  end

  def installed_context
    @manifest = File.join(@backend.prefix, "opt/arcana/share/arcana/tools.yaml")
    # Evaluate the real installed module in an isolated namespace so __FILE__ is
    # the installed path too, without weakening verify_running_bundle!.
    path = File.realpath(File.join(@backend.prefix, "opt/arcana/share/arcana/arcana-update.rb"))
    namespace = Module.new
    namespace.module_eval(File.binread(path), path, 1)
    @api = namespace.const_get(:ArcanaUpdate)
    @backend.api = @api
  end

  def write_manifests
    File.write(@manifest, YAML.dump(@data))
    FileUtils.cp(@manifest, File.join(@backend.prefix, "opt/arcana/share/arcana/tools.yaml"))
  end

  def cask_fixture
    ENV["ARCANA_PLATFORM"] = "macos"
    @data["casks"] = [{ "name" => "mind-weaver" }]
    @backend.add_cask("mind-weaver", "1.0")
    @backend.add_cask("mind-weaver", "0.5", metadata: "timestamp-historical")
    @backend.add_cask("mind-weaver", "1.0", metadata: "timestamp-current")
    write_manifests
  end

  def rewrite_receipt(path)
    data = JSON.parse(File.binread(path))
    yield data
    File.write(path, JSON.generate(data))
  end

  def assert_cask_transition(op, before, after, replaced: before.select { |record| record["metadata"] == "main" })
    assert_equal "done", op["stage"]
    assert_equal 0, op["command_status"]
    transition = op.fetch("cask_transition")
    assert_equal "mind-weaver", transition["name"]
    assert_equal "#{NEW}/mind-weaver", transition["package"]
    assert_equal "1.0", transition["from_version"]
    assert_equal "2.0", transition["to_version"]
    assert_equal before, transition["before"]
    assert_equal after, transition["after"]
    assert_equal replaced, transition["replaced"]
    assert_equal "2.0", transition["metadata"]["installed"]
    assert_equal false, transition["metadata"]["outdated"]
    assert_equal "https://example.invalid/mind-weaver-2.0.dmg", transition["metadata"]["url"]
    assert_equal "c" * 64, transition["metadata"]["sha256"]
    assert_equal({ "macos" => [">= :ventura"] }, transition["metadata"]["depends_on"])
    assert_equal [{ "app" => ["mind-weaver.app"] }], transition["metadata"]["artifacts"]
    main = after.find { |record| record["metadata"] == "main" }
    assert_equal "cask/mind-weaver/2.0/main", main["id"]
    assert_equal File.join(@backend.taps[NEW]["path"], "Casks/mind-weaver.rb"), main["source_path"]
    assert_equal "2.0", JSON.parse(main["bytes"])["source"]["version"]
    assert_equal after, op["post"]["receipts"].select { |record| record["kind"] == "cask" && record["name"] == "mind-weaver" }.sort_by { |record| record["id"] }
  end

  def test_global_preflight_rejects_last_package_before_any_mutation_or_journal
    @backend.info_hook = ->(name, info) { info["versions"]["head"] = nil if name == "library" }
    refused(/malformed formula metadata/, repair: true, yes: true)
    assert @backend.calls.any? { |call| call[0] == :json && call.last.end_with?("/library") }
    no_changes
  end

  %w[dirty staged untracked].each do |condition|
    define_method("test_#{condition}_tap_is_left_untouched") do
      @backend.taps[NEW]["clean"] = false
      @backend.taps[NEW]["problems"] = ["dirty, staged, untracked or unmerged files"]
      File.write(File.join(@backend.taps[NEW]["path"], condition), condition)
      refused(/read-only preflight blocked: .*dirty, staged, untracked or unmerged files/)
      assert_equal condition, File.read(File.join(@backend.taps[NEW]["path"], condition))
      no_changes
    end
  end

  ["stashes", "local-only commits"].each do |condition|
    define_method("test_#{condition.tr(' -', '__')}_block_before_changes") do
      @backend.taps[NEW]["problems"] = [condition]
      refused(/read-only preflight blocked/)
      no_changes
    end
  end

  def test_foreign_receipt_owner_is_not_hidden_by_canonical_metadata
    stable
    path = @backend.receipt_path("library", "1.0")
    data = JSON.parse(File.read(path))
    data["source"]["tap"] = "foreign/tap"
    File.write(path, JSON.generate(data))
    refused(/actual receipt is not owned/)
    no_changes
  end

  def test_metadata_cannot_omit_canonical_kegs_or_select_another_owner
    stable
    @backend.info_hook = ->(name, info) { info["installed"] = [] if name == "library" }
    refused(/metadata and filesystem/)
    @backend.info_hook = ->(name, info) { info["tap"] = OLD if name == "library" }
    refused(/different tap owner/)
    no_changes
  end

  def test_mixed_legacy_receipts_are_reconciled_and_backed_up_before_retirement_and_builds
    @backend.taps[OLD]["installed"] = true
    stable(owner: OLD)
    @backend.add("library", "3.0")
    before = @backend.inventory(%w[arcana library])
    assert_equal 0, run_workflow(repair: true, yes: true)
    log = @backend.mutations
    assert_equal %w[reconcile reconcile untap unlink install], log.map { |entry| entry[1] }
    refute @backend.taps[OLD]["installed"]
    before["receipts"].each do |old|
      fresh = @backend.record(old["name"], old["version"])
      expected = JSON.parse(old["bytes"])
      if old["tap"] == OLD
        expected["source"]["tap"] = NEW
        expected["source"]["path"] = expected["source"]["path"].sub(@backend.taps[OLD]["path"], @backend.taps[NEW]["path"])
      end
      assert_equal expected, JSON.parse(fresh["bytes"])
    end
    assert_equal before["receipts"], journal["receipt_preimages"]
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
    assert_equal %w[1.0 2.0 3.0 HEAD-new], @backend.snapshot("library")["versions"]
    assert_equal before["receipts"].select { |r| r["tap"] == OLD }, journal["operations"].select { |op| op["type"] == "reconcile" }.map { |op| op["record"] }
  end

  def test_old_only_queries_bundled_recipes_before_tapping
    @backend.taps[NEW]["installed"] = false
    @backend.taps[OLD]["installed"] = true
    stable(owner: OLD)
    assert_equal 0, run_workflow(repair: true, yes: true)
    tap_index = @backend.calls.index([:mutate, "tap", NEW])
    %w[arcana library].each do |name|
      query = [:json, "info", "--json=v2", "--formula", File.join(@root, "Formula", "#{name}.rb")]
      assert_operator @backend.calls.index(query), :<, tap_index
    end
    assert_equal %w[tap reconcile reconcile untap unlink install], @backend.mutations.map { |call| call[1] }
    assert @backend.taps[NEW]["installed"]
  end

  def test_canonical_only_with_legacy_receipts_and_hidden_installed_rows_is_repaired
    stable(owner: OLD)
    @backend.omit_legacy = true
    absent = @backend.inventory(%w[arcana library])["taps"][OLD]
    assert_equal({ "installed" => false, "path" => File.join(@tmp, "repository/Library/Taps/noswad123/homebrew-jamal-arcana") }, absent)
    assert_equal 0, run_workflow(repair: true, yes: true)
    assert_equal %w[reconcile reconcile unlink install], @backend.mutations.map { |call| call[1] }
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
    %w[1.0 2.0].each { |v| assert_equal NEW, @backend.record("library", v)["tap"] }
  end

  [NEW, OLD].each do |tap|
    define_method("test_missing_trusted_path_for_absent_#{tap.split('/').last.tr('-', '_')}_tap_is_refused") do
      stable(owner: OLD)
      @backend.taps[tap]["installed"] = false
      before = @backend.snapshot("library")
      @backend.inventory_hook = ->(inv) { inv["taps"][tap].delete("path") }
      refused(/missing trusted tap path: #{Regexp.escape(tap)}/, repair: true, yes: true)
      assert_equal before, @backend.snapshot("library")
      no_changes
    end
  end

  def test_absent_legacy_tap_path_is_not_inferred_from_a_receipt
    stable(owner: OLD)
    path = @backend.receipt_path("library", "1.0")
    receipt = JSON.parse(File.read(path))
    receipt["source"]["path"] = File.join(@tmp, "invented/Formula/library.rb")
    File.write(path, JSON.generate(receipt))
    before = @backend.snapshot("library")
    trusted = @backend.inventory(%w[arcana library])["taps"][OLD]
    assert_equal @backend.taps[OLD]["path"], trusted["path"]
    refused(/unsupported legacy receipt source path/, repair: true, yes: true)
    assert_equal before, @backend.snapshot("library")
    no_changes
  end

  def test_global_native_link_safety_blockers_refuse_before_any_native_mutation
    stable
    before = @backend.snapshot("library")
    @backend.blockers.concat([
      "library: partial or expanded prior prefix links cannot be restored by Keg API",
      "library: native Keg alias cleanup would touch unrelated path",
      "library: foreign prefix file"
    ])
    error = refused(/read-only preflight blocked/, repair: true, yes: true)
    @backend.blockers.each { |blocker| assert_includes error.message, blocker }
    assert_equal before, @backend.snapshot("library")
    assert @backend.calls.all? { |call| call[0, 2] == [:helper, "inventory"] }
    no_changes
  end

  def test_clean_duplicate_tap_without_legacy_owners_still_requires_approval
    @backend.taps[OLD]["installed"] = true
    refused(/BOTH --repair and --yes/, yes: true)
    no_changes
    assert_equal 0, run_workflow(repair: true, yes: true)
    assert_equal %w[untap install], @backend.mutations.map { |call| call[1] }
    refute @backend.taps[OLD]["installed"]
  end

  def test_legacy_cask_receipts_fail_before_any_changes
    @backend.inventory_hook = lambda do |inv|
      bytes = JSON.generate("source" => { "tap" => OLD, "path" => nil })
      inv["receipts"] << { "id" => "cask/app/1.0/123", "name" => "app", "version" => "1.0",
                           "kind" => "cask", "metadata" => "123", "tap" => OLD, "source_path" => nil,
                           "bytes" => bytes, "sha256" => Digest::SHA256.hexdigest(bytes) }
      inv["blockers"] << "cask/app/1.0/123: legacy cask receipt mutation unsupported (Cask::Tab lock API)"
    end
    refused(/read-only preflight blocked: .*legacy cask receipt mutation unsupported/, repair: true, yes: true)
    no_changes
  end

  def test_exact_older_stable_links_and_all_revisions_survive_failed_build_then_resume
    stable
    extra = File.join(@backend.keg("library", "2.0"), "bin/library-extra")
    File.write(extra, "#!/bin/sh\n")
    File.chmod(0o755, extra)
    # Prefix links point to the immediate keg path, not the resolved libexec file.
    base = @backend.keg("library", "1.0")
    FileUtils.mkdir_p(File.join(base, "libexec"))
    File.rename(File.join(base, "bin/library"), File.join(base, "libexec/library"))
    File.symlink("../libexec/library", File.join(base, "bin/library"))
    before = @backend.snapshot("library")
    absent = File.join(@backend.prefix, "bin/library-extra")
    assert before["link_state"].key?(absent)
    assert_nil before["link_state"][absent]
    refute_equal before["links"], before["link_state"].reject { |_, target| target.nil? }
    @backend.fail_build = "library"
    refused(/original link state restored/, repair: true, yes: true)
    assert_equal before, @backend.snapshot("library")
    before["link_state"].merge(before["opt_links"]).each do |path, target|
      if target
        assert File.symlink?(path)
        assert_equal target, File.readlink(path)
      else
        refute File.exist?(path)
        refute File.symlink?(path)
      end
    end
    restore = @backend.mutations.last
    assert_equal [:helper, "restore_links"], restore[0, 2]
    assert_equal before, restore[2][:before]
    assert_nil restore[2][:expected]["linked"]
    assert_equal "rolled_back", journal["operations"].last["stage"]
    @backend.fail_build = nil
    assert_equal 0, run_workflow(resume: true, repair: true, yes: true)
    after = @backend.snapshot("library")
    assert_equal %w[1.0 2.0 HEAD-new], after["versions"]
    before["receipts"].each { |v, sha| assert_equal sha, after["receipts"][v] }
    assert_equal "HEAD-new", after["linked"]
    assert_equal %w[unlink install restore_links unlink install], @backend.mutations.map { |call| call[1] }
  end

  def test_unlinked_old_kegs_install_head_without_guessing_a_stable_link
    stable(linked: nil)
    before = @backend.snapshot("library")
    assert_equal 0, run_workflow(repair: true, yes: true)
    assert_equal [[:mutate, "install", "--HEAD", "#{NEW}/library"]], @backend.mutations
    after = @backend.snapshot("library")
    assert_equal "HEAD-new", after["linked"]
    before["receipts"].each { |v, sha| assert_equal sha, after["receipts"][v] }
  end

  def test_noninteractive_yes_alone_is_not_repair_approval
    stable
    refused(/BOTH --repair and --yes/, yes: true)
    no_changes
    assert_equal 0, run_workflow(repair: true, yes: true)
    assert_equal %w[unlink install], @backend.mutations.map { |call| call[1] }
  end

  def test_tty_decline_and_eof_do_not_create_state
    stable
    @output = Terminal.new
    ["no\n", ""].each do |answer|
      @input = Terminal.new(answer)
      assert_equal 0, run_workflow(repair: true, yes: true)
      no_changes
    end
  end

  def test_dry_run_never_creates_state_even_for_repairs
    stable(owner: OLD)
    assert_equal 0, run_workflow(dry_run: true)
    assert_match(/global read-only preflight passed/, @output.string)
    no_changes
  end

  def test_all_dependency_previews_are_read_only_and_global_before_any_unlink
    stable
    @data["formulae"] << { "name" => "last", "update_channel" => "head" }
    @backend.recipe("last")
    @backend.dependency_failure = "last"
    refused(/missing build dependency/, repair: true, yes: true)
    assert_empty @backend.mutations
    assert_equal "1.0", @backend.snapshot("library")["linked"]
    assert @backend.calls.include?([:execute, "deps", "--include-build", "--missing", "--HEAD", "#{NEW}/library"])
    refute @backend.calls.any? { |call| call[0] == :execute && call[1] == "install" && call.last == "#{NEW}/library" }
    assert @backend.calls.include?([:execute, "install", "--dry-run", "--HEAD", "#{NEW}/last"])
    assert_empty journal["operations"]
  end

  %w[package unlink build].each do |boundary|
    define_method("test_later_metadata_drift_after_previews_before_#{boundary}_stops_all_earlier_mutations") do
      stable if boundary == "unlink"
      @data["formulae"] << { "name" => "last", "update_channel" => "head" }
      @backend.recipe("last")
      before = %w[arcana library last].to_h { |name| [name, @backend.snapshot(name)] }
      drifted = false
      calls_at_drift = nil
      runner = watch_journal(workflow(repair: true, yes: true)) do |data|
        next if drifted || !data["previewed_remaining"]
        op = data["operations"].last
        reached = case boundary
        when "package" then op.nil?
        when "unlink" then op && op["name"] == "library" && op["stage"] == "unlink_intent"
        when "build" then op && op["name"] == "library" && op["stage"] == "install_intent"
        end
        next unless reached
        drifted = true
        calls_at_drift = @backend.calls.dup
        @backend.info_hook = lambda do |name, info|
          next unless name == "last"
          info["dependencies"] << "late-dependency"
          info["urls"]["head"]["url"] = "https://example.invalid/late-source.git"
        end
      end
      error = refused(/remaining package\/dependency plan changed/, runner: runner)
      assert drifted, "the requested post-preview boundary was not reached"
      assert_includes calls_at_drift, [:execute, "install", "--dry-run", "--HEAD", "#{NEW}/last"]
      assert_includes error.message, journal_path
      assert_empty @backend.mutations
      before.each { |name, state| assert_equal state, @backend.snapshot(name), "#{name} mutated after later-target drift" }
      previewed = journal.fetch("previewed_remaining").find { |item| item["name"] == "last" }
      pending = journal.fetch("pending_approval")["packages"].find { |item| item["name"] == "last" }
      refute_includes previewed["formula_metadata"]["dependencies"], "late-dependency"
      assert_includes pending["formula_metadata"]["dependencies"], "late-dependency"
      assert_equal "https://example.invalid/late-source.git", pending["formula_metadata"]["head_source"]["url"]
      assert journal["operations"].none? { |op| op["stage"] == "done" }
    end
  end

  def test_successful_package_channel_and_link_transitions_do_not_invalidate_remaining_previews
    @data["formulae"] << { "name" => "last", "update_channel" => "head" }
    %w[1.0 2.0].each { |version| @backend.add("last", version) }
    @backend.select("last", "1.0")
    before = @backend.snapshot("last")
    first_success = nil
    runner = watch_journal(workflow(repair: true, yes: true)) do |data|
      op = data["operations"].last
      first_success = data if op && op["name"] == "library" && op["stage"] == "done"
    end
    assert_equal 0, runner.run
    refute_nil first_success
    assert_equal 0, first_success["operations"].last["command_status"]
    previewed = first_success["previewed_remaining"].find { |item| item["name"] == "library" }
    assert_equal "missing", previewed["channel"]
    assert_empty previewed["link_state"]
    assert_equal "HEAD-new", first_success["operations"].last["post"]["kegs"]["library"]["linked"]
    assert_equal [[:mutate, "install", "--HEAD", "#{NEW}/library"],
                  [:mutate, "unlink", "#{NEW}/last"],
                  [:mutate, "install", "--HEAD", "#{NEW}/last"]], @backend.mutations
    assert_equal "HEAD-new", @backend.snapshot("last")["linked"]
    before["receipts"].each { |version, sha| assert_equal sha, @backend.snapshot("last")["receipts"][version] }
    assert_equal %w[library last], journal["operations"].select { |op| op["stage"] == "done" }.map { |op| op["name"] }
    refute journal.key?("pending_approval")
    assert_equal "complete", journal["status"]
  end

  def test_later_dependency_drift_after_first_success_stops_before_later_unlink
    @data["formulae"] << { "name" => "last", "update_channel" => "head" }
    @backend.add("last", "1.0")
    @backend.select("last", "1.0")
    before = @backend.snapshot("last")
    runner = watch_journal(workflow(repair: true, yes: true)) do |data|
      op = data["operations"].last
      next unless op && op["name"] == "library" && op["stage"] == "done"
      @backend.info_hook = ->(name, info) { info["build_dependencies"] << "late-compiler" if name == "last" }
    end
    error = refused(/remaining package\/dependency plan changed/, runner: runner)
    assert_includes error.message, journal_path
    assert_equal [[:mutate, "install", "--HEAD", "#{NEW}/library"]], @backend.mutations
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
    assert_equal before, @backend.snapshot("last")
    assert_equal 0, journal["operations"].first["command_status"]
    assert_equal "done", journal["operations"].first["stage"]
    assert journal.key?("pending_approval")
  end

  def test_interrupted_after_unlink_resumes_without_second_unlink
    stable
    before = @backend.snapshot("library")
    interrupt_after("unlink")
    assert_nil @backend.snapshot("library")["linked"]
    assert_equal before["opt"], @backend.snapshot("library")["opt"]
    assert_equal "unlink_intent", journal["operations"].last["stage"]
    assert_equal 0, run_workflow(resume: true, repair: true, yes: true)
    assert_equal %w[unlink install], @backend.mutations.map { |call| call[1] }
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
  end

  def test_successful_install_before_done_is_recognized_without_repeating_build
    stable
    interrupt_after_command_success
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
    log = @backend.mutations.dup
    assert_equal 0, run_workflow(resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
    assert_equal "complete", journal["status"]
    assert_equal "done", journal["operations"].last["stage"]
    assert_equal 0, journal["operations"].last["command_status"]
  end

  def test_new_linked_head_without_durable_command_success_is_compensated_not_marked_done
    stable
    before = @backend.snapshot("library")
    interrupt_after("install")
    op = journal["operations"].last
    assert_equal "install_intent", op["stage"]
    refute op.key?("command_status")
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
    builds = @backend.mutations.dup
    error = refused(/no durable successful command evidence/, resume: true, repair: true, yes: true)
    assert_includes error.message, journal_path
    assert_equal builds, @backend.mutations[0...-1]
    assert_equal [:helper, "restore_links"], @backend.mutations.last[0, 2]
    after = @backend.snapshot("library")
    %w[linked opt links link_state opt_links].each { |key| assert_equal before[key], after[key] }
    before["receipts"].each { |version, sha| assert_equal sha, after["receipts"][version] }
    assert_equal %w[1.0 2.0 HEAD-new], after["versions"]
    assert_equal "rolled_back", journal["operations"].last["stage"]
    refute_equal "complete", journal["status"]
    refute File.exist?(File.join(File.dirname(journal_path), "last.json"))
    log = @backend.mutations.dup
    refused(/without successful-build proof.*blocked/, resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
  end

  [nil, 1].each do |status|
    define_method("test_command_succeeded_#{status.nil? ? 'missing' : 'nonzero'}_status_cannot_prove_success_from_postimage") do
      stable
      before = @backend.snapshot("library")
      interrupt_after_command_success
      rewrite_journal do |data|
        op = data["operations"].last
        status.nil? ? op.delete("command_status") : op["command_status"] = status
      end
      log = @backend.mutations.dup
      error = refused(/no durable zero-exit command evidence/, resume: true, repair: true, yes: true)
      assert_includes error.message, journal_path
      assert_equal log, @backend.mutations[0...-1]
      assert_equal [:helper, "restore_links"], @backend.mutations.last[0, 2]
      after = @backend.snapshot("library")
      %w[linked opt links link_state opt_links].each { |key| assert_equal before[key], after[key] }
      assert_equal %w[1.0 2.0 HEAD-new], after["versions"]
      assert_equal "rolled_back", journal["operations"].last["stage"]
      refute_equal "complete", journal["status"]
    end

    define_method("test_done_package_with_#{status.nil? ? 'missing' : 'nonzero'}_command_status_is_not_trusted") do
      runner = watch_journal(workflow) do |data|
        op = data["operations"].last
        raise Interrupted if op && op["name"] == "library" && op["stage"] == "done"
      end
      assert_raises(Interrupted) { runner.run }
      assert_equal 0, journal["operations"].last["command_status"]
      rewrite_journal do |data|
        op = data["operations"].last
        status.nil? ? op.delete("command_status") : op["command_status"] = status
      end
      before = @backend.snapshot("library")
      log = @backend.mutations.dup
      error = refused(/completed package lacks durable zero-exit command evidence/, resume: true)
      assert_includes error.message, journal_path
      assert_equal log, @backend.mutations
      assert_equal before, @backend.snapshot("library")
      refute_equal "complete", journal["status"]
    end
  end

  def test_failed_partial_head_is_retained_but_never_automatically_activated_or_retried
    stable
    @backend.fail_build = "library"
    @backend.partial_build = true
    refused(/original link state restored/, repair: true, yes: true)
    assert_equal "1.0", @backend.snapshot("library")["linked"]
    assert_equal %w[1.0 2.0 HEAD-uncertain], @backend.snapshot("library")["versions"]
    log = @backend.mutations.dup
    error = refused(/without successful-build proof.*blocked/, resume: true, repair: true, yes: true)
    assert_includes error.message, journal_path
    assert_equal log, @backend.mutations
    assert_equal "rolled_back", journal["operations"].last["stage"]
  end

  def test_resume_refuses_changed_completed_manager_state
    stable
    @backend.hook = lambda do |phase, op, args|
      raise Interrupted if phase == :before && op == "unlink" && args.last.end_with?("/library")
    end
    assert_raises(Interrupted) { run_workflow(command: "update", repair: true, yes: true) }
    @backend.hook = nil
    @backend.add("arcana", "HEAD-foreign")
    @backend.select("arcana", "HEAD-foreign")
    log = @backend.mutations.dup
    refused(/completed package state changed/, command: "update", resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
  end

  def test_foreign_workflow_journal_and_symlink_are_refused
    stable
    interrupt_after("unlink")
    log = @backend.mutations.dup
    rewrite_journal { |data| data["prefix"] = "/foreign-prefix" }
    refused(/different workflow/, resume: true, repair: true, yes: true)
    File.rename(journal_path, "#{journal_path}.saved")
    File.symlink("#{journal_path}.saved", journal_path)
    refused(/unsafe or oversized journal/, resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
  end

  def test_held_workflow_lock_is_refused_without_backend_mutation
    stable
    lock = ArcanaUpdate::Journal.new(@backend.prefix).open!
    refused(/another arcana update is running/, repair: true, yes: true)
    assert_empty @backend.mutations
    refute File.exist?(journal_path)
  ensure
    lock&.close
  end

  def test_unsafe_lock_file_is_refused
    stable
    lock = ArcanaUpdate::Journal.new(@backend.prefix).open!
    lock.close
    File.chmod(0o666, File.join(File.dirname(journal_path), "lock"))
    refused(/unsafe workflow lock/, repair: true, yes: true)
    assert_empty @backend.mutations
  end

  def test_self_update_verifies_changed_bundle_without_handoff
    @backend.changed_bundle = true
    assert_equal 0, run_workflow(command: "self-update")
    assert_equal %w[update upgrade], @backend.mutations.map { |call| call[1] }
    assert_empty @backend.handoffs
    op = journal["operations"].last
    refute_equal op["bundle_before"], op["bundle_after"]
    assert_equal "complete", journal["status"]
  end

  def test_update_same_bundle_refreshes_manager_exactly_once_without_handoff
    assert_equal 0, run_workflow(command: "update")
    assert_equal %w[update upgrade install], @backend.mutations.map { |call| call[1] }
    assert_empty @backend.handoffs
    manager = journal["operations"].find { |op| op["name"] == "arcana" }
    assert_equal manager["bundle_before"], manager["bundle_after"]
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
  end

  %w[arcana-watch.rb arcana-collect.rb arcana-collect-state.rb arcana-collect-adapters.rb].each do |file|
    define_method("test_replacement_missing_#{file}_cannot_verify_or_handoff") do
      path = File.join(@backend.keg("arcana", "HEAD-manager"), "share/arcana", file)
      bytes = File.binread(path)
      @backend.changed_bundle = true
      @backend.hook = lambda do |phase, op, args|
        File.unlink(path) if phase == :after && op == "upgrade" && args.last == "#{NEW}/arcana"
      end
      refused(/verified manager bundle incomplete: .*#{Regexp.escape(file)}/, command: "update")
      assert_equal %w[update upgrade], @backend.mutations.map { |call| call[1] }
      assert_empty @backend.handoffs
      manager = journal["operations"].find { |op| op["name"] == "arcana" }
      refute_equal "done", manager["stage"]
      assert_nil manager["bundle_after"]
      refute_equal "complete", journal["status"]
    ensure
      File.binwrite(path, bytes) if path && bytes
    end

    define_method("test_handoff_drift_in_#{file}_refuses_resume_without_mutations") do
      @backend.changed_bundle = true
      assert_raises(Transfer) { run_workflow(command: "update") }
      ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = journal["token"]
      installed_context
      path = File.join(File.dirname(@manifest), file)
      bytes = File.binread(path)
      File.open(path, "a") { |io| io.puts "# bundle drift" }
      log = @backend.mutations.dup
      refused(/handoff installed bundle changed/, command: "update", resume: true)
      assert_equal log, @backend.mutations
      assert_equal 1, @backend.handoffs.size
      refute journal["handoff"]["accepted"]
      assert_equal "handoff", journal["status"]
    ensure
      File.binwrite(path, bytes) if path && bytes
    end
  end

  def test_changed_bundle_handoff_clears_override_and_binds_token_args_and_installed_paths
    ENV["ARCANA_TOOLS_YAML"] = "/untrusted/override.yaml"
    @backend.changed_bundle = true
    assert_raises(Transfer) { run_workflow(command: "update", repair: true, yes: true) }
    assert_equal %w[update upgrade], @backend.mutations.map { |call| call[1] }
    handoff = @backend.handoffs.fetch(0)
    assert_equal @program, handoff[:entrypoint]
    assert_equal ["update", "--resume", "--no-casks", "--repair", "--yes"], handoff[:args]
    assert_equal({ "ARCANA_TOOLS_YAML" => nil, "ARCANA_UPDATE_HANDOFF_TOKEN" => journal["token"] }, handoff[:env])
    assert_equal "handoff", journal["status"]
    assert_equal journal["token"], journal["handoff"]["token"]
    assert_equal File.realpath(File.join(@backend.prefix, "opt/arcana")), journal["handoff"]["bundle"]["keg"]
    ENV.update(handoff[:env].compact)
    ENV.delete("ARCANA_TOOLS_YAML")
    installed_context
    assert_equal 0, run_workflow(command: "update", resume: true, repair: true, yes: true)
    assert_equal %w[update upgrade install], @backend.mutations.map { |call| call[1] }
    assert journal["handoff"]["accepted"]
    assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
  end

  def test_forged_reexec_environment_cannot_skip_manager_handoff
    ENV["ARCANA_UPDATE_REEXECED"] = "1"
    @backend.changed_bundle = true
    assert_raises(Transfer) { run_workflow(command: "update") }
    assert_equal 1, @backend.handoffs.size
    assert_equal %w[update upgrade], @backend.mutations.map { |call| call[1] }
  end

  def test_forged_handoff_token_cannot_resume
    stable
    interrupt_after("unlink")
    log = @backend.mutations.dup
    ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = "f" * 48
    refused(/invalid update handoff token/, resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
  end

  def test_changed_handoff_manifest_cannot_reuse_automatic_yes
    # The original source manifest and installed manifest have identical scope
    # but different bytes. Transfer must not silently inherit byte-level approval.
    File.open(@manifest, "a") { |io| io.puts "# original source-only annotation" }
    @backend.changed_bundle = true
    assert_raises(Transfer) { run_workflow(command: "update", repair: true, yes: true) }
    ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = journal["token"]
    installed_context
    log = @backend.mutations.dup
    refused(/material plan changed/, command: "update", resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
    refute journal["handoff"]["accepted"]
  end

  def test_handoff_rejects_source_checkout_instead_of_installed_layout
    @backend.changed_bundle = true
    assert_raises(Transfer) { run_workflow(command: "update") }
    ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = journal["token"]
    log = @backend.mutations.dup
    refused(/verified installed manager and its bundled manifest/, command: "update", resume: true)
    assert_equal log, @backend.mutations
    refute journal["handoff"]["accepted"]
  end

  def test_changed_handoff_dependency_metadata_requires_fresh_manual_approval
    @backend.changed_bundle = true
    assert_raises(Transfer) { run_workflow(command: "update", repair: true, yes: true) }
    ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = journal["token"]
    installed_context
    @backend.info_hook = ->(name, info) { info["dependencies"] << "new-library" if name == "library" }
    log = @backend.mutations.dup
    refused(/material plan changed/, command: "update", resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
    refute journal["handoff"]["accepted"]
  end

  def test_formula_source_and_dependency_drift_after_update_stops_for_reapproval
    stable
    @backend.hook = lambda do |phase, op, _|
      next unless phase == :after && op == "update"
      @backend.info_hook = lambda do |name, info|
        next unless name == "library"
        info["urls"]["head"]["url"] = "https://example.invalid/changed-source.git"
        info["urls"]["head"]["branch"] = "changed-branch"
        info["build_dependencies"] << "new-compiler"
      end
    end
    refused(/material plan changed/, command: "update", repair: true, yes: true)
    assert_equal [[:mutate, "update"]], @backend.mutations
    pending = journal.fetch("pending_approval")["packages"].find { |item| item["name"] == "library" }
    assert_equal "changed-branch", pending["formula_metadata"]["head_source"]["branch"]
    assert_equal "https://example.invalid/changed-source.git", pending["formula_metadata"]["head_source"]["url"]
    assert_includes pending["formula_metadata"]["build_dependencies"], "new-compiler"
    assert_equal "1.0", @backend.snapshot("library")["linked"]
  end

  def test_inflight_dependency_drift_is_not_replayed_on_resume
    stable
    interrupt_after("unlink")
    @backend.info_hook = ->(name, info) { info["dependencies"] << "new-library" if name == "library" }
    log = @backend.mutations.dup
    refused(/in-flight formula\/dependency metadata changed/, resume: true, repair: true, yes: true)
    assert_equal log, @backend.mutations
    assert_nil @backend.snapshot("library")["linked"]
  end

  def test_success_keeps_only_bounded_active_and_last_journals_and_source_state_unchanged
    source = File.join(ENV["XDG_STATE_HOME"], "arcana/sources.json")
    FileUtils.mkdir_p(File.dirname(source), mode: 0o700)
    File.write(source, JSON.generate("version" => 1, "apps" => {}))
    @sentinels[source] = File.binread(source)
    assert_equal 0, run_workflow
    first = journal["token"]
    assert_equal 0, run_workflow
    refute_equal first, journal["token"]
    directory = File.dirname(journal_path)
    assert_equal %w[active.json last.json lock], Dir.children(directory).sort
    assert_equal journal, JSON.parse(File.read(File.join(directory, "last.json")))
    %w[active.json last.json].each do |file|
      path = File.join(directory, file)
      assert_operator File.size(path), :<, ArcanaUpdate::LIMIT
      assert_equal 0o600, File.stat(path).mode & 0o777
    end
    assert_equal 0o700, File.stat(directory).mode & 0o777
    assert_equal [[:mutate, "install", "--HEAD", "#{NEW}/library"]], @backend.mutations
  end

  %w[tap receipt tap_and_receipt].each do |arrival|
    define_method("test_auto_handoff_refuses_new_legacy_#{arrival}_until_explicit_manual_identity_approval") do
      @backend.changed_bundle = true
      assert_raises(Transfer) { run_workflow(command: "update", repair: true, yes: true) }
      original = journal
      assert_equal false, original["approved_plan"]["retire"]
      assert_equal false, original["handoff"]["identity_plan"]["retire_legacy"]
      assert_empty original["handoff"]["identity_plan"]["legacy_receipts"]
      assert original["operations"].none? { |op| %w[reconcile untap].include?(op["type"]) }
      @backend.taps[OLD]["installed"] = true if arrival.include?("tap")
      if arrival.include?("receipt")
        @backend.add("unscoped", "1.0", owner: OLD)
        refute original["scope"].any? { |item| item["name"] == "unscoped" }
      end
      receipt = @backend.record("unscoped", "1.0") if arrival.include?("receipt")
      manager = @backend.snapshot("arcana")
      log = @backend.mutations.dup
      ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = original["token"]
      installed_context
      refused(/material plan changed/, command: "update", resume: true, repair: true, yes: true)
      assert_equal log, @backend.mutations, "inherited --repair --yes must not authorize new identity work"
      assert_equal manager, @backend.snapshot("arcana")
      assert_equal original["operations"], journal["operations"]
      pending = journal.fetch("pending_approval")
      assert_equal arrival.include?("tap"), pending["identity"]["retire_legacy"]
      assert_equal receipt ? [[receipt["id"], receipt["sha256"]]] : [], pending["identity"]["legacy_receipts"]
      assert_equal "handoff", journal["status"]
      refute journal["handoff"]["accepted"]
      assert_equal arrival.include?("tap"), @backend.taps[OLD]["installed"]
      assert_equal receipt, @backend.record("unscoped", "1.0") if receipt

      ENV.delete("ARCANA_UPDATE_HANDOFF_TOKEN")
      runner = watch_journal(workflow(command: "update", resume: true, repair: true, yes: true)) do |data|
        op = data["operations"].last
        raise Interrupted if op && op["name"] == "library" && op["stage"] == "intent"
      end
      assert_raises(Interrupted) { runner.run }
      approval = journal.fetch("identity_approval")
      assert_equal original["operations"].size, approval["operation_count"]
      assert_equal pending["identity"], approval["plan"]
      assert_equal original["operations"], journal["operations"].take(original["operations"].size)
      expected_identity_calls = []
      if receipt
        expected_identity_calls << [:helper, "reconcile"]
        op = journal["operations"].find { |entry| entry["type"] == "reconcile" }
        assert_equal receipt, op["record"]
        assert_equal "done", op["stage"]
        assert_equal NEW, @backend.record("unscoped", "1.0")["tap"]
        assert_equal op["post"], @backend.record("unscoped", "1.0")
      end
      expected_identity_calls << [:mutate, "untap"] if arrival.include?("tap")
      if arrival.include?("tap")
        retirement = journal["operations"].find { |op| op["type"] == "untap" }
        assert_equal "done", retirement["stage"]
        assert retirement["pre"]["receipts"].none? { |record| record["tap"] == OLD }
        assert_equal false, retirement["post"]["taps"][OLD]["installed"]
      end
      assert_equal expected_identity_calls, @backend.mutations.drop(log.size).map { |call| call[0, 2] }
      refute @backend.taps[OLD]["installed"]
      assert_equal 0, run_workflow(command: "update", resume: true, repair: true, yes: true)
      assert_equal log, @backend.mutations.take(log.size)
      assert_equal expected_identity_calls + [[:mutate, "install"]], @backend.mutations.drop(log.size).map { |call| call[0, 2] }
      assert_equal "HEAD-new", @backend.snapshot("library")["linked"]
      assert_equal manager, @backend.snapshot("arcana")
      assert_equal 1, @backend.handoffs.size
      assert_equal "complete", journal["status"]
      refute journal.key?("pending_approval")
    end
  end

  [nil, "command_succeeded", "done"].each do |interruption|
    define_method("test_canonical_cask_main_receipt_upgrade_#{interruption || 'uninterrupted'}_preserves_history_and_proof") do
      cask_fixture
      before = @backend.cask_receipts("mind-weaver")
      preimages = @backend.inventory(%w[arcana library])["receipts"]
      manager = @backend.snapshot("arcana")
      runner = workflow(command: "update", include_casks: true)
      if interruption
        watch_journal(runner) do |data|
          op = data["operations"].last
          raise Interrupted if op && op["name"] == "mind-weaver" && op["stage"] == interruption
        end
        assert_raises(Interrupted) { runner.run }
        assert_equal interruption, journal["operations"].last["stage"]
        assert_equal 0, journal["operations"].last["command_status"]
        refute journal["operations"].last.key?("cask_transition") if interruption == "command_succeeded"
        log = @backend.mutations.dup
        assert_equal 0, run_workflow(command: "update", resume: true, include_casks: true)
        assert_equal log, @backend.mutations
      else
        assert_equal 0, runner.run
      end
      assert_equal preimages, journal["receipt_preimages"]
      assert_equal manager, @backend.snapshot("arcana")
      assert_equal "2.0", @backend.casks["mind-weaver"]["installed"]
      after = @backend.cask_receipts("mind-weaver")
      before.reject { |record| record["metadata"] == "main" }.each { |record| assert_includes after, record }
      refute after.any? { |record| record["id"] == "cask/mind-weaver/1.0/main" }
      assert_cask_transition(journal["operations"].last, before, after)
      assert_equal [[:mutate, "update"], [:mutate, "upgrade", "--fetch-HEAD", "#{NEW}/arcana"],
                    [:mutate, "install", "--HEAD", "#{NEW}/library"],
                    [:mutate, "upgrade", "--cask", "#{NEW}/mind-weaver"]], @backend.mutations
      assert_includes @backend.calls, [:execute, "upgrade", "--dry-run", "--cask", "#{NEW}/mind-weaver"]
      assert_includes @backend.calls, [:json, "info", "--json=v2", "--cask", "#{NEW}/mind-weaver"]
      assert_equal "complete", journal["status"]
      refute journal.key?("pending_approval")
    end
  end

  def test_cask_upgrade_can_replace_current_version_timestamp_but_retains_older_history
    cask_fixture
    before = @backend.cask_receipts("mind-weaver")
    @backend.hook = lambda do |phase, op, args|
      next unless phase == :after && op == "upgrade" && args.include?("--cask")
      File.unlink(@backend.cask_receipt_path("mind-weaver", "1.0", "timestamp-current"))
      @backend.add_cask("mind-weaver", "2.0", metadata: "timestamp-upgraded")
    end
    assert_equal 0, run_workflow(command: "update", include_casks: true)
    after = @backend.cask_receipts("mind-weaver")
    assert_cask_transition(journal["operations"].last, before, after,
                           replaced: before.select { |record| record["version"] == "1.0" })
    assert_includes after, before.find { |record| record["version"] == "0.5" }
    assert_includes after.map { |record| record["id"] }, "cask/mind-weaver/2.0/timestamp-upgraded"
    assert_equal 1, @backend.mutations.count { |call| call.include?("--cask") }
  end

  %w[foreign_owner foreign_version foreign_source unrelated_receipt historical_receipt unknown_timestamp].each do |change|
    define_method("test_cask_upgrade_rejects_#{change}_without_waiving_receipt_preservation") do
      cask_fixture
      @backend.add_cask("unrelated-app", "1.0")
      preimages = @backend.inventory(%w[arcana library])["receipts"]
      @backend.hook = lambda do |phase, op, args|
        next unless phase == :after && op == "upgrade" && args.include?("--cask")
        main = @backend.cask_receipt_path("mind-weaver", "2.0")
        case change
        when "foreign_owner"
          rewrite_receipt(main) { |data| data["source"]["tap"] = "foreign/tap" }
        when "foreign_version"
          rewrite_receipt(main) { |data| data["source"]["version"] = "99.0" }
        when "foreign_source"
          rewrite_receipt(main) { |data| data["source"]["path"] = File.join(@tmp, "untrusted/Casks/mind-weaver.rb") }
        when "unrelated_receipt"
          rewrite_receipt(@backend.cask_receipt_path("unrelated-app", "1.0")) { |data| data["unknown"]["retain"] << "changed" }
        when "historical_receipt"
          rewrite_receipt(@backend.cask_receipt_path("mind-weaver", "0.5", "timestamp-historical")) { |data| data["unknown"]["retain"] << "changed" }
        when "unknown_timestamp"
          @backend.add_cask("mind-weaver", "99.0", metadata: "timestamp-unapproved")
        end
      end
      pattern = case change
      when "foreign_owner", "foreign_version" then /receipt versions disagree|unknown tap receipt ownership/
      when "unrelated_receipt" then /retained receipt changed: cask\/unrelated-app/
      when "historical_receipt" then /changed a receipt outside the authorized installed version/
      else /unexpected owner, version, or source path/
      end
      refused(pattern, command: "update", include_casks: true)
      assert_equal preimages, journal["receipt_preimages"]
      op = journal["operations"].last
      assert_equal "mind-weaver", op["name"]
      assert_equal "command_succeeded", op["stage"]
      assert_equal 0, op["command_status"]
      refute_equal "complete", journal["status"]
      assert_equal 1, @backend.mutations.count { |call| call.include?("--cask") }
      assert @backend.mutations.none? { |call| call[0] == :helper }, "casks must not use formula compensation"
      snapshot = @backend.cask_receipts
      log = @backend.mutations.dup
      refused(pattern, command: "update", resume: true, include_casks: true)
      assert_equal snapshot, @backend.cask_receipts
      assert_equal log, @backend.mutations
      assert_equal "command_succeeded", journal["operations"].last["stage"]
    end
  end

  def test_cask_recipe_drift_after_previews_stops_before_any_package_commands
    cask_fixture
    manager = @backend.snapshot("arcana")
    library = @backend.snapshot("library")
    receipts = @backend.cask_receipts
    runner = watch_journal(workflow(command: "update", include_casks: true)) do |data|
      next unless data["previewed_remaining"]
      @backend.cask_info_hook = lambda do |_, info|
        info["url"] = "https://example.invalid/other.dmg"
        info["sha256"] = "d" * 64
        info["depends_on"] = { "formula" => ["other-dependency"] }
        info["artifacts"] = [{ "app" => ["Other.app"] }]
      end
    end
    refused(/remaining package\/dependency plan changed/, runner: runner)
    assert_equal [[:mutate, "update"]], @backend.mutations
    assert_equal manager, @backend.snapshot("arcana")
    assert_equal library, @backend.snapshot("library")
    assert_equal receipts, @backend.cask_receipts
    previewed = journal["previewed_remaining"].find { |item| item["name"] == "mind-weaver" }["cask_metadata"]
    pending = journal["pending_approval"]["packages"].find { |item| item["name"] == "mind-weaver" }["cask_metadata"]
    %w[url sha256 depends_on artifacts].each { |key| refute_equal previewed[key], pending[key] }
  end

  %w[command_succeeded done].each do |stage|
    define_method("test_handoff_preserves_authorized_later_cask_transition_at_#{stage}_and_never_touches_optional_packages") do
      cask_fixture
      @data["optional"] = { "formulae" => [{ "name" => "optional-library", "update_channel" => "head" }],
                              "casks" => [{ "name" => "optional-app" }] }
      @backend.add("optional-library", "1.0")
      @backend.select("optional-library", "1.0")
      @backend.add_cask("optional-app", "1.0")
      write_manifests
      optional_formula = @backend.snapshot("optional-library")
      optional_cask = @backend.cask_receipts("optional-app")
      preimages = @backend.inventory(%w[arcana library])["receipts"]
      before = @backend.cask_receipts("mind-weaver")
      @backend.changed_bundle = true
      assert_raises(Transfer) { run_workflow(command: "update", include_casks: true, repair: true, yes: true) }
      assert_equal before, @backend.cask_receipts("mind-weaver")
      ENV["ARCANA_UPDATE_HANDOFF_TOKEN"] = journal["token"]
      installed_context
      runner = watch_journal(workflow(command: "update", resume: true, include_casks: true, repair: true, yes: true)) do |data|
        op = data["operations"].last
        raise Interrupted if op && op["name"] == "mind-weaver" && op["stage"] == stage
      end
      assert_raises(Interrupted) { runner.run }
      assert journal["handoff"]["accepted"]
      assert_equal stage, journal["operations"].last["stage"]
      assert_equal 0, journal["operations"].last["command_status"]
      log = @backend.mutations.dup
      approval = journal["identity_approval"]
      ENV.delete("ARCANA_UPDATE_HANDOFF_TOKEN")
      # No repair/yes flags: a false drift/reapproval cannot be silently accepted.
      assert_equal 0, run_workflow(command: "update", resume: true, include_casks: true)
      assert_equal log, @backend.mutations
      assert_equal approval, journal["identity_approval"]
      assert_equal 1, @backend.handoffs.size
      assert_equal preimages, journal["receipt_preimages"]
      assert_cask_transition(journal["operations"].last, before, @backend.cask_receipts("mind-weaver"))
      assert_equal optional_formula, @backend.snapshot("optional-library")
      assert_equal optional_cask, @backend.cask_receipts("optional-app")
      assert_equal "1.0", @backend.casks["optional-app"]["installed"]
      assert @backend.calls.none? { |call| call[0] == :json && call.last.to_s.end_with?("/optional-app", "/optional-library") }
      assert_equal %w[update upgrade install upgrade], @backend.mutations.map { |call| call[1] }
      assert_equal "complete", journal["status"]
      refute journal.key?("pending_approval")
    end
  end

  %w[receipt version].each do |change|
    define_method("test_completed_cask_resume_checks_#{change}_postimage_not_just_installed_name") do
      cask_fixture
      runner = watch_journal(workflow(command: "update", include_casks: true)) do |data|
        op = data["operations"].last
        raise Interrupted if op && op["name"] == "mind-weaver" && op["stage"] == "done"
      end
      assert_raises(Interrupted) { runner.run }
      if change == "receipt"
        rewrite_receipt(@backend.cask_receipt_path("mind-weaver", "2.0")) { |data| data["unknown"]["retain"] << "changed" }
      else
        @backend.add_cask("mind-weaver", "3.0")
        @backend.casks["mind-weaver"]["version"] = "3.0"
      end
      assert_includes @backend.execute(["list", "--cask", "-1"]).lines.map(&:strip), "mind-weaver"
      log = @backend.mutations.dup
      receipts = @backend.cask_receipts
      error = refused(/completed canonical cask receipt\/version postimage changed/, command: "update", resume: true, include_casks: true)
      assert_includes error.message, journal_path
      assert_equal log, @backend.mutations
      assert_equal receipts, @backend.cask_receipts
      refute_equal "complete", journal["status"]
    end
  end

  %w[failed unproven_postimage].each do |failure|
    define_method("test_cask_#{failure}_without_success_marker_requires_inspection_and_is_never_replayed") do
      cask_fixture
      before = @backend.cask_receipts("mind-weaver")
      if failure == "failed"
        @backend.fail_build = "mind-weaver"
        refused(/cask command failed/, command: "update", include_casks: true)
        assert_equal before, @backend.cask_receipts("mind-weaver")
      else
        @backend.hook = lambda do |phase, op, args|
          raise Interrupted if phase == :after && op == "upgrade" && args.include?("--cask")
        end
        assert_raises(Interrupted) { run_workflow(command: "update", include_casks: true) }
        assert_equal "2.0", @backend.casks["mind-weaver"]["installed"]
        refute_equal before, @backend.cask_receipts("mind-weaver")
      end
      @backend.fail_build = nil
      @backend.hook = nil
      assert_equal "install_intent", journal["operations"].last["stage"]
      refute journal["operations"].last.key?("command_status")
      refute journal["operations"].last.key?("cask_transition")
      log = @backend.mutations.dup
      receipts = @backend.cask_receipts
      error = refused(/interrupted stable\/cask operation requires manual inspection; never replayed blindly/,
                       command: "update", resume: true, include_casks: true)
      assert_includes error.message, journal_path
      assert_equal log, @backend.mutations
      assert_equal receipts, @backend.cask_receipts
      assert_equal 1, @backend.mutations.count { |call| call.include?("--cask") }
      refute_equal "complete", journal["status"]
    end
  end

  def test_top_level_run_catches_friendly_errors_while_workflow_raises
    @backend.info_hook = ->(name, info) { info["versions"]["head"] = nil if name == "library" }
    refused(/malformed formula metadata/)
    original = ArcanaUpdate::Backend.method(:new)
    backend = @backend
    ArcanaUpdate::Backend.define_singleton_method(:new) { backend }
    status = nil
    _, stderr = capture_io do
      status = ArcanaUpdate.run(command: "install", data: @data, options: options,
                                root: @root, manifest_path: @manifest, program: @program)
    end
    assert_equal 1, status
    assert_match(/\Aarcana update: .*malformed formula metadata/, stderr)
    refute_match(/\bfrom .*:\d+/, stderr)
    no_changes
  ensure
    ArcanaUpdate::Backend.define_singleton_method(:new, original) if original
  end
end
