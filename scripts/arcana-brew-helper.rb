#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "digest"
require "pathname"
require "open3"
require "find"

# Private, versioned transport for the update orchestrator. Never shells out to brew.
module ArcanaBrewHelper
  LIMIT = 8 * 1024 * 1024
  CANONICAL = "noswad123/arcana"
  LEGACY = "noswad123/jamal-arcana"
  NAME = /\A[a-z0-9][a-z0-9+@._-]*\z/
  COMPONENT = /\A[a-zA-Z0-9][a-zA-Z0-9+@._,-]*\z/
  RECEIPT = "INSTALL_RECEIPT.json"
  LINK_ROOTS = %w[bin etc include lib sbin share var Frameworks].freeze
  SHARE_DIRECTORIES = %w[
    aclocal cps doc info java locale man man/man1 man/man2 man/man3 man/man4
    man/man5 man/man6 man/man7 man/man8 man/cat1 man/cat2 man/cat3 man/cat4
    man/cat5 man/cat6 man/cat7 man/cat8 applications gnome gnome/help icons
    mime mime/packages mime-info pixmaps postgresql sounds
  ].freeze
  class Error < StandardError; end

  class << self
    def run(request)
      raise Error, "invalid protocol" unless request.is_a?(Hash) && request["protocol"] == 1
      raise Error, "request exceeds 8 MiB" if JSON.generate(request).bytesize > LIMIT

      result = native_diagnostics do
        case request["operation"]
        when "inventory" then inventory(request.fetch("names"))
        when "reconcile" then change_receipt(request.fetch("record"))
        when "restore_receipt"
          sha = request.fetch("expected_sha256")
          raise Error, "expected_sha256 must be a SHA-256 hex digest" unless sha.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(sha)
          change_receipt(request.fetch("record"), sha)
        when "restore_links" then restore_links(request.fetch("name"), request.fetch("before"), request.fetch("expected"))
        else raise Error, "unsupported operation"
        end
      end
      { "protocol" => 1 }.merge(result)
    end

    def cli(input = $stdin, output = $stdout, diagnostics = $stderr)
      bytes = input.read(LIMIT + 1)
      raise Error, "request exceeds 8 MiB" if bytes.bytesize > LIMIT
      request = JSON.parse(bytes)
      response = native_diagnostics do
        %w[formula keg tab tap].each { |library| require library }
        run(request)
      end
      output.puts(JSON.generate(response))
      0
    rescue StandardError, ScriptError, SystemExit => e
      diagnostics.puts("arcana helper: #{e.message.gsub(/[\r\n]/, ' ')}")
      output.puts(JSON.generate("protocol" => 1, "error" => e.message))
      1
    end

    private

    def native_diagnostics
      # Homebrew may print through either Ruby's $stdout or native fd 1.
      saved = STDOUT.dup
      previous = $stdout
      begin
        STDOUT.reopen(STDERR)
        $stdout = $stderr
        yield
      ensure
        STDOUT.reopen(saved)
        saved.close
        $stdout = previous
      end
    end

    def name!(name)
      raise Error, "invalid bare name" unless name.is_a?(String) && NAME.match?(name)
      name
    end

    def component!(value)
      raise Error, "invalid version or metadata identifier" unless value.is_a?(String) && COMPONENT.match?(value)
      value
    end

    def prefix
      trusted_prefix.first
    end

    def trusted_prefix
      path = File.expand_path(HOMEBREW_PREFIX.to_s)
      stat = File.lstat(path)
      raise Error, "symlink refused: #{path}" if stat.symlink?
      # Homebrew trusts the prefix group (including supplementary macOS admin
      # membership). This is not a boundary against hostile group co-owners.
      groups = Process.groups | [Process.gid, Process.egid]
      unless stat.directory? && stat.uid == Process.uid && (stat.mode & 0o002).zero? && groups.include?(stat.gid)
        raise Error, "unsafe Homebrew prefix owner, group or permissions: #{path}"
      end
      [File.realpath(path), stat.gid]
    end

    def cellar
      prefix
      File.realpath(HOMEBREW_CELLAR.to_s)
    end

    def fingerprint(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end

    def present?(path)
      File.exist?(path) || File.symlink?(path)
    end

    def safe_link_parent!(path)
      parent = File.dirname(path)
      until parent == prefix
        raise Error, "link path outside prefix" unless parent.start_with?("#{prefix}/")
        if present?(parent)
          safe_path!(parent, prefix)
          raise Error, "link parent is not a directory: #{parent}" unless File.directory?(parent)
        end
        parent = File.dirname(parent)
      end
    end

    # Check every component, not just the leaf; receipt parents must not redirect IO.
    def safe_path!(path, root, file: false)
      _, trusted_gid = trusted_prefix
      path = File.expand_path(path)
      root = File.expand_path(root)
      raise Error, "path outside trusted root" unless path.start_with?("#{root}/")
      current = root
      ([root] + path.delete_prefix("#{root}/").split("/").map { |part| current = File.join(current, part) }).each do |part|
        stat = File.lstat(part)
        raise Error, "symlink refused: #{part}" if stat.symlink?
        group_safe = (stat.mode & 0o020).zero? || (stat.directory? && stat.gid == trusted_gid)
        unless stat.uid == Process.uid && (stat.mode & 0o002).zero? && group_safe
          raise Error, "unsafe owner or writable path: #{part}"
        end
      end
      raise Error, "not a regular file: #{path}" if file && !File.file?(path)
      path
    end

    def read_receipt(path, root)
      safe_path!(path, root, file: true)
      raise Error, "receipt exceeds 8 MiB" if File.size(path) > LIMIT
      File.open(path, File::RDONLY | File::NOFOLLOW) do |io|
        stat = io.stat
        raise Error, "unsafe receipt" unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o022).zero?
        bytes = io.read(LIMIT + 1)
        raise Error, "receipt exceeds 8 MiB" if bytes.bytesize > LIMIT
        parse_receipt(bytes)
        bytes
      end
    end

    def parse_receipt(bytes)
      data = JSON.parse(bytes)
      source = data["source"] if data.is_a?(Hash)
      unless source.is_a?(Hash) && (source["tap"].nil? || source["tap"].is_a?(String)) &&
             (source["path"].nil? || source["path"].is_a?(String)) && !data.key?("tabfile")
        raise Error, "malformed receipt source"
      end
      data
    rescue JSON::ParserError => e
      raise Error, "malformed receipt JSON: #{e.message}"
    end

    def receipt_record(kind, name, version, path, root, metadata = nil)
      bytes = read_receipt(path, root)
      source = parse_receipt(bytes).fetch("source")
      { "kind" => kind, "name" => name, "version" => version,
        "id" => [kind, name, version, metadata].compact.join("/"),
        "sha256" => Digest::SHA256.hexdigest(bytes), "bytes" => bytes,
        "tap" => source["tap"], "source_path" => source["path"], "metadata" => metadata }
    end

    def formula_record(name, version)
      name!(name)
      component!(version)
      receipt_record("formula", name, version, File.join(cellar, name, version, RECEIPT), cellar)
    end

    def git(path, *args, optional: false)
      out, err, status = Open3.capture3({ "GIT_OPTIONAL_LOCKS" => "0", "GIT_TERMINAL_PROMPT" => "0" },
                                       "git", "-C", path, *args)
      raise Error, "tap git inspection failed: #{err.strip}" unless status.success? || optional
      status.success? ? out.strip : nil
    end

    def allowed_remote?(name, remote)
      repos = name == LEGACY ? %w[homebrew-jamal-arcana homebrew-arcana] : %w[homebrew-arcana]
      repos.any? do |repo|
        ["https://github.com/Noswad123/#{repo}", "https://github.com/noswad123/#{repo}",
         "git@github.com:Noswad123/#{repo}", "git@github.com:noswad123/#{repo}",
         "ssh://git@github.com/Noswad123/#{repo}", "ssh://git@github.com/noswad123/#{repo}"].any? do |base|
          remote == base || remote == "#{base}.git"
        end
      end
    end

    def taps
      result = [CANONICAL, LEGACY].to_h do |name|
        [name, { "installed" => false, "path" => File.expand_path(Tap.fetch(name).path.to_s) }]
      end
      Tap.each do |tap|
        next unless tap.installed?

        name = tap.name.downcase
        path = File.realpath(tap.path.to_s)
        problems = []
        status = git(path, "status", "--porcelain=v1", "--untracked-files=all")
        problems << "dirty, staged, untracked or unmerged files" unless status.empty?
        stashes = git(path, "stash", "list", "--format=%H")
        problems << "local stashes" unless stashes.empty?
        upstream = git(path, "rev-parse", "--abbrev-ref", "@{upstream}", optional: true)
        ahead = upstream && git(path, "rev-list", "--count", "@{upstream}..HEAD")
        problems << "missing upstream" unless upstream
        problems << "local commits relative to upstream" if ahead && ahead != "0"
        remote = git(path, "remote", "get-url", "origin", optional: true).to_s
        if [CANONICAL, LEGACY].include?(name) && !allowed_remote?(name, remote)
          problems << "unexpected origin remote"
        end
        entry = { "installed" => true, "path" => path, "remote" => remote,
                  "head" => git(path, "rev-parse", "HEAD"), "clean" => problems.empty?, "problems" => problems }
        entry["fingerprint"] = fingerprint([entry, status, stashes, upstream, ahead])
        result[name] = entry
      end
      result
    end

    def api_receipts?
      defined?(Keg) && Keg.public_method_defined?(:lock) && defined?(Tab) && Tab.respond_to?(:from_file_content) &&
        %i[source source= tabfile to_json write].all? { |method| Tab.public_method_defined?(method) }
    end

    def api_links?
      defined?(Keg) && Keg.respond_to?(:keg_link_directories) && %i[lock link unlink optlink remove_opt_record aliases oldname_opt_records].all? do |method|
        Keg.public_method_defined?(method)
      end
    end

    def cellar_directory?(path)
      stat = File.lstat(path)
      raise Error, "symlink refused: #{path}" if stat.symlink?
      return false if stat.file?
      raise Error, "unexpected Cellar entry (#{stat.ftype}): #{path}" unless stat.directory?
      true
    end

    def inventory(names)
      raise Error, "names must be an array" unless names.is_a?(Array)
      names.each { |name| name!(name) }
      prefix
      installed_taps = taps
      blockers = installed_taps.flat_map { |name, tap| Array(tap["problems"]).map { |problem| "#{name}: #{problem}" } }
      unless names.empty?
        # Bare names include prospective Arcana installs with no rack or Tab.
        # Conservatively guard the known tap owners for the entire scope.
        [CANONICAL, LEGACY].uniq { |tap| tap.split("/").first }.each do |tap|
          preflight_cleanup(tap)
        rescue Error, SystemCallError => e
          blockers << "prospective canonical installation: #{e.message}"
        end
      end
      receipts = []
      Dir.children(cellar).sort.each do |name|
        rack = File.join(cellar, name)
        next unless cellar_directory?(rack)
        name!(name)
        safe_path!(rack, cellar)
        Dir.children(rack).sort.each do |version|
          next unless cellar_directory?(File.join(rack, version))
          record = formula_record(name, version)
          receipts << record if [LEGACY, CANONICAL].include?(record["tap"])
        rescue Error, SystemCallError => e
          blockers << "#{name}/#{version}: #{e.message}"
        end
      rescue Error, SystemCallError => e
        blockers << "#{name}: #{e.message}"
      end
      caskroot = defined?(HOMEBREW_CASKROOM) ? File.expand_path(HOMEBREW_CASKROOM.to_s) : File.join(prefix, "Caskroom")
      begin
        if present?(caskroot)
          safe_path!(caskroot, prefix)
          Find.find(caskroot) do |path|
            if File.symlink?(path) && (path.include?("/.metadata/") || path.end_with?("/.metadata"))
              raise Error, "symlink refused in Caskroom: #{path}"
            end
            next unless File.basename(path) == RECEIPT
            relative = path.delete_prefix("#{caskroot}/").split("/")
            unless [3, 5].include?(relative.size) && relative[1] == ".metadata"
              raise Error, "unsupported cask receipt layout: #{path}"
            end
            name = relative.first
            if relative.size == 3
              version = parse_receipt(read_receipt(path, caskroot)).fetch("source")["version"]
              token = "main"
            else
              _, _, version, token = relative
              token = "timestamp-#{component!(token)}"
            end
            name!(name)
            component!(version)
            component!(token)
            record = receipt_record("cask", name, version, path, caskroot, token)
            receipts << record if [LEGACY, CANONICAL].include?(record["tap"])
            blockers << "#{record['id']}: legacy cask receipt mutation unsupported (Cask::Tab lock API)" if record["tap"] == LEGACY
          end
        end
      rescue Error, SystemCallError => e
        blockers << "cask receipts: #{e.message}"
      end
      # Validate every legacy receipt, not just the names selected for upgrading.
      # No canonical tap or definition needs to exist to prove lossless Tab IO.
      receipts.select { |record| record["tap"] == LEGACY && record["kind"] == "formula" }.each do |record|
        planned = parse_receipt(record.fetch("bytes"))
        source = planned.fetch("source")
        if source["path"]
          oldroot = installed_taps.fetch(LEGACY).fetch("path")
          relative = source["path"].delete_prefix("#{oldroot}/")
          unless source["path"].start_with?("#{oldroot}/") && File.expand_path(source["path"]) == source["path"] &&
                 relative.match?(%r{\A(?:[a-zA-Z0-9+@._-]+/)*#{Regexp.escape(record.fetch('name'))}\.rb\z})
            raise Error, "unsupported receipt source.path (not a trusted legacy formula path)"
          end
          source["path"] = File.join(installed_taps.fetch(CANONICAL).fetch("path"), relative)
        end
        source["tap"] = CANONICAL
        load_tab(record.fetch("bytes"), record_path(record), planned)
      rescue StandardError, ScriptError => e
        blockers << "#{record['id']}: receipt preflight: #{e.message}"
      end
      kegs = {}
      names.uniq.each do |name|
        state = snapshot(name)
        kegs[name] = state
        unless state.fetch("versions").empty?
          raise Error, "unsupported exact Keg link API" unless api_links?
          preflight_links(name, state.fetch("versions"), state)
          validate_prior_links!(name, state)
        end
      rescue StandardError, ScriptError => e
        blockers << "#{name}: #{e.message}"
      end
      { "prefix" => prefix, "cellar" => cellar, "repository" => File.expand_path(HOMEBREW_REPOSITORY.to_s),
        "brew_version" => HOMEBREW_VERSION.to_s, "taps" => installed_taps, "receipts" => receipts,
        "kegs" => kegs, "blockers" => blockers,
        "capabilities" => { "receipt_api" => !!api_receipts?, "exact_links" => !!api_links? } }
    end

    def link_version(path, name, versions)
      safe_link_parent!(path)
      return nil unless present?(path)
      raise Error, "unexpected non-symlink: #{path}" unless File.symlink?(path)
      target = File.realpath(path)
      version = File.basename(target)
      unless versions.include?(version) && target == File.join(cellar, name, version)
        raise Error, "link does not reference a retained real keg: #{path}"
      end
      version
    end

    def snapshot(name)
      name!(name)
      rack = File.join(cellar, name)
      versions = []
      hashes = {}
      rack_present = begin
        raise Error, "not a directory: #{rack}" unless cellar_directory?(rack)
        true
      rescue Errno::ENOENT
        false
      end
      if rack_present
        safe_path!(rack, cellar)
        versions = Dir.children(rack).sort.select { |version| cellar_directory?(File.join(rack, version)) }
        versions.each do |version|
          hashes[version] = formula_record(name, version).fetch("sha256")
        end
      end
      linked = link_version(File.join(prefix, "var/homebrew/linked", name), name, versions)
      opt = link_version(File.join(prefix, "opt", name), name, versions)
      raise Error, "linked and opt keg disagree" if linked && linked != opt
      links = {}
      link_state = {}
      branches = []
      source_paths(name, versions).each do |relative|
        path = File.join(prefix, relative)
        next if branches.any? { |branch| path.start_with?("#{branch}/") }
        safe_link_parent!(path)
        link_state[path] = nil
        next unless File.symlink?(path)
        target = File.realpath(path)
        source = linked && File.join(rack, linked, relative)
        unless source && File.exist?(source) && target == File.realpath(source) && target.start_with?("#{rack}/#{linked}/")
          raise Error, "prefix link disagrees with linked keg: #{path}"
        end
        links[path] = target
        link_state[path] = File.expand_path(File.readlink(path), File.dirname(path))
        branches << path
      end
      # Include opt aliases, since native optlink can delete and recreate them.
      opt_links = {}
      ["opt", "var/homebrew/linked"].each do |dir|
        base = File.join(prefix, dir)
        next unless Dir.exist?(base)
        raise Error, "symlinked link directory" if File.symlink?(base)
        Dir.children(base).sort.each do |entry|
          path = File.join(base, entry)
          next unless File.symlink?(path)
          target = File.expand_path(File.readlink(path), base)
          opt_links[path] = File.realpath(path) if target.start_with?("#{rack}/")
        end
      end
      state = { "versions" => versions, "linked" => linked, "opt" => opt,
                "receipts" => hashes, "links" => links, "link_state" => link_state, "opt_links" => opt_links }
      state.merge("fingerprint" => fingerprint(state))
    end

    def source_paths(name, versions)
      versions.flat_map do |version|
        keg = File.join(cellar, name, version)
        LINK_ROOTS.flat_map do |root|
          path = File.join(keg, root)
          next [] unless present?(path)
          safe_path!(path, cellar)
          paths = []
          Find.find(path) { |src| paths << src.delete_prefix("#{keg}/") }
          paths
        end
      end.uniq.sort
    end

    # Deliberately conservative model of Keg#link_dir. Ambiguous expanded
    # directory layouts and side-effecting info registration are refused.
    def link_strategy(root, relative)
      case root
      when "var" then :skip
      when "etc" then :mkpath
      when "bin", "sbin" then :skip_dir
      when "include" then relative.match?(/\Apostgresql@\d+/) ? :mkpath : :link
      when "Frameworks" then relative.match?(%r{[^/]*\.framework(/Versions)?$}) ? :mkpath : :link
      when "share"
        raise Error, "native info registration is not safely restorable" if relative.match?(%r{info/(?:[^.].*?\.info(?:\.gz)?|dir)$})
        return :skip_file if relative == "locale/locale.alias" || relative.match?(%r{\Aicons/.*/icon-theme\.cache$})
        if SHARE_DIRECTORIES.include?(relative) || relative.match?(%r{(?:locale|man)/(?:[a-z]{2}|C|POSIX)(?:_[A-Z]{2})?(?:\.[a-zA-Z\-0-9]+(?:@.+)?)?}) ||
           relative.match?(%r{\A(?:icons/|zsh|fish|pwsh|lua/|guile/|postgresql@\d+|pypy)})
          :mkpath
        else
          :link
        end
      when "lib"
        return :skip_file if relative == "charset.alias"
        if %w[cps pkgconfig cmake dtrace ghc php].include?(relative) ||
           relative.match?(%r{\A(?:gdk-pixbuf|gio|lua|mecab|node|ocaml|perl5|postgresql@\d+|pypy|python[23]\.\d+|R|ruby)})
          :mkpath
        else
          :link
        end
      else raise Error, "unsupported native link root"
      end
    end

    def native_layout(name, version)
      keg = File.join(cellar, name, version)
      result = {}
      LINK_ROOTS.each do |root|
        path = File.join(keg, root)
        next unless present?(path)
        safe_path!(path, cellar)
        Find.find(path) do |src|
          next if src == path
          relative = src.delete_prefix("#{path}/")
          strategy = link_strategy(root, relative)
          directory = File.directory?(src) && !File.symlink?(src)
          next if directory && strategy == :mkpath
          if strategy == :skip || (!directory && strategy == :skip_file) ||
             (directory && (strategy == :skip_dir || File.extname(src) == ".app")) ||
             (!directory && (File.basename(src) == ".DS_Store" || (src.include?("/site-packages/") && %w[.pyc .pyo].include?(File.extname(src)))))
            Find.prune
          end
          unless File.realpath(src).start_with?("#{keg}/")
            raise Error, "source link outside keg is not safely restorable: #{src}"
          end
          dst = File.join(prefix, root, relative)
          result[dst] = src
          Find.prune if directory
        end
      end
      result
    end

    def record_path(record)
      raise Error, "record must be an object" unless record.is_a?(Hash)
      raise Error, "cask receipt mutation unsupported (Cask::Tab lock API)" unless record["kind"] == "formula"
      name = name!(record.fetch("name"))
      version = component!(record.fetch("version"))
      raise Error, "invalid receipt id" unless record["id"] == "formula/#{name}/#{version}"
      bytes = record.fetch("bytes")
      raise Error, "invalid receipt bytes" unless bytes.is_a?(String) && bytes.bytesize <= LIMIT
      data = parse_receipt(bytes)
      unless Digest::SHA256.hexdigest(bytes) == record["sha256"] && data["source"]["tap"] == record["tap"] &&
             data["source"]["path"] == record["source_path"] && [LEGACY, CANONICAL].include?(record["tap"])
        raise Error, "receipt record digest or source mismatch"
      end
      File.join(cellar, name, version, RECEIPT)
    end

    def planned_receipt(record)
      raise Error, "receipt is not legacy-owned" unless record["tap"] == LEGACY
      installed_taps = taps
      canonical = installed_taps.fetch(CANONICAL)
      raise Error, "canonical tap missing, unsafe or unexpected origin" unless canonical["installed"] && canonical["clean"]
      tap = Tap.fetch(CANONICAL)
      name = record.fetch("name")
      files = tap.formula_files.select { |file| File.basename(file.to_s) == "#{name}.rb" }
      raise Error, "unknown or ambiguous canonical formula: #{name}" unless files.size == 1
      destination = safe_path!(files.first.to_s, canonical.fetch("path"), file: true)
      formula = Formulary.factory(Pathname.new(destination))
      unless formula.name == name && formula.tap&.name&.downcase == CANONICAL &&
             File.realpath(formula.path.to_s) == destination
        raise Error, "canonical formula declares a different identity"
      end
      data = parse_receipt(record.fetch("bytes"))
      source = data.fetch("source")
      oldpath = source["path"]
      if oldpath
        oldroot = installed_taps.fetch(LEGACY).fetch("path")
        relative = destination.delete_prefix("#{canonical.fetch('path')}/")
        unless oldpath == File.join(oldroot, relative)
          raise Error, "unsupported receipt source.path (not exact legacy formula path)"
        end
        source["path"] = destination
      end
      source["tap"] = CANONICAL
      data
    end

    def load_tab(bytes, path, planned)
      raise Error, "unsupported receipt API" unless api_receipts?
      tab = Tab.from_file_content(bytes, Pathname.new(path))
      raise Error, "Tab round trip loses or normalizes receipt fields" unless JSON.parse(tab.to_json) == parse_receipt(bytes)
      tab.source = JSON.parse(JSON.generate(planned.fetch("source")))
      raise Error, "Tab serialization changes unrelated receipt fields" unless JSON.parse(tab.to_json) == planned
      raise Error, "Tab API changed receipt destination" unless tab.tabfile.to_s == path
      tab
    end

    def change_receipt(record, expected_sha = nil)
      path = record_path(record)
      read_receipt(path, cellar)
      planned = expected_sha ? parse_receipt(record.fetch("bytes")) : planned_receipt(record)
      raise Error, "unsupported Keg lock API" unless defined?(Keg) && Keg.public_method_defined?(:lock)
      tab = load_tab(record.fetch("bytes"), path, planned)
      Keg.new(Pathname.new(File.dirname(path))).lock do
        current = read_receipt(path, cellar)
        expected = expected_sha || record.fetch("sha256")
        raise Error, "concurrent receipt change (digest mismatch)" unless Digest::SHA256.hexdigest(current) == expected
        raise Error, "concurrent receipt bytes change" if !expected_sha && current != record.fetch("bytes")
        # Restore also validates the current API round trip before overwriting it.
        load_tab(current, path, parse_receipt(current))
        tab.write
        verified = formula_record(record.fetch("name"), record.fetch("version"))
        raise Error, "receipt write verification failed" unless parse_receipt(verified.fetch("bytes")) == planned
        return { "receipt" => verified }
      end
    end

    def validate_snapshot!(state)
      raise Error, "invalid snapshot" unless state.is_a?(Hash) && state["fingerprint"] == fingerprint(state.reject { |key, _| key == "fingerprint" })
      unless state["versions"].is_a?(Array) && state["receipts"].is_a?(Hash) && state["links"].is_a?(Hash) && state["link_state"].is_a?(Hash) && state["opt_links"].is_a?(Hash) &&
             state["versions"].uniq == state["versions"] && state["receipts"].keys.sort == state["versions"].sort
        raise Error, "invalid snapshot collections"
      end
      state.fetch("versions").each { |version| component!(version) }
      %w[linked opt].each do |key|
        raise Error, "snapshot references missing keg" unless state[key].nil? || state["versions"].include?(state[key])
      end
      raise Error, "snapshot linked/opt mismatch" if state["linked"] && state["linked"] != state["opt"]
    end

    def validate_prior_links!(name, before)
      rack = File.join(cellar, name)
      predicted = before["linked"] ? native_layout(name, before["linked"]) : {}
      observed = before.fetch("link_state").reject { |_, target| target.nil? }
      unless observed == predicted && before["links"] == predicted.transform_values { |src| File.realpath(src) }
        raise Error, "partial or expanded prior prefix links cannot be restored by Keg API"
      end
      branches = predicted.keys
      paths = source_paths(name, before.fetch("versions")).map { |relative| File.join(prefix, relative) }
      paths.reject! { |path| branches.any? { |branch| path.start_with?("#{branch}/") } }
      unless before.fetch("link_state").keys.sort == paths.sort
        raise Error, "prior prefix link state omits absent paths or includes unrelated paths"
      end
      predicted = {}
      predicted[File.join(prefix, "var/homebrew/linked", name)] = File.join(rack, before["linked"]) if before["linked"]
      if before["opt"]
        target = File.join(rack, before["opt"])
        aliases = Keg.new(Pathname.new(target)).aliases
        ([name] + aliases).each do |entry|
          name!(entry)
          predicted[File.join(prefix, "opt", entry)] = target
        end
      end
      unless before["opt_links"] == predicted
        raise Error, "prior opt/linked aliases cannot be restored exactly by Keg API"
      end
    end

    def preflight_cleanup(tap)
      unless /\A[a-zA-Z0-9_-]+\/[a-zA-Z0-9_.-]+\z/.match?(tap)
        raise Error, "unsupported keg tap identity"
      end
      # Keg#remove_old_aliases can recursively delete this historical directory,
      # including when optlink is installing a previously missing package.
      obsolete = File.join(prefix, "opt", tap.split("/").first.downcase)
      safe_link_parent!(obsolete)
      if present?(obsolete) && !File.symlink?(obsolete)
        raise Error, "native Keg alias cleanup would touch unrelated path: #{obsolete}"
      end
    end

    def preflight_links(name, versions, current)
      roots = Keg.keg_link_directories
      unless [LINK_ROOTS - ["Frameworks"], LINK_ROOTS].any? { |known| roots.is_a?(Array) && roots.sort == known.sort }
        raise Error, "unsupported native Keg link roots"
      end
      rack = File.join(cellar, name)
      versions.each do |version|
        keg = Keg.new(Pathname.new(File.join(rack, version)))
        record = formula_record(name, version)
        data = parse_receipt(record.fetch("bytes"))
        # Native cleanup uses Tab's effective tap, which older receipt fields
        # can override. Reject normalization before trusting the cleanup user.
        load_tab(record.fetch("bytes"), File.join(rack, version, RECEIPT), data)
        source = data.fetch("source")
        preflight_cleanup(source["tap"]) if source["tap"]
        # Old-name aliases have private cleanup semantics that cannot be bounded here.
        raise Error, "old-name opt records unsupported" unless keg.oldname_opt_records.empty?
        aliases = keg.aliases
        cleanup_aliases = aliases + Dir.glob(File.join(prefix, "opt", "#{name}@*")).map { |path| File.basename(path) }
        cleanup_aliases.uniq.each do |entry|
          name!(entry)
          ["opt", "var/homebrew/linked"].each do |dir|
            path = File.join(prefix, dir, entry)
            safe_link_parent!(path)
            next unless present?(path)
            unless File.symlink?(path) && current.fetch("opt_links")[path] == File.realpath(path)
              raise Error, "foreign alias collision: #{path}"
            end
          end
        end
        # Even absent aliases would be created by optlink during installation;
        # remove_opt_record cannot put that originally absent state back.
        raise Error, "native opt aliases are not safely restorable" unless aliases.empty?
        # Check every retained version, since unlink/link may touch a different
        # source tree during rollback. No native dry runs or writes are needed.
        native_layout(name, version)
        LINK_ROOTS.each do |dir|
          source = File.join(rack, version, dir)
          next unless present?(source)
          raise Error, "native unlink cannot restore this link root: #{dir}" unless roots.include?(dir)
          raise Error, "symlinked keg link root unsupported" if File.symlink?(source)
          Find.find(source) do |src|
            relative = src.delete_prefix("#{rack}/#{version}/")
            dst = File.join(prefix, relative)
            safe_link_parent!(dst)
            next unless present?(dst)
            strategy = src == source ? :mkpath : link_strategy(dir, src.delete_prefix("#{source}/"))
            if File.directory?(src) && !File.symlink?(src) && File.directory?(dst) && !File.symlink?(dst) && strategy != :mkpath
              raise Error, "expanded prefix directory cannot be restored exactly: #{dst}"
            end
            next if strategy == :skip || (strategy == :skip_file && !File.directory?(src))
            if File.symlink?(dst)
              target = File.realpath(dst)
              owner = current["linked"] && File.join(rack, current["linked"], relative)
              unless owner && File.exist?(owner) && target == File.realpath(owner) && target.start_with?("#{rack}/#{current['linked']}/")
                raise Error, "foreign prefix link: #{dst}"
              end
              Find.prune if File.directory?(src)
            elsif !File.directory?(src) || !File.directory?(dst) || File.symlink?(src)
              raise Error, "foreign prefix file: #{dst}"
            end
          end
        end
      end
    end

    def restore_links(name, before, expected)
      name!(name)
      validate_snapshot!(before)
      validate_snapshot!(expected)
      raise Error, "unsupported exact Keg link API" unless api_links?
      raise Error, "no retained keg for locking" if expected.fetch("versions").empty?
      raise Error, "concurrent keg state change" unless snapshot(name) == expected
      locker = Keg.new(Pathname.new(File.join(cellar, name, component!(expected.fetch("versions").first))))
      locker.lock do
        current = snapshot(name)
        raise Error, "concurrent keg state change" unless current == expected
        before.fetch("receipts").each do |version, sha|
          raise Error, "prior keg missing or receipt changed" unless current.fetch("receipts")[version] == sha
        end
        validate_prior_links!(name, before)
        preflight_links(name, current.fetch("versions"), current)
        # Native optlink creates aliases; refuse states that would need manual deletion.
        target = Keg.new(Pathname.new(File.join(cellar, name, before["linked"]))) if before["linked"]
        if !before["opt"] && current.fetch("opt_links").keys.any? { |path| ![File.join(prefix, "opt", name), File.join(prefix, "var/homebrew/linked", name)].include?(path) }
          raise Error, "removing opt aliases unsupported"
        end
        if current["linked"] != before["linked"] || current["links"] != before["links"]
          Keg.new(Pathname.new(File.join(cellar, name, current["linked"]))).unlink if current["linked"]
          target.link(overwrite: false) if before["linked"]
        end
        now = snapshot(name)
        if now["opt"] != before["opt"]
          if before["opt"]
            Keg.new(Pathname.new(File.join(cellar, name, before["opt"]))).optlink(overwrite: false)
          elsif now["opt"]
            Keg.new(Pathname.new(File.join(cellar, name, now["opt"]))).remove_opt_record
          end
        end
        fresh = snapshot(name)
        unless %w[linked opt links opt_links].all? { |key| fresh[key] == before[key] } &&
               before.fetch("link_state").all? { |path, target| fresh.fetch("link_state").key?(path) && fresh.fetch("link_state")[path] == target } &&
               before.fetch("receipts").all? { |version, sha| fresh.fetch("receipts")[version] == sha }
          raise Error, "link restoration verification failed; inspect retained kegs"
        end
        { "keg" => fresh }
      end
    end
  end
end

exit ArcanaBrewHelper.cli if $PROGRAM_NAME == __FILE__
