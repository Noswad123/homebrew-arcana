# frozen_string_literal: true

require "json"
require "digest"
require "open3"
require "timeout"
require "securerandom"
require "rbconfig"
require "shellwords"

# Deliberately separate from the CLI and the Homebrew-private API adapter.
module ArcanaUpdate
  CANONICAL = "noswad123/arcana"
  LEGACY = "noswad123/jamal-arcana"
  LIMIT = 16 * 1024 * 1024
  NAME = /\A[a-z0-9][a-z0-9+@._-]*\z/
  COMPONENT = /\A[a-zA-Z0-9][a-zA-Z0-9+@._,-]*\z/
  SHA256 = /\A[0-9a-f]{64}\z/
  PACKAGE = /\A[a-zA-Z0-9][a-zA-Z0-9+@._-]*(?:\/[a-zA-Z0-9][a-zA-Z0-9+@._-]*){0,2}\z/
  class Error < StandardError; end

  def self.run(command:, data:, options:, root:, manifest_path:, program:)
    Workflow.new(command: command, data: data, options: options, root: root,
                 manifest_path: manifest_path, program: program).run
  rescue Error, SystemCallError, IOError, JSON::ParserError => e
    warn "arcana update: #{e.message}"
    1
  end

  class Backend
    ENVIRONMENT = { "HOMEBREW_NO_AUTO_UPDATE" => "1", "HOMEBREW_NO_INSTALL_CLEANUP" => "1",
                    "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" => "1", "HOMEBREW_NO_ANALYTICS" => "1" }.freeze
    attr_reader :brew

    def initialize(brew: nil, helper: File.join(__dir__, "arcana-brew-helper.rb"))
      # Do not realpath this: Homebrew derives its prefix from the logical launcher.
      @brew = brew || ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).filter_map do |dir|
        next if dir.empty?
        candidate = File.expand_path("brew", dir)
        candidate if File.file?(candidate) && File.executable?(candidate)
      end.first
      raise Error, "brew executable not found on PATH" unless @brew && @brew.start_with?("/")
      @helper = File.expand_path(helper)
      raise Error, "Homebrew helper missing: #{@helper}" unless File.file?(@helper)
    end

    def execute(args, input: "", mutation: false)
      output = diagnostics = nil
      status = nil
      Open3.popen3(ENVIRONMENT, @brew, *args, pgroup: true) do |stdin, stdout, stderr, wait|
        readers = [stdout, stderr].map do |io|
          Thread.new do
            bytes = io.read(LIMIT + 1).to_s
            raise Error, "Homebrew output exceeds safety limit" if bytes.bytesize > LIMIT
            bytes
          end
        end
        writer = Thread.new { stdin.write(input); stdin.close }
        begin
          Timeout.timeout(mutation ? 7200 : 120) do
            writer.value
            output, diagnostics = readers.map(&:value)
            status = wait.value
          end
        ensure
          unless status
            begin
              Process.kill("TERM", -wait.pid)
              Timeout.timeout(5) { wait.value }
            rescue Errno::ESRCH, Timeout::Error
              Process.kill("KILL", -wait.pid) rescue Errno::ESRCH
            end
          end
          [stdin, stdout, stderr].each { |io| io.close unless io.closed? }
          ([writer] + readers).each { |thread| thread.join rescue IOError }
        end
      end
      unless status.success?
        raise Error, "brew #{args.join(' ')} failed: #{diagnostics.to_s.strip}"
      end
      output
    rescue Timeout::Error
      raise Error, "brew #{args.join(' ')} timed out; inspect the journal before resuming"
    end

    def json(*args)
      JSON.parse(execute(args))
    rescue JSON::ParserError => e
      raise Error, "malformed Homebrew JSON (#{args.join(' ')}): #{e.message}"
    end

    def helper(operation, **fields)
      request = { "protocol" => 1, "operation" => operation }.merge(fields.transform_keys(&:to_s))
      bytes = JSON.generate(request)
      raise Error, "helper request exceeds protocol limit" if bytes.bytesize > 8 * 1024 * 1024
      reply = JSON.parse(execute(["ruby", "--", @helper], input: bytes, mutation: operation != "inventory"))
      unless reply.is_a?(Hash) && reply["protocol"] == 1 && !reply.key?("error")
        raise Error, "invalid helper response: #{reply.inspect[0, 1000]}"
      end
      reply
    rescue JSON::ParserError => e
      raise Error, "malformed helper response: #{e.message}"
    end

    def mutate(*args, timeout: 7200, termination_timeout: 5)
      timeout, termination_timeout = Float(timeout), Float(termination_timeout)
      unless timeout.finite? && timeout.positive? && termination_timeout.finite? && termination_timeout >= 0
        raise Error, "mutation timeout must be positive and termination timeout nonnegative"
      end
      command = Shellwords.join([@brew, *args])
      puts "$ #{command}"
      $stdout.flush
      $stderr.flush
      terminal = mutation_terminal
      pid = status = nil
      # Do not allow an interrupt between spawn and registering its cleanup.
      Thread.handle_interrupt(Interrupt => :never) do
        pid = Process.spawn(ENVIRONMENT, @brew, *args, in: STDIN, out: STDOUT, err: STDERR, pgroup: true)
        begin
          Thread.handle_interrupt(Interrupt => :immediate) do
            if terminal
              set_terminal_group(terminal, pid)
              # A fast prompt can encounter SIGTTIN before foreground handoff.
              Process.kill("CONT", -pid) rescue Errno::ESRCH
            end
            Timeout.timeout(timeout) { _, status = Process.wait2(pid, Process::WUNTRACED) }
          end
          if status.stopped?
            raise Error, "#{command} stopped by signal #{status.stopsig}; stopping the build group rather than leaving a suspended build"
          end
          unless status.success?
            reason = status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
            raise Error, "#{command} failed (#{reason}); see native Homebrew output above"
          end
        rescue Timeout::Error
          raise Error, "#{command} timed out; inspect the journal before resuming"
        ensure
          failure = $!
          cleanup_error = nil
          begin
            stop_mutation_group(pid, status, termination_timeout)
          rescue SystemCallError, IOError => e
            cleanup_error = e
          ensure
            begin
              set_terminal_group(terminal, terminal[:group]) if terminal
            rescue SystemCallError, IOError => e
              cleanup_error ||= e
            end
          end
          if cleanup_error
            message = "mutation process/terminal cleanup failed: #{cleanup_error.message}"
            failure ? warn(message) : raise(Error, message)
          end
        end
      end
      nil
    end

    def mutation_terminal
      return unless STDIN.tty?
      get, set = if RbConfig::CONFIG["host_os"].include?("linux")
                   [0x540f, 0x5410] # TIOCGPGRP / TIOCSPGRP
                 elsif RbConfig::CONFIG["host_os"].include?("darwin")
                   [0x40047477, 0x80047476]
                 else
                   raise Error, "foreground terminal handoff unsupported on this platform"
                 end
      group = [0].pack("i!")
      STDIN.ioctl(get, group)
      group = group.unpack1("i!")
      raise Error, "run arcana in the foreground to use native Homebrew prompts" unless group == Process.getpgrp
      { io: STDIN, request: set, group: group }
    rescue Errno::ENOTTY
      # A tty descriptor need not be this process's controlling terminal.
      nil
    end

    def set_terminal_group(terminal, group)
      Thread.handle_interrupt(Interrupt => :never) do
        previous = Signal.trap("TTOU", "IGNORE")
        begin
          terminal[:io].ioctl(terminal[:request], [group].pack("i!"))
        ensure
          Signal.trap("TTOU", previous)
        end
      end
    end

    def stop_mutation_group(pid, status, grace)
      reaped = status && !status.stopped?
      Process.kill("TERM", -pid) rescue Errno::ESRCH
      Process.kill("CONT", -pid) rescue Errno::ESRCH
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace
      loop do
        unless reaped
          begin
            reaped = !!Process.waitpid2(pid, Process::WNOHANG)
          rescue Errno::ECHILD
            reaped = true
          end
        end
        begin
          Process.kill(0, -pid)
        rescue Errno::ESRCH
          break
        end
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.02
      end
      Process.kill("KILL", -pid) rescue Errno::ESRCH
    ensure
      begin
        Process.waitpid(pid) unless reaped
      rescue Errno::ECHILD
        nil
      end
    end

    def handoff(entrypoint, args, env:)
      exec(env, entrypoint, *args)
    end
  end

  # All paths are checked component by component, including existing ancestors.
  # No filesystem changes occur until open! (after plan approval).
  class Journal
    attr_reader :path, :data

    def initialize(prefix, state_home: nil)
      home = state_home || ENV["XDG_STATE_HOME"] || File.join(Dir.home, ".local", "state")
      raise Error, "state home must be absolute" unless home.start_with?("/")
      @directory = File.join(File.expand_path(home), "arcana", "update", Digest::SHA256.hexdigest(prefix)[0, 24])
      @path = File.join(@directory, "active.json")
    end

    def safe_path(path, create: false)
      current = "/"
      File.expand_path(path).split("/").reject(&:empty?).each do |component|
        current = File.join(current, component)
        if !File.exist?(current) && !File.symlink?(current)
          return false unless create
          Dir.mkdir(current, 0o700)
          File.open(File.dirname(current), File::RDONLY) { |io| io.fsync }
        end
        stat = File.lstat(current)
        unless !stat.symlink? && stat.directory? && [0, Process.uid].include?(stat.uid) && (stat.mode & 0o022).zero?
          raise Error, "unsafe journal directory: #{current}"
        end
      end
      true
    end

    def read_file(path)
      return nil unless File.exist?(path) || File.symlink?(path)
      stat = File.lstat(path)
      unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && stat.size <= LIMIT && stat.nlink == 1
        raise Error, "unsafe or oversized journal: #{path}"
      end
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
        stat = io.stat
        unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && stat.size <= LIMIT && stat.nlink == 1
          raise Error, "unsafe or oversized journal: #{path}"
        end
        bytes = io.read(LIMIT + 1).to_s
        raise Error, "oversized journal: #{path}" if bytes.bytesize > LIMIT
        value = JSON.parse(bytes)
        unless value.is_a?(Hash) && value["schema"] == 1 && value["owner"] == Process.uid &&
               value["token"].is_a?(String) && /\A[0-9a-f]{48}\z/.match?(value["token"]) && value["operations"].is_a?(Array)
          raise Error, "unrecognized journal: #{path}"
        end
        value
      end
    end

    def peek
      return nil unless safe_path(@directory)
      read_file(@path)
    end

    def open!
      safe_path(@directory, create: true)
      stat = File.lstat(@directory)
      raise Error, "journal directory must be private and owned" unless stat.uid == Process.uid && (stat.mode & 0o077).zero?
      lock_path = File.join(@directory, "lock")
      if File.exist?(lock_path) || File.symlink?(lock_path)
        lock_stat = File.lstat(lock_path)
        raise Error, "unsafe workflow lock" unless lock_stat.file? && lock_stat.uid == Process.uid && (lock_stat.mode & 0o077).zero? && lock_stat.nlink == 1
      end
      @lock = File.open(lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600)
      stat = @lock.stat
      unless stat.file? && stat.uid == Process.uid && (stat.mode & 0o077).zero? && stat.nlink == 1
        raise Error, "unsafe workflow lock"
      end
      raise Error, "another arcana update is running" unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
      @lock.close_on_exec = true
      @data = read_file(@path)
      self
    end

    def replace(value)
      @data = value
      save
    end

    def atomic_write(path, value)
      raise Error, "journal directory disappeared" unless safe_path(@directory)
      read_file(path) if File.exist?(path) || File.symlink?(path)
      bytes = JSON.generate(value)
      raise Error, "journal exceeds #{LIMIT} bytes; stopping before mutation" if bytes.bytesize > LIMIT
      temporary = File.join(@directory, ".journal-#{SecureRandom.hex(12)}")
      begin
        File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |io|
          io.write(bytes)
          io.flush
          io.fsync
        end
        File.rename(temporary, path)
        File.open(@directory, File::RDONLY) { |io| io.fsync }
      ensure
        File.unlink(temporary) if File.exist?(temporary)
      end
    end

    def save
      atomic_write(@path, @data)
    end

    def complete!
      @data["status"] = "complete"
      save
      atomic_write(File.join(@directory, "last.json"), @data)
    end

    def close
      @lock&.close
      @lock = nil
    end
  end

  class Workflow
    def initialize(command:, data:, options:, root:, manifest_path:, program:, backend: nil, input: $stdin, output: $stdout)
      @command, @data, @options = command, data, options
      @root, @manifest_path, @program = File.expand_path(root), File.expand_path(manifest_path), File.expand_path(program)
      @backend, @input, @output = backend, input, output
      @handoff_token = ENV["ARCANA_UPDATE_HANDOFF_TOKEN"]
      raise Error, "unsupported update command" unless %w[install update self-update].include?(@command)
      raise Error, "canonical manifest required" unless data.is_a?(Hash) && data["tap"].to_s.downcase == CANONICAL
      @scope = scope
      raise Error, "manifest must include HEAD-managed arcana" unless @scope.any? { |item| item["name"] == "arcana" && item["head"] }
      @names = @scope.select { |item| item["kind"] == "formula" }.map { |item| item["name"] }
      @backend ||= Backend.new
    end

    def option(key)
      @options.respond_to?(key) && !!@options.public_send(key)
    end

    def platform(value)
      { "darwin" => "macos", "osx" => "macos", "mac" => "macos", "linuxbrew" => "linux" }.fetch(value.to_s.downcase, value.to_s.downcase)
    end

    def scope
      host = ENV["ARCANA_PLATFORM"] || (RbConfig::CONFIG["host_os"].include?("darwin") ? "macos" : "linux")
      result = []
      %w[formula cask].each do |kind|
        next if kind == "cask" && (!option(:include_casks) || platform(host) != "macos" || @command == "self-update")
        key = kind == "formula" ? "formulae" : "casks"
        items = Array(@data[key]).dup
        items.concat(Array(@data.dig("optional", key))) if option(:include_optional)
        items.each do |item|
          raise Error, "malformed manifest entry" unless item.is_a?(Hash)
          allowed = item["platforms"] || item["platform"]
          next if allowed && !Array(allowed).map { |p| platform(p) }.include?(platform(host))
          package = item["package"] || (item.fetch("name").include?("/") ? item["name"] : "#{CANONICAL}/#{item['name']}")
          name = item["installed_name"] || File.basename(item.fetch("name"))
          raise Error, "invalid package identity" unless PACKAGE.match?(package) && NAME.match?(name)
          next if @command == "self-update" && name != "arcana"
          head = item["update_channel"] == "head"
          if head && (kind != "formula" || package.downcase != "#{CANONICAL}/#{name}")
            raise Error, "HEAD policy only supports canonical formulae: #{package}"
          end
          result << { "kind" => kind, "name" => name, "package" => package, "head" => head }
        end
      end
      identities = result.map { |item| item["name"] }
      raise Error, "duplicate scoped package identities" unless identities.uniq == identities
      result.sort_by { |item| item["name"] == "arcana" ? 0 : 1 }
    rescue KeyError, TypeError => e
      raise Error, "malformed manifest scope: #{e.message}"
    end

    def inventory
      if @running_manifest_sha256 && @running_manifest_sha256 != manifest_identity
        raise Error, "manifest changed during the workflow; stop and resume for fresh approval"
      end
      value = @backend.helper("inventory", names: @names)
      unless value.is_a?(Hash) && value["protocol"] == 1 && %w[prefix cellar repository].all? { |key| absolute_path?(value[key]) } &&
             value["brew_version"].is_a?(String) && !value["brew_version"].empty? &&
             value["taps"].is_a?(Hash) && value["receipts"].is_a?(Array) && value["kegs"].is_a?(Hash) &&
             value["blockers"].is_a?(Array) && value["blockers"].all? { |entry| entry.is_a?(String) } &&
             value["capabilities"].is_a?(Hash) && %w[receipt_api exact_links].all? { |key| [true, false].include?(value["capabilities"][key]) }
        raise Error, "malformed helper inventory"
      end
      raise Error, "read-only preflight blocked: #{value['blockers'].join('; ')}" unless value["blockers"].empty?
      [CANONICAL, LEGACY].each { |tap| raise Error, "missing tap inventory #{tap}" unless value["taps"][tap].is_a?(Hash) }
      [CANONICAL, LEGACY].each do |tap|
        raise Error, "missing trusted tap path: #{tap}" unless absolute_path?(value["taps"][tap]["path"])
      end
      value["taps"].each do |name, tap|
        unless name.is_a?(String) && tap.is_a?(Hash) && [true, false].include?(tap["installed"]) &&
               (!tap["installed"] || (absolute_path?(tap["path"]) && tap["remote"].is_a?(String) && tap["head"].is_a?(String) &&
                !tap["head"].empty? && [true, false].include?(tap["clean"]) && tap["problems"].is_a?(Array) &&
                tap["problems"].all? { |problem| problem.is_a?(String) } && tap["fingerprint"].is_a?(String) && SHA256.match?(tap["fingerprint"])))
          raise Error, "malformed helper tap inventory: #{name}"
        end
        raise Error, "#{name}: unsafe checkout; local work left untouched" if tap["installed"] && tap["clean"] != true
        raise Error, "#{name}: checkout blockers: #{tap['problems'].join('; ')}" if tap["installed"] && !tap["problems"].empty?
      end
      @names.each { |name| validate_snapshot(value["kegs"].fetch(name)) }
      receipt_ids = []
      value["receipts"].each do |record|
        unless record.is_a?(Hash) && %w[id name version kind tap sha256 bytes].all? { |key| record[key].is_a?(String) } &&
               NAME.match?(record["name"]) && COMPONENT.match?(record["version"]) && SHA256.match?(record["sha256"]) &&
               %w[formula cask].include?(record["kind"]) && record.key?("source_path") && record.key?("metadata") &&
               (record["source_path"].nil? || record["source_path"].is_a?(String)) &&
               (record["kind"] == "formula" ? record["metadata"].nil? : record["metadata"].is_a?(String) && COMPONENT.match?(record["metadata"])) &&
               record["id"] == [record["kind"], record["name"], record["version"], record["metadata"]].compact.join("/") &&
               record["bytes"].bytesize <= 8 * 1024 * 1024 && Digest::SHA256.hexdigest(record["bytes"]) == record["sha256"] &&
               [CANONICAL, LEGACY].include?(record["tap"])
          raise Error, "malformed receipt ownership inventory"
        end
        contents = JSON.parse(record["bytes"])
        unless contents.is_a?(Hash) && contents["source"].is_a?(Hash) && !contents.key?("tabfile") &&
               contents["source"]["tap"] == record["tap"] && contents["source"]["path"] == record["source_path"]
          raise Error, "receipt source fields disagree with inventory: #{record['id']}"
        end
        receipt_ids << record["id"]
      end
      raise Error, "duplicate receipt ownership inventory" unless receipt_ids.uniq == receipt_ids
      value
    rescue KeyError, TypeError, JSON::ParserError => e
      raise Error, "malformed helper inventory: #{e.message}"
    end

    def absolute_path?(path)
      path.is_a?(String) && path.start_with?("/") && !path.match?(/[\0\r\n]/) && File.expand_path(path) == path
    end

    def validate_snapshot(state)
      unless state.is_a?(Hash) && state["versions"].is_a?(Array) && state["versions"].all? { |v| v.is_a?(String) && COMPONENT.match?(v) } &&
             state["versions"].uniq == state["versions"] && state["receipts"].is_a?(Hash) &&
             state["receipts"].keys.sort == state["versions"].sort &&
             state["receipts"].values.all? { |sha| sha.is_a?(String) && SHA256.match?(sha) } &&
             %w[links opt_links].all? { |key| state[key].is_a?(Hash) && state[key].all? { |path, target| absolute_path?(path) && absolute_path?(target) } } &&
             state["link_state"].is_a?(Hash) && state["link_state"].all? { |path, target| absolute_path?(path) && (target.nil? || absolute_path?(target)) } &&
             state["links"].keys.sort == state["link_state"].reject { |_, target| target.nil? }.keys.sort &&
             %w[linked opt].all? { |key| state[key].nil? || state["versions"].include?(state[key]) } &&
             (!state["linked"] || state["linked"] == state["opt"]) &&
             state["fingerprint"] == Digest::SHA256.hexdigest(JSON.generate(state.reject { |key, _| key == "fingerprint" }))
        raise Error, "invalid keg snapshot; exact keg selection unavailable"
      end
    end

    def metadata(item, inv)
      target = item["package"]
      unless inv["taps"].fetch(CANONICAL)["installed"]
        target = File.join(@root, "Formula", "#{item['name']}.rb")
        raise Error, "canonical tap absent and bundled formula unavailable: #{target}" unless File.file?(target)
      end
      response = @backend.json("info", "--json=v2", "--formula", target)
      records = response["formulae"] if response.is_a?(Hash)
      info = records.first if records.is_a?(Array) && records.size == 1
      unless info.is_a?(Hash) && info["name"] == item["name"] && info["installed"].is_a?(Array) &&
             info["installed"].all? { |keg| keg.is_a?(Hash) && keg["version"].is_a?(String) && COMPONENT.match?(keg["version"]) } &&
             (info["linked_keg"].nil? || info["linked_keg"].is_a?(String)) && info["versions"].is_a?(Hash) &&
             info["versions"]["head"].is_a?(String) && !info["versions"]["head"].empty? &&
             (info["tap"].nil? || info["tap"].is_a?(String)) && (info["urls"].nil? || info["urls"].is_a?(Hash))
        raise Error, "#{item['package']}: malformed formula metadata or HEAD unavailable"
      end
      versions = info["installed"].map { |keg| keg["version"] }
      linked = info["linked_keg"]
      linked = nil if linked == ""
      state = inv["kegs"].fetch(item["name"])
      if info["tap"] && !info["tap"].empty? && info["tap"].downcase != CANONICAL
        raise Error, "#{item['name']}: formula metadata selected a different tap owner"
      end
      owners = state["receipts"].to_h do |version, sha|
        receipt = inv["receipts"].find { |r| r["id"] == "formula/#{item['name']}/#{version}" }
        unless receipt && receipt["sha256"] == sha
          raise Error, "#{item['name']}/#{version}: actual receipt is not owned by the canonical or approved legacy tap"
        end
        [version, receipt["tap"]]
      end
      canonical_versions = owners.select { |_version, tap| tap == CANONICAL }.keys
      omitted = state["versions"] - versions
      # Canonical Formulary may hide installed legacy-owned kegs until Tab repair.
      # Only omissions justified by actual, digest-verified legacy receipts qualify.
      unless versions.uniq == versions && (versions - state["versions"]).empty? &&
             (canonical_versions - versions).empty? && omitted.all? { |version| owners[version] == LEGACY } &&
             (linked == state["linked"] || (linked.nil? && owners[state["linked"]] == LEGACY)) &&
             (linked.nil? || versions.include?(linked))
        raise Error, "#{item['name']}: formula metadata and filesystem kegs/linked version disagree (only verified legacy-owned omissions are allowed)"
      end
      @formula_metadata ||= {}
      @formula_metadata[item["name"]] = { "head" => info["versions"]["head"],
                                          "head_source" => info.dig("urls", "head"),
                                          "dependencies" => info["dependencies"],
                                          "build_dependencies" => info["build_dependencies"],
                                          "requirements" => info["requirements"] }
      state
    rescue KeyError, TypeError => e
      raise Error, "#{item['package']}: malformed formula metadata: #{e.message}"
    end

    def installed(kind)
      output = @backend.execute(["list", "--#{kind}", "-1"])
      output.lines.map(&:strip).reject(&:empty?).map do |name|
        raise Error, "malformed installed #{kind} query" unless PACKAGE.match?(name)
        File.basename(name)
      end
    end

    def outdated(kind)
      response = @backend.json("outdated", "--#{kind}", "--json=v2")
      records = response[kind == "formula" ? "formulae" : "casks"] if response.is_a?(Hash)
      unless records.is_a?(Array) && records.all? { |record| record.is_a?(Hash) && (record["name"] || record["token"]).is_a?(String) }
        raise Error, "malformed outdated #{kind} query"
      end
      records.map { |record| File.basename(record["name"] || record["token"]) }
    end

    def canonical_cask?(item)
      item["kind"] == "cask" && item["package"].downcase == "#{CANONICAL}/#{item['name']}"
    end

    def cask_records(item, inv)
      inv.fetch("receipts").select { |record| record["kind"] == "cask" && record["name"] == item["name"] }.sort_by { |record| record["id"] }
    end

    def cask_receipt_version(record)
      version = JSON.parse(record.fetch("bytes")).fetch("source")["version"]
      unless version.is_a?(String) && COMPONENT.match?(version) && version == record["version"] &&
             (record["metadata"] == "main" || (record["metadata"].start_with?("timestamp-") && COMPONENT.match?(record["metadata"].delete_prefix("timestamp-"))))
        raise Error, "#{record['id']}: unsupported cask receipt version/layout"
      end
      version
    end

    def cask_metadata(item, inv)
      target = item["package"]
      tapped = inv["taps"].fetch(CANONICAL)["installed"]
      unless tapped
        target = File.join(@root, "Casks", "#{item['name']}.rb")
        raise Error, "canonical tap absent and bundled cask unavailable: #{target}" unless File.file?(target)
      end
      response = @backend.json("info", "--json=v2", "--cask", target)
      records = response["casks"] if response.is_a?(Hash)
      info = records.first if records.is_a?(Array) && records.size == 1
      unless info.is_a?(Hash) && info["token"] == item["name"] && info["version"].is_a?(String) && COMPONENT.match?(info["version"]) &&
             info.key?("installed") && (info["installed"].nil? || (info["installed"].is_a?(String) && COMPONENT.match?(info["installed"]))) &&
             [true, false].include?(info["outdated"]) &&
             (info["tap"].is_a?(String) && info["tap"].downcase == CANONICAL || !tapped && info["tap"].nil?) &&
             (info["full_token"].nil? || info["full_token"].to_s.downcase == "#{CANONICAL}/#{item['name']}" || !tapped && info["full_token"] == item["name"])
        raise Error, "#{item['package']}: malformed canonical cask metadata"
      end
      receipts = cask_records(item, inv)
      receipts.each do |record|
        raise Error, "#{record['id']}: cask receipt has a different owner" unless record["tap"] == CANONICAL
        cask_receipt_version(record)
      end
      main = receipts.select { |record| record["metadata"] == "main" }
      unless main.size <= 1 && (main.empty? || cask_receipt_version(main.first) == info["installed"]) &&
             (info["installed"].nil? ? receipts.empty? : receipts.any? { |record| cask_receipt_version(record) == info["installed"] })
        raise Error, "#{item['name']}: installed cask metadata and receipt versions disagree"
      end
      info.slice("token", "version", "installed", "outdated", "url", "sha256", "depends_on", "artifacts").merge("tap" => CANONICAL)
    rescue KeyError, TypeError, JSON::ParserError => e
      raise Error, "#{item['package']}: malformed cask metadata/receipts: #{e.message}"
    end

    def cask_transition(op, inv, metadata)
      package = op.fetch("package")
      unless canonical_cask?(package) && !package["head"] && %w[install upgrade].include?(package["action"]) && op["command_status"] == 0 &&
             %w[command_succeeded done].include?(op["stage"])
        raise Error, "cask receipt transition lacks an authorized successful stable command"
      end
      approved = package.fetch("cask_metadata")
      target = approved.fetch("version")
      unless metadata["installed"] == target && metadata["outdated"] == false &&
             metadata.reject { |key, _| %w[installed outdated].include?(key) } == approved.reject { |key, _| %w[installed outdated].include?(key) }
        raise Error, "#{package['name']}: cask command did not install the approved stable target/recipe"
      end
      before = cask_records(package, op.fetch("pre"))
      after = cask_records(package, inv)
      unless package["action"] == "install" ? approved["installed"].nil? && before.empty? : approved["installed"] && before.any? { |record| cask_receipt_version(record) == approved["installed"] }
        raise Error, "#{package['name']}: cask receipt preimages do not match the authorized install/upgrade"
      end
      main = after.select { |record| record["metadata"] == "main" }
      raise Error, "#{package['name']}: new cask main receipt missing or ambiguous" unless main.size == 1 && cask_receipt_version(main.first) == target
      replaced = before.reject { |record| after.any? { |fresh| fresh["id"] == record["id"] && fresh["sha256"] == record["sha256"] } }
      replaced.each do |record|
        unless package["action"] == "upgrade" && approved["installed"] && record["tap"] == CANONICAL && cask_receipt_version(record) == approved["installed"]
          raise Error, "#{record['id']}: cask command changed a receipt outside the authorized installed version"
        end
      end
      after.each do |record|
        next if record["metadata"] != "main" && before.any? { |old| old["id"] == record["id"] && old["sha256"] == record["sha256"] }
        path = record["source_path"]
        root = inv["taps"].fetch(CANONICAL).fetch("path")
        unless record["tap"] == CANONICAL && cask_receipt_version(record) == target &&
               absolute_path?(path) && path.start_with?("#{root}/") && File.basename(path) == "#{package['name']}.rb"
          raise Error, "#{record['id']}: new cask receipt has an unexpected owner, version, or source path"
        end
      end
      { "name" => package["name"], "package" => package["package"], "from_version" => approved["installed"], "to_version" => target,
        "before" => before, "after" => after, "replaced" => replaced, "metadata" => metadata }
    end

    def receipt_plan(inv)
      legacy = inv["receipts"].select { |record| record["tap"] == LEGACY }
      unless legacy.empty? || inv["capabilities"]["receipt_api"] == true
        raise Error, "legacy receipt reconciliation requires the supported native receipt API"
      end
      legacy.each do |record|
        raise Error, "#{record['id']}: legacy cask mutation unsupported" unless record["kind"] == "formula"
        tap = inv["taps"].fetch(CANONICAL)
        directory = tap["installed"] ? tap.fetch("path") : @root
        candidates = Dir.glob(File.join(directory, "Formula", "**", "#{record['name']}.rb"))
        raise Error, "#{record['id']}: no unique canonical formula for receipt reconciliation" unless candidates.size == 1
        source = JSON.parse(record["bytes"]).fetch("source")
        raise Error, "receipt source ownership disagrees" unless source["tap"] == LEGACY
        next unless source["path"]
        relative = candidates.first.delete_prefix("#{directory}/")
        oldroot = inv["taps"].fetch(LEGACY)["path"]
        unless oldroot && source["path"] == File.join(oldroot, relative)
          raise Error, "#{record['id']}: unsupported legacy receipt source path"
        end
      end
      legacy
    end

    def preflight
      inv = inventory
      legacy = receipt_plan(inv)
      queries = {}
      @scope.reject { |item| item["head"] }.map { |item| item["kind"] }.uniq.each do |kind|
        queries[kind] = [installed(kind), outdated(kind)]
      end
      packages = @scope.map do |item|
        if item["head"]
          state = metadata(item, inv)
          versions, linked = state.values_at("versions", "linked")
          channel = if versions.empty?
                      "missing"
                    elsif linked&.start_with?("HEAD-")
                      "head"
                    elsif linked
                      if versions.any? { |version| version.start_with?("HEAD-") }
                        partial_head!(item, state)
                        raise Error, "#{item['name']}: linked stable with retained HEAD is not safely supported; select the intended keg manually"
                      end
                      "stable"
                    else
                      "unlinked"
                    end
          action = channel == "head" ? (@command == "install" ? "none" : "refresh") : "install"
          if action != "none" && inv["capabilities"]["exact_links"] != true
            raise Error, "#{item['name']}: exact native link restoration required for build compensation is unavailable"
          end
          item.merge("channel" => channel, "action" => action, "before" => state,
                     "formula_metadata" => @formula_metadata.fetch(item["name"]),
                     "repair" => %w[stable unlinked].include?(channel))
        else
          present, stale = queries.fetch(item["kind"])
          if item["kind"] == "formula" && present.include?(item["name"]) != !inv["kegs"].fetch(item["name"])["versions"].empty?
            raise Error, "#{item['name']}: installed query and filesystem disagree"
          end
          if present.include?(item["name"]) && item["package"].downcase.start_with?("#{CANONICAL}/")
            owned = inv["receipts"].select { |record| record["kind"] == item["kind"] && record["name"] == item["name"] }
            raise Error, "#{item['name']}: installed package has unknown tap receipt ownership" if owned.empty?
            if item["kind"] == "formula"
              inv["kegs"].fetch(item["name"]).fetch("receipts").each do |version, sha|
                raise Error, "#{item['name']}/#{version}: foreign retained receipt owner" unless owned.any? { |r| r["version"] == version && r["sha256"] == sha }
              end
            end
          end
          action = !present.include?(item["name"]) ? "install" : (@command != "install" && stale.include?(item["name"]) ? "upgrade" : "none")
          planned = item.merge("action" => action, "repair" => false, "channel" => present.include?(item["name"]) ? "installed" : "missing",
                               "before" => item["kind"] == "formula" ? inv["kegs"].fetch(item["name"]) : nil)
          if canonical_cask?(item)
            info = cask_metadata(item, inv)
            unless present.include?(item["name"]) == !info["installed"].nil? && stale.include?(item["name"]) == info["outdated"]
              raise Error, "#{item['name']}: cask installed/outdated queries disagree with metadata"
            end
            planned["cask_metadata"] = info
          end
          planned
        end
      end
      { "inventory" => inv, "legacy" => legacy, "packages" => packages }
    end

    def partial_head!(item, state)
      return unless @resume_evidence
      op = @resume_evidence.fetch("operations").reverse.find { |entry| entry["type"] == "package" && entry["name"] == item["name"] }
      return unless op
      unless op["stage"] == "rolled_back" && op["post"] == state
        raise Error, "#{item['name']}: retained HEAD is not a verified successful build or exact recorded rollback postimage; no automatic install replay or activation. Evidence: #{@journal.path}"
      end
      retained!(op.fetch("before"), state)
      return unless same_links?(op["before"], state)
      added = state["versions"] - op["before"]["versions"]
      return if added.empty? || !added.all? { |version| version.start_with?("HEAD-") }
      raise Error, "#{item['name']}: journal verifies original stable links restored, but failed build retained #{added.join(', ')} without successful-build proof. Automatic install --HEAD retry or activation would be unsafe and is blocked; no keg was removed. Evidence: #{@journal.path}"
    end

    def say(message)
      @output.puts(message)
    end

    def sources
      say "Source selections remain unchanged; no dispatchers/configuration, notes, or applications will be modified or restarted."
      path = File.join(ENV["XDG_STATE_HOME"] || File.join(Dir.home, ".local/state"), "arcana", "sources.json")
      return unless File.file?(path) && !File.symlink?(path) && File.size(path) <= 256 * 1024
      bytes = File.open(path, File::RDONLY | File::NOFOLLOW) { |io| io.read(256 * 1024 + 1) }
      raise Error, "oversized source state" if bytes.bytesize > 256 * 1024
      state = JSON.parse(bytes)
      unless state.is_a?(Hash) && state.keys.sort == %w[apps version] && state["version"] == 1 && state["apps"].is_a?(Hash)
        raise Error, "invalid source state"
      end
      state["apps"].each do |name, app|
        unless NAME.match?(name) && name != "arcana" && app.is_a?(Hash) &&
               app.keys.sort == %w[commands companions environment launchers runtime source] && %w[dev brew].include?(app["source"]) &&
               app["runtime"].is_a?(String) && app["runtime"].start_with?("/") &&
               %w[commands companions launchers environment].all? { |key| app[key].is_a?(Hash) && app[key].all? { |k, v| k.is_a?(String) && v.is_a?(String) && v.start_with?("/") && !v.include?("\0") } } &&
               !app["commands"].empty? && app["commands"].keys.sort == app["launchers"].keys.sort
          raise Error, "invalid source registration"
        end
      end
      names = state.fetch("apps").select { |_name, app| app["source"] == "dev" }.keys.sort
      say "Dev-selected payloads (unchanged): #{names.empty? ? '(none)' : names.join(', ')}"
    rescue StandardError => e
      say "Source selections not inspected: #{e.message.gsub(/[\r\n]/, ' ')[0, 300]} (left untouched)."
    end

    def material(plan)
      { "scope" => @scope, "legacy" => plan["legacy"].map { |r| [r["id"], r["sha256"]] },
        "canonical" => plan["inventory"]["taps"][CANONICAL]["installed"],
        "retire" => plan["inventory"]["taps"][LEGACY]["installed"],
        "identity" => identity_material(plan),
        "packages" => plan["packages"].map do |package|
          state = package["before"] || {}
          ownership = plan["inventory"]["receipts"].select { |record| record["kind"] == package["kind"] && record["name"] == package["name"] }
          package.reject { |key, _| key == "before" }.merge(
            state.slice("versions", "linked", "opt", "receipts", "links", "link_state", "opt_links"),
            "ownership" => ownership.map { |record| [record["id"], record["tap"], record["sha256"]] }.sort_by(&:first)
          )
        end }
    end

    def identity_material(plan)
      taps = plan.fetch("inventory").fetch("taps")
      { "add_canonical" => !taps.fetch(CANONICAL)["installed"], "retire_legacy" => taps.fetch(LEGACY)["installed"],
        "legacy_receipts" => plan.fetch("legacy").map { |record| [record["id"], record["sha256"]] }.sort_by(&:first),
        "taps" => [CANONICAL, LEGACY].to_h do |name|
          tap = taps.fetch(name)
          [name, tap["installed"] ? tap.slice("installed", "path", "remote", "head", "clean", "fingerprint") : tap.slice("installed", "path")]
        end }
    end

    def expected_identity(journal)
      expected = JSON.parse(JSON.generate(journal.fetch("approved_plan").fetch("identity")))
      journal.fetch("operations").drop(journal.fetch("identity_operation_count")).each do |op|
        next unless op["stage"] == "done"
        case op["type"]
        when "reconcile"
          expected["legacy_receipts"].delete([op["name"], op["record"]["sha256"]])
        when "tap", "untap", "update"
          post = op.fetch("post")
          [CANONICAL, LEGACY].each do |name|
            tap = post.fetch("taps").fetch(name)
            next if op["type"] == "update" && tap["installed"] != expected["taps"][name]["installed"]
            next if op["type"] == "tap" && name != CANONICAL || op["type"] == "untap" && name != LEGACY
            expected["taps"][name] = tap["installed"] ? tap.slice("installed", "path", "remote", "head", "clean", "fingerprint") : tap.slice("installed", "path")
          end
          expected["add_canonical"] = false if op["type"] == "tap"
          expected["retire_legacy"] = false if op["type"] == "untap"
        end
      end
      expected
    end

    def guard_identity!(plan)
      return if expected_identity(@journal.data) == identity_material(plan)
      @journal.data["pending_approval"] = material(plan)
      persist
      raise Error, "remaining identity plan/trusted tap state changed; stopped before mutation. Use --resume for fresh approval; evidence: #{@journal.path}"
    end

    def reapproved_identity?(op, inv, receipt: nil, tap: nil)
      approval = @journal&.data&.fetch("identity_approval", nil)
      index = @journal&.data&.fetch("operations", [])&.index(op)
      return false unless approval && index && index < approval["operation_count"]
      if receipt
        authorized = approval["plan"]["legacy_receipts"].include?([receipt["id"], receipt["sha256"]]) && receipt["tap"] == LEGACY
        successors = @journal.data["operations"].drop(approval["operation_count"])
        authorized || successors.any? { |later| later["type"] == "reconcile" && later["stage"] == "done" && later["name"] == receipt["id"] && later["post"] == receipt }
      else
        return false unless [CANONICAL, LEGACY].include?(tap)
        current = inv.fetch("taps").fetch(tap)
        current = current["installed"] ? current.slice("installed", "path", "remote", "head", "clean", "fingerprint") : current.slice("installed", "path")
        return true if current == approval["plan"]["taps"][tap]
        @journal.data["operations"].drop(approval["operation_count"]).any? do |later|
          next false unless later["stage"] == "done" && (tap == CANONICAL && later["type"] == "tap" || tap == LEGACY && later["type"] == "untap")
          post = later["post"]["taps"][tap]
          observed = post["installed"] ? post.slice("installed", "path", "remote", "head", "clean", "fingerprint") : post.slice("installed", "path")
          observed == current
        end
      end
    end

    def accept_plan!(plan, approved: false)
      @journal.data["approved_plan"] = material(plan)
      @journal.data["identity_operation_count"] = @journal.data["operations"].size
      if approved
        @journal.data["identity_approval"] = { "plan" => identity_material(plan), "operation_count" => @journal.data["operations"].size }
      end
      @journal.data.delete("pending_approval")
      @journal.data.delete("previewed_remaining")
      persist
    end

    def guard_remaining!(plan, current: nil)
      journal = @journal.data
      guard_identity!(plan)
      journal.fetch("operations").select { |op| op["stage"] == "done" }.each { |op| verify_completed(op, plan["inventory"]) }
      normalized = plan
      if current
        package = current.fetch("package")
        if package["kind"] == "formula"
          expected = current["execution_pre"] || current["unlinked"] || current["before"]
          unless plan["inventory"]["kegs"][current["name"]] == expected
            @journal.data["pending_approval"] = material(plan)
            persist
            raise Error, "#{current['name']}: in-flight keg postimage changed; no further package mutation; evidence: #{@journal.path}"
          end
        end
        # Only the observed current migration's own channel/link transition is
        # expected. Its recipe metadata and all other targets stay comparable.
        packages = plan["packages"].map do |observed|
          next observed unless observed["name"] == current["name"]
          observed.merge(package.slice("channel", "action", "repair", "before"))
        end
        normalized = plan.merge("packages" => packages)
      end
      observed = remaining_plan(normalized, journal)
      expected = journal["previewed_remaining"] || journal.fetch("approved_plan").fetch("packages")
      unless expected.is_a?(Array) && expected.all? { |package| package.is_a?(Hash) && package["ownership"].is_a?(Array) }
        raise Error, "journal lacks current remaining-plan ownership proof; automatic continuation refused; evidence: #{@journal.path}"
      end
      expected = JSON.parse(JSON.generate(expected))
      # Receipt reconciliation is the one approved pre-build ownership change.
      journal["operations"].drop(journal.fetch("identity_operation_count")).select { |op| op["type"] == "reconcile" && op["stage"] == "done" }.each do |op|
        expected.each do |package|
          next unless package["kind"] == op["record"]["kind"] && package["name"] == op["record"]["name"]
          package["receipts"][op["record"]["version"]] = op["post"]["sha256"] if package["receipts"]
          package["ownership"].map! { |row| row.first == op["name"] ? [op["name"], op["post"]["tap"], op["post"]["sha256"]] : row }
        end
      end
      finished = journal["operations"].select { |op| op["type"] == "package" && op["stage"] == "done" }.map { |op| op["name"] }
      expected.reject! { |package| finished.include?(package["name"]) }
      unless expected == observed
        journal["pending_approval"] = material(plan)
        persist
        raise Error, "remaining package/dependency plan changed; stopped before another package mutation. Use --resume for fresh approval; evidence: #{@journal.path}"
      end
      observed
    end

    def display(plan)
      say "Arcana #{@command} plan (global read-only preflight passed):"
      say "  1. Identity: #{plan['inventory']['taps'][CANONICAL]['installed'] ? 'retain canonical tap' : "brew tap #{CANONICAL}"}; reconcile #{plan['legacy'].size} legacy receipts; #{plan['inventory']['taps'][LEGACY]['installed'] ? 'retire clean legacy tap after ownership verification' : 'no legacy tap retirement'}."
      say "  2. #{@command == 'install' ? 'No brew update.' : 'Explicit brew update, then global re-preflight and changed-plan approval.'}"
      say "  3. Read-only dependency previews for all builds, then manager first; #{@command == 'self-update' ? 'verify the manager bundle for the next invocation.' : 'changed manager hands off to verified installed code.'}"
      plan["packages"].each do |package|
        say "  #{package['package']}: #{package['channel']} -> #{package['action']}#{package['head'] ? ' HEAD' : ''}#{package['repair'] ? ' [REPAIR: explicit approval required]' : ''}"
        next unless package["before"]
        say "    Retain versions: #{package['before']['versions'].empty? ? '(none)' : package['before']['versions'].join(', ')}; original linked: #{package['before']['linked'] || '(unlinked)'}."
        say "    Unlink linked stable, install --HEAD (not stable); initially unlinked kegs stay retained, not guessed/relinked." if package["repair"]
      end
      say "  4. Verify linked HEAD and retained original receipt hashes after each build; stop on the first failure."
      say "Downtime: stable prefix links are unavailable during migration builds. Exact observed links are compensated only if current state is verifiable; builds/dependencies and tap updates are not transactional."
      say "No uninstall, reinstall, force, reset, cleanup, manual merges, or automatic app restarts."
      sources
    end

    def approve(plan, changed: false, resumed: false)
      repairs = !plan["legacy"].empty? || plan["inventory"]["taps"][LEGACY]["installed"] || plan["packages"].any? { |p| p["repair"] }
      return true unless repairs || changed
      if @input.tty? && @output.tty?
        say "Approve this FULL plan, including any unlinked/stable -> install --HEAD repairs while retaining old kegs? Type yes:"
        return @input.gets&.strip == "yes"
      end
      raise Error, "material plan changed; inspect and rerun with --resume for fresh approval" if changed && !resumed
      raise Error, "noninteractive repairs require BOTH --repair and --yes" unless option(:repair) && option(:yes)
      true
    end

    def manifest_identity
      raise Error, "manifest unavailable or oversized" unless File.file?(@manifest_path) && File.size(@manifest_path) <= 1024 * 1024
      Digest::SHA256.file(@manifest_path).hexdigest
    end

    def completed(type, name = nil)
      @journal.data["operations"].reverse.find { |op| op["type"] == type && (!name || op["name"] == name) && op["stage"] == "done" }
    end

    def persist
      @journal.save
    end

    def operation(type, name: nil, **fields)
      entry = { "type" => type, "name" => name, "stage" => "intent" }.merge(fields.transform_keys(&:to_s))
      @journal.data["operations"] << entry
      persist
      entry
    end

    def done(op, post)
      op["post"] = post
      op["stage"] = "done"
      persist
    end

    def retained!(before, after)
      unless before.fetch("receipts").all? { |version, sha| after.fetch("receipts")[version] == sha }
        raise Error, "original retained keg missing or receipt hash changed"
      end
    end

    def linked_head!(before, after)
      retained!(before, after)
      raise Error, "installation did not select a linked HEAD keg" unless after["linked"]&.start_with?("HEAD-") && after["opt"] == after["linked"]
    end

    def same_links?(before, after)
      %w[linked opt links opt_links].all? { |key| before[key] == after[key] } &&
        before.fetch("link_state").all? { |path, target| after.fetch("link_state").key?(path) && after["link_state"][path] == target } &&
        (after["link_state"].keys - before["link_state"].keys).all? { |path| after["link_state"][path].nil? }
    end

    def planned_receipt(record, inv)
      value = JSON.parse(record.fetch("bytes"))
      value.fetch("source")["tap"] = CANONICAL
      if value["source"]["path"]
        oldroot = inv["taps"].fetch(LEGACY).fetch("path")
        newroot = inv["taps"].fetch(CANONICAL).fetch("path")
        value["source"]["path"] = value["source"]["path"].sub("#{oldroot}/", "#{newroot}/")
      end
      value
    end

    def identity(plan)
      fresh = preflight
      guard_identity!(fresh)
      inv = fresh["inventory"]
      unless inv["taps"][CANONICAL]["installed"]
        op = operation("tap", pre: inv)
        @backend.mutate("tap", CANONICAL)
        fresh = inventory
        raise Error, "canonical tap installation unverified" unless fresh["taps"][CANONICAL]["installed"]
        done(op, fresh)
      end
      plan["legacy"].each do |record|
        fresh = preflight
        guard_identity!(fresh)
        inv = fresh["inventory"]
        observed = inv["receipts"].find { |r| r["id"] == record["id"] }
        raise Error, "receipt changed before reconciliation: #{record['id']}" unless observed == record
        op = operation("reconcile", name: record["id"], record: record, expected: planned_receipt(record, inv), pre: inv)
        response = @backend.helper("reconcile", record: record)
        fresh = inventory
        receipt = fresh["receipts"].find { |r| r["id"] == record["id"] }
        unless receipt && receipt == response["receipt"] && JSON.parse(receipt["bytes"]) == op["expected"]
          raise Error, "receipt reconciliation unverified: #{record['id']}"
        end
        verify_receipt_preservation(inv, fresh, changed: [record["id"]])
        done(op, receipt)
      end
      fresh = preflight
      guard_identity!(fresh)
      inv = fresh["inventory"]
      if inv["taps"][LEGACY]["installed"]
        raise Error, "legacy tap still owns formula/cask receipts" if inv["receipts"].any? { |r| r["tap"] == LEGACY }
        op = operation("untap", pre: inv)
        @backend.mutate("untap", LEGACY)
        fresh = inventory
        raise Error, "legacy tap retirement unverified" if fresh["taps"][LEGACY]["installed"]
        verify_receipt_preservation(inv, fresh)
        done(op, fresh)
      end
    end

    def verify_receipt_preservation(before, after, changed: [], transitions: [])
      transitions.each do |transition|
        transition.fetch("after").each do |record|
          fresh = after.fetch("receipts").find { |entry| entry["id"] == record["id"] }
          raise Error, "authorized cask postimage changed: #{record['id']}" unless fresh == record
        end
      end
      before.fetch("kegs").each do |name, state|
        state.fetch("receipts").each do |version, sha|
          next if changed.include?("formula/#{name}/#{version}")
          unless after.fetch("kegs").fetch(name).fetch("receipts")[version] == sha
            raise Error, "retained keg/receipt changed: #{name}/#{version}"
          end
        end
      end
      before.fetch("receipts").each do |record|
        next if changed.include?(record["id"])
        next if transitions.any? { |transition| transition.fetch("replaced").any? { |preimage| preimage == record } }
        fresh = after.fetch("receipts").find { |r| r["id"] == record["id"] }
        raise Error, "retained receipt changed: #{record['id']}" unless fresh && fresh["sha256"] == record["sha256"]
      end
    end

    def dependency_checks(plan, current: nil)
      guard_remaining!(plan, current: current)
      plan["packages"].each do |package|
        next if package["action"] == "none" || completed("package", package["name"])
        if package["head"] && package["channel"] == "stable"
          # install --dry-run rejects a linked stable keg before dependency planning.
          @backend.execute(["deps", "--include-build", "--missing", "--HEAD", package["package"]])
        else
          args = package_args(package)
          @backend.execute(args.insert(1, "--dry-run"))
        end
      end
      @journal.data["previewed_remaining"] = guard_remaining!(preflight, current: current)
      persist
    end

    def package_args(package)
      args = if package["head"]
               package["action"] == "refresh" ? ["upgrade", "--fetch-HEAD"] : ["install", "--HEAD"]
             else
               [package["action"], "--#{package['kind']}"]
             end
      args + [package["package"]]
    end

    def bundle(inv, allow_missing: false)
      state = inv["kegs"]["arcana"]
      return nil if allow_missing && state["versions"].empty?
      raise Error, "manager must have an explicit linked keg" unless state["linked"]
      base = File.join(inv["cellar"], "arcana", state["linked"])
      opt = File.join(inv["prefix"], "opt", "arcana")
      raise Error, "manager opt does not resolve to observed keg" unless File.realpath(opt) == base
      files = ["bin/arcana", "share/arcana/tools.yaml", "share/arcana/arcana-update.rb",
               "share/arcana/arcana-brew-helper.rb", "share/arcana/arcana-source.rb", "share/arcana/arcana-dispatch.rb",
               "share/arcana/arcana-watch.rb", "share/arcana/arcana-collect.rb",
               "share/arcana/arcana-collect-state.rb", "share/arcana/arcana-collect-adapters.rb"]
      hashes = files.to_h do |relative|
        path = File.join(opt, relative)
        unless File.file?(path) && File.realpath(path).start_with?("#{base}/") && File.size(path) <= 1024 * 1024
          raise Error, "verified manager bundle incomplete: #{path}"
        end
        [relative, Digest::SHA256.file(path).hexdigest]
      end
      entrypoint = File.join(opt, "bin", "arcana")
      unless File.executable?(entrypoint) && File.read(entrypoint).include?("ArcanaUpdate.run")
        raise Error, "installed manager entrypoint does not dispatch the new updater"
      end
      { "entrypoint" => entrypoint, "keg" => base, "hashes" => hashes }
    end

    def bundle_before(inv)
      bundle(inv, allow_missing: true)
    rescue Error, SystemCallError
      # An old manager may not yet ship the new modules; the replacement must.
      nil
    end

    def compensate(op, cause)
      inv = inventory
      current = inv["kegs"].fetch(op["name"])
      retained!(op["before"], current)
      added = current["versions"] - op["before"]["versions"]
      unless added.size <= 1 && added.all? { |version| version.start_with?("HEAD-") }
        raise Error, "unexpected kegs appeared during build; automatic compensation refused"
      end
      op["failure"] = cause.to_s[0, 2000]
      op["rollback_expected"] = current
      op["stage"] = "rollback_intent"
      persist
      unless same_links?(op["before"], current)
        @backend.helper("restore_links", name: op["name"], before: op["before"], expected: current)
      end
      fresh = inventory["kegs"].fetch(op["name"])
      retained!(op["before"], fresh)
      raise Error, "exact original link restoration unverified" unless same_links?(op["before"], fresh)
      op["stage"] = "rolled_back"
      op["post"] = fresh
      persist
      raise Error, "#{op['name']}: build failed; original link state restored, all observed kegs retained. Run arcana #{@command} --resume to replan. #{cause}"
    rescue Error, SystemCallError => e
      raise Error, "#{e.message}; evidence: #{@journal.path}"
    end

    def install_package(package)
      fresh = preflight
      guard_remaining!(fresh)
      observed = fresh["packages"].find { |item| item["kind"] == package["kind"] && item["name"] == package["name"] }
      unless observed == package
        @journal.data["pending_approval"] = material(fresh)
        persist
        raise Error, "#{package['name']}: package/dependency state changed since the approved plan; stop and use --resume for fresh approval"
      end
      inv = fresh["inventory"]
      op = operation("package", name: package["name"], package: package, pre: inv,
                     before: package["kind"] == "formula" ? inv["kegs"].fetch(package["name"]) : nil,
                     bundle_before: package["name"] == "arcana" ? bundle_before(inv) : nil)
      perform_package(op)
    end

    def perform_package(op)
      attempted = false
      package = op.fetch("package")
      fresh = preflight
      guard_remaining!(fresh, current: op)
      if package["head"]
        current = fresh["inventory"]["kegs"].fetch(op["name"])
        expected = op["execution_pre"] || op["unlinked"] || op["before"]
        raise Error, "#{op['name']}: keg changed before build; no mutation attempted" unless current == expected
        if op["stage"] == "intent" && package["channel"] == "stable"
          raise Error, "#{op['name']}: keg changed before unlink" unless current == op["before"]
          op["stage"] = "unlink_intent"
          persist
          guard_remaining!(preflight, current: op)
          attempted = true
          @backend.mutate("unlink", package["package"])
          current = inventory["kegs"].fetch(op["name"])
          retained!(op["before"], current)
          raise Error, "unlink did not preserve kegs and remove linked record" unless current["linked"].nil?
          op["unlinked"] = current
          op["stage"] = "unlinked"
          persist
        end
        op["execution_pre"] = current
      end
      op["stage"] = "install_intent"
      persist
      guard_remaining!(preflight, current: op)
      attempted = true
      @backend.mutate(*package_args(package))
      op["stage"] = "command_succeeded"
      op["command_status"] = 0
      persist
      fresh = preflight
      verify_package_success!(op, fresh)
      done(op, fresh["inventory"])
      guard_remaining!(fresh)
    rescue Error, SystemCallError, IOError => e
      if attempted && package && package["head"] && %w[unlink_intent unlinked install_intent command_succeeded].include?(op["stage"])
        compensate(op, e.message)
      end
      raise
    end

    def verify_package_success!(op, fresh)
      raise Error, "package has no durable zero-exit command evidence" unless op["stage"] == "command_succeeded" && op["command_status"] == 0
      package = op.fetch("package")
      after = fresh["inventory"]
      if op["name"] != "arcana" && after["kegs"]["arcana"] != op["pre"]["kegs"]["arcana"]
        raise Error, "manager changed outside its recorded self-stage; stop and resume using #{File.join(after['prefix'], 'opt/arcana/bin/arcana')}"
      end
      if package["head"]
        linked_head!(op["before"], after["kegs"].fetch(op["name"]))
      else
        observed = fresh["packages"].find { |p| p["kind"] == package["kind"] && p["name"] == package["name"] }
        raise Error, "#{package['package']}: install/upgrade verification failed" unless observed && observed["channel"] == "installed" && observed["action"] == "none"
      end
      transitions = []
      if canonical_cask?(package)
        observed = fresh["packages"].find { |item| item["kind"] == "cask" && item["name"] == package["name"] }
        op["cask_transition"] = cask_transition(op, after, observed.fetch("cask_metadata"))
        transitions << op["cask_transition"]
      end
      verify_receipt_preservation(op["pre"], after, transitions: transitions)
      if op["name"] == "arcana"
        op["bundle_after"] = bundle(after)
      end
    end

    def verify_completed(op, inv)
      case op["type"]
      when "tap"
        raise Error, "completed canonical tap is missing" unless inv["taps"][CANONICAL]["installed"] || reapproved_identity?(op, inv, tap: CANONICAL)
      when "untap"
        raise Error, "retired legacy tap reappeared" if inv["taps"][LEGACY]["installed"] && !reapproved_identity?(op, inv, tap: LEGACY)
      when "reconcile"
        record = inv["receipts"].find { |r| r["id"] == op["name"] }
        raise Error, "reconciled receipt changed: #{op['name']}" unless record && (record["sha256"] == op.fetch("post")["sha256"] || reapproved_identity?(op, inv, receipt: record))
      when "update"
        op.fetch("post").fetch("taps").each do |name, tap|
          next unless tap["installed"]
          raise Error, "tap changed after recorded brew update: #{name}" unless inv["taps"].dig(name, "head") == tap["head"] || reapproved_identity?(op, inv, tap: name)
        end
      when "package"
        raise Error, "completed package lacks durable zero-exit command evidence" unless op["command_status"] == 0
        package = op.fetch("package")
        if package["head"]
          current = inv["kegs"].fetch(op["name"])
          linked_head!(op.fetch("before"), current)
          unless current == op.fetch("post").fetch("kegs").fetch(op["name"])
            raise Error, "completed package state changed: #{op['name']}"
          end
        elsif package["kind"] == "formula"
          raise Error, "completed formula state changed" unless inv["kegs"][op["name"]] == op.fetch("post")["kegs"][op["name"]]
        elsif canonical_cask?(package)
          transition = op.fetch("cask_transition")
          metadata = cask_metadata(package, inv)
          unless metadata["installed"] == transition["to_version"] && cask_records(package, inv) == transition["after"] &&
                 cask_records(package, op.fetch("post")) == transition["after"] &&
                 cask_transition(op, inv, transition.fetch("metadata")) == transition
            raise Error, "completed canonical cask receipt/version postimage changed: #{op['name']}"
          end
          verify_receipt_preservation(op["pre"], op["post"], transitions: [transition])
        else
          raise Error, "completed cask no longer installed" unless installed("cask").include?(op["name"])
        end
      else
        raise Error, "unknown journal operation"
      end
    end

    def recover
      @journal.data["operations"].each_with_index do |op, index|
        inv = inventory
        if op["stage"] == "done"
          verify_completed(op, inv)
          next
        end
        if op["stage"] == "rolled_back"
          current = inv["kegs"].fetch(op["name"])
          retained!(op.fetch("before"), current)
          # A later recorded retry has its own pre/postconditions to validate.
          retried = @journal.data["operations"].drop(index + 1).any? { |later| later["type"] == "package" && later["name"] == op["name"] }
          unless retried
            raise Error, "rolled-back keg state changed; fresh manual inspection required" unless current == op["post"] && same_links?(op["before"], current)
          end
          next
        end
        case op["type"]
        when "tap"
          if inv["taps"][CANONICAL]["installed"]
            done(op, inv)
          elsif inv == op["pre"]
            @backend.mutate("tap", CANONICAL)
            fresh = inventory
            raise Error, "canonical tap not installed" unless fresh["taps"][CANONICAL]["installed"]
            done(op, fresh)
          else
            raise Error, "interrupted tap has unknown state"
          end
        when "untap"
          if !inv["taps"][LEGACY]["installed"]
            verify_receipt_preservation(op["pre"], inv)
            done(op, inv)
          elsif inv == op["pre"] && inv["receipts"].none? { |r| r["tap"] == LEGACY }
            @backend.mutate("untap", LEGACY)
            fresh = inventory
            raise Error, "legacy tap still installed" if fresh["taps"][LEGACY]["installed"]
            done(op, fresh)
          else
            raise Error, "interrupted tap retirement has unknown state"
          end
        when "reconcile"
          record = inv["receipts"].find { |r| r["id"] == op["name"] }
          if record && JSON.parse(record["bytes"]) == op["expected"]
            done(op, record)
          elsif record == op["record"]
            result = @backend.helper("reconcile", record: op["record"])
            fresh = inventory["receipts"].find { |r| r["id"] == op["name"] }
            raise Error, "resumed receipt reconciliation unverified" unless fresh == result["receipt"] && JSON.parse(fresh["bytes"]) == op["expected"]
            done(op, fresh)
          else
            raise Error, "interrupted receipt reconciliation has unknown state"
          end
        when "update"
          # Fetch/update can change refs without changing the checked-out tree.
          raise Error, "interrupted brew update cannot be safely replayed automatically"
        when "package"
          recover_package(op, inv)
        else
          raise Error, "unrecognized interrupted operation"
        end
      end
    rescue Error => e
      raise Error, "#{e.message}; evidence: #{@journal.path}"
    end

    def recover_package(op, inv)
      package = op.fetch("package")
      if op["stage"] == "command_succeeded"
        begin
          fresh = preflight
          verify_package_success!(op, fresh)
          done(op, fresh["inventory"])
        rescue Error, SystemCallError, IOError => e
          compensate(op, e.message) if package["head"] && op["stage"] == "command_succeeded"
          raise
        end
        guard_remaining!(fresh)
        return
      end
      unless package["head"]
        raise Error, "interrupted stable/cask operation requires manual inspection; never replayed blindly"
      end
      current = inv["kegs"].fetch(op["name"])
      retained!(op.fetch("before"), current)
      if op["stage"] == "rollback_intent"
        if same_links?(op["before"], current)
          op["stage"], op["post"] = "rolled_back", current
          persist
          return
        end
        raise Error, "interrupted rollback current state changed" unless current == op["rollback_expected"]
        compensate(op, op["failure"] || "interrupted build")
      end
      if op["stage"] == "install_intent" && current != op["execution_pre"]
        compensate(op, "interrupted install has changed keg/link state but no durable successful command evidence; it cannot be reported complete or replayed")
      end
      # An unchanged HEAD refresh cannot prove whether its fetch/build completed.
      if op["stage"] == "install_intent" && package["action"] == "refresh"
        raise Error, "interrupted HEAD refresh is uncertain; not replaying a possibly completed build"
      end
      if op["stage"] == "unlink_intent"
        if current == op["before"]
          op["stage"] = "intent"
        elsif current["linked"].nil? && current["versions"] == op["before"]["versions"] &&
              current["receipts"] == op["before"]["receipts"] && current["opt"] == op["before"]["opt"] && current["links"].empty? &&
              current["link_state"].values.all?(&:nil?) && (op["before"]["link_state"].keys - current["link_state"].keys).empty? &&
              current["opt_links"] == op["before"]["opt_links"].reject { |path, _| path.start_with?(File.join(op["pre"]["prefix"], "var/homebrew/linked") + "/") }
          op["stage"], op["unlinked"] = "unlinked", current
        else
          raise Error, "interrupted unlink has unknown state"
        end
        persist
      end
      expected = op["execution_pre"] || op["unlinked"] || op["before"]
      if current == expected
        metadata(package, inv)
        unless @formula_metadata.fetch(op["name"]) == package["formula_metadata"]
          raise Error, "in-flight formula/dependency metadata changed; automatic replay refused"
        end
        dependency_checks(preflight, current: op)
        perform_package(op)
      else
        raise Error, "interrupted installation has unknown state; no automatic replay or link guesses"
      end
    end

    def resume_args
      args = [@command, "--resume"]
      args << "--include-optional" if option(:include_optional)
      args << "--no-casks" unless option(:include_casks)
      args << "--repair" if option(:repair)
      args << "--yes" if option(:yes)
      args
    end

    def remaining_plan(plan, journal)
      names = journal.fetch("operations").select { |op| op["type"] == "package" && op["stage"] == "done" }.map { |op| op["name"] }
      material(plan).fetch("packages").reject { |package| names.include?(package["name"]) }
    end

    def verify_running_bundle!(current_bundle)
      unless File.realpath(@program) == File.realpath(current_bundle["entrypoint"]) &&
             File.realpath(@manifest_path) == File.join(current_bundle["keg"], "share/arcana/tools.yaml") &&
             File.realpath(__FILE__) == File.join(current_bundle["keg"], "share/arcana/arcana-update.rb")
        raise Error, "resume must use verified installed manager and its bundled manifest (unset ARCANA_TOOLS_YAML): #{current_bundle['entrypoint']} #{resume_args.join(' ')}"
      end
    end

    def validate_handoff!(journal, plan)
      record = journal["handoff"]
      if @handoff_token && (!option(:resume) || !record || @handoff_token != journal["token"])
        raise Error, "stale or invalid update handoff token; use an explicit manual --resume without ARCANA_UPDATE_HANDOFF_TOKEN"
      end
      return unless record
      unless record.is_a?(Hash) && record["token"] == journal["token"] && record["command"] == @command &&
             record["prefix"] == plan["inventory"]["prefix"] && record["flags"] == journal["flags"] &&
             record["scope"] == journal["scope"] && record["manifest_sha256"] == journal["manifest_sha256"] &&
             record["operation_count"].is_a?(Integer) && record["operation_count"].positive? && record["operation_count"] <= journal["operations"].size
        raise Error, "invalid journal handoff provenance; evidence: #{@journal.path}"
      end
      captured_identity = identity_material("inventory" => record.fetch("inventory"),
                                            "legacy" => record.fetch("inventory").fetch("receipts").select { |entry| entry["tap"] == LEGACY })
      raise Error, "handoff lacks matching approved identity proof" unless record["identity_plan"] == captured_identity
      @handoff_identity_changed = expected_identity(journal) != identity_material(plan)
      if @handoff_token && (journal["status"] != "handoff" || record["accepted"])
        raise Error, "update handoff token already consumed; use explicit manual --resume without ARCANA_UPDATE_HANDOFF_TOKEN"
      end
      op = journal.fetch("operations").reverse.find { |entry| entry["type"] == "package" && entry["name"] == "arcana" && entry["stage"] == "done" }
      raise Error, "handoff has no verified completed manager operation" unless op && op["bundle_after"] == record["bundle"]
      verify_completed(op, plan["inventory"])
      current_bundle = bundle(plan["inventory"])
      raise Error, "handoff installed bundle changed; evidence: #{@journal.path}" unless current_bundle == record["bundle"]
      verify_running_bundle!(current_bundle)
      @handoff_verified_successes = []
      transitions = journal["operations"].drop(record["operation_count"]).filter_map do |entry|
        next unless entry["type"] == "package" && %w[done command_succeeded].include?(entry["stage"])
        if entry["stage"] == "done"
          verify_completed(entry, plan["inventory"])
          entry.fetch("cask_transition") if canonical_cask?(entry["package"])
        else
          observed = JSON.parse(JSON.generate(entry))
          verify_package_success!(observed, plan)
          @handoff_verified_successes << entry["name"]
          observed["cask_transition"] if canonical_cask?(entry["package"])
        end
      end
      verify_receipt_preservation(record.fetch("inventory"), plan["inventory"], transitions: transitions)
      subsequent = journal["operations"].drop(record["operation_count"]).select { |entry| entry["type"] == "package" }.map { |entry| entry["name"] }
      record.fetch("inventory").fetch("kegs").each do |name, state|
        next if subsequent.include?(name)
        unless plan["inventory"]["kegs"][name] == state
          raise Error, "handoff keg postimage changed: #{name}; evidence: #{@journal.path}"
        end
      end
      @automatic_handoff = !@handoff_token.nil?
    rescue KeyError, TypeError => e
      raise Error, "malformed handoff provenance: #{e.message}; evidence: #{@journal.path}"
    end

    def self_handoff!
      op = completed("package", "arcana")
      return unless op && op["bundle_after"] != op["bundle_before"]
      current_bundle = bundle(inventory)
      raise Error, "installed manager bundle changed since self-stage" unless current_bundle == op["bundle_after"]
      return if @command == "self-update"
      if @journal.data["handoff"]
        raise Error, "recorded handoff bundle changed" unless @journal.data["handoff"]["bundle"] == current_bundle
        verify_running_bundle!(current_bundle)
        return
      end
      plan = preflight
      guard_remaining!(plan)
      @journal.data["handoff"] = { "bundle" => current_bundle, "token" => @journal.data["token"],
                                  "command" => @command, "prefix" => plan["inventory"]["prefix"],
                                  "scope" => @scope, "flags" => @journal.data["flags"],
                                   "manifest_sha256" => @journal.data["manifest_sha256"],
                                   "remaining_plan" => remaining_plan(plan, @journal.data), "inventory" => plan["inventory"],
                                   "identity_plan" => identity_material(plan),
                                  "operation_count" => @journal.data["operations"].size }
      @journal.data["status"] = "handoff"
      persist
      token = @journal.data["token"]
      @journal.close
      # Re-read the private file after releasing the lock; the new process repeats
      # this check under its own lock before recovering or mutating anything.
      unless @journal.peek == @journal.data && bundle(inventory) == current_bundle
        raise Error, "handoff provenance changed after lock release; stop and inspect #{@journal.path}"
      end
      say "Manager bundle refreshed and verified; continuing with installed code."
      @output.flush
      begin
        @backend.handoff(current_bundle["entrypoint"], resume_args,
                         env: { "ARCANA_TOOLS_YAML" => nil, "ARCANA_UPDATE_HANDOFF_TOKEN" => token })
      rescue SystemCallError, IOError => e
        raise Error, "cannot execute refreshed manager: #{e.message}; journal retained. Unset ARCANA_TOOLS_YAML and ARCANA_UPDATE_HANDOFF_TOKEN, then run #{current_bundle['entrypoint']} #{resume_args.join(' ')}"
      end
      raise Error, "handoff returned without transferring control; run #{current_bundle['entrypoint']} #{resume_args.join(' ')}"
    end

    def run
      @running_manifest_sha256 = manifest_identity
      initial_inventory = inventory
      @journal = Journal.new(initial_inventory["prefix"])
      existing = @journal.peek
      if existing && existing["status"] != "complete"
        unless existing["prefix"] == initial_inventory["prefix"] && existing["command"] == @command
          raise Error, "unfinished journal belongs to a different workflow; use arcana #{existing['command']} --resume"
        end
        @resume_evidence = existing if option(:resume)
        previous = existing["scope"]
        unless previous.is_a?(Array) && previous.all? { |item| item.is_a?(Hash) && item["name"].is_a?(String) && NAME.match?(item["name"]) }
          raise Error, "invalid journal scope; evidence: #{@journal.path}"
        end
        names = @names | previous.select { |item| item["kind"] == "formula" }.map { |item| item["name"] }
        if @names != names
          @names = names
        end
      end
      if existing && existing["status"] != "complete" && !option(:resume) && !option(:dry_run)
        raise Error, "an unfinished update exists; run arcana #{existing['command']} --resume with the original scope flags"
      end
      if option(:resume) && (!existing || existing["status"] == "complete")
        raise Error, "no unfinished update to resume"
      end
      raise Error, "stale update handoff token without an unfinished journal" if @handoff_token && (!existing || existing["status"] == "complete")
      initial = preflight
      display(initial)
      return 0 if option(:dry_run)
      validate_handoff!(existing, initial) if existing && existing["status"] != "complete"
      unless approve(initial)
        say "Plan declined; no mutations performed."
        return 0
      end
      @journal.open!
      locked_plan = preflight
      unless locked_plan["inventory"] == initial["inventory"] && material(locked_plan) == material(initial)
        raise Error, "global preflight changed while acquiring the workflow lock; rerun#{existing && existing['status'] != 'complete' ? ' with --resume' : ''} for a fresh plan"
      end
      initial = locked_plan
      if existing && existing["status"] != "complete"
        unless @journal.data == existing && existing["prefix"] == initial["inventory"]["prefix"] && existing["command"] == @command
          raise Error, "journal changed or belongs to a different workflow"
        end
        expected_flags = { "include_optional" => option(:include_optional), "include_casks" => option(:include_casks) }
        raise Error, "resume requires original scope flags" unless existing["flags"] == expected_flags
        validate_handoff!(@journal.data, initial)
        rolled_back = existing["operations"].any? { |op| op.is_a?(Hash) && op["stage"] == "rolled_back" }
        handoff_changed = false
        if existing["handoff"]
          finished = existing["operations"].select { |op| op["type"] == "package" && op["stage"] == "done" }.map { |op| op["name"] }
          finished |= @handoff_verified_successes
          approved_remaining = existing["handoff"].fetch("remaining_plan").reject { |package| finished.include?(package["name"]) }
          observed_remaining = remaining_plan(initial, existing).reject { |package| finished.include?(package["name"]) }
          handoff_changed = approved_remaining != observed_remaining || @handoff_identity_changed
        end
        identity_changed = expected_identity(existing) != identity_material(initial)
        if existing["scope"] != @scope || existing["manifest_sha256"] != manifest_identity || existing["pending_approval"] || rolled_back || handoff_changed || identity_changed
          @journal.data["pending_approval"] = material(initial)
          persist
          display(initial)
          unless approve(initial, changed: true, resumed: !@automatic_handoff)
            say "Changed manifest plan declined; no mutations performed."
            return 0
          end
          @journal.data["scope"], @journal.data["manifest_sha256"] = @scope, manifest_identity
          if @journal.data["handoff"]
            @journal.data["handoff"]["scope"] = @scope
            @journal.data["handoff"]["manifest_sha256"] = manifest_identity
            @journal.data["handoff"]["remaining_plan"] = remaining_plan(initial, @journal.data)
          end
          accept_plan!(initial, approved: true)
        end
        if @journal.data["handoff"] && !@journal.data["handoff"]["accepted"]
          @journal.data["handoff"]["accepted"] = true
          @journal.data["status"] = "active"
          persist
        end
        recover
        self_handoff!
      else
        raise Error, "another workflow appeared; rerun with --resume" if @journal.data && @journal.data["status"] != "complete"
        @journal.replace("schema" => 1, "owner" => Process.uid, "token" => SecureRandom.hex(24), "status" => "active",
                         "prefix" => initial["inventory"]["prefix"], "command" => @command,
                         "manifest_sha256" => manifest_identity, "scope" => @scope,
                          "flags" => { "include_optional" => option(:include_optional), "include_casks" => option(:include_casks) },
                          "approved_plan" => material(initial), "identity_operation_count" => 0,
                          "identity_approval" => { "plan" => identity_material(initial), "operation_count" => 0 },
                          "receipt_preimages" => initial["inventory"]["receipts"], "operations" => [])
      end
      plan = preflight
      guard_remaining!(plan)
      before_identity = material(plan).fetch("packages").map { |package| package.reject { |key, _| %w[ownership receipts].include?(key) } }
      identity(plan)
      plan = preflight
      after_identity = material(plan).fetch("packages").map { |package| package.reject { |key, _| %w[ownership receipts].include?(key) } }
      identity_targets_changed = before_identity != after_identity
      if identity_targets_changed
        @journal.data["pending_approval"] = material(plan)
        persist
        display(plan)
        raise Error, "identity setup changed package targets; stopped for fresh --resume approval" unless approve(plan, changed: true)
      else
        guard_remaining!(plan)
      end
      accept_plan!(plan, approved: identity_targets_changed)
      if @command != "install" && !completed("update")
        op = operation("update", pre: plan["inventory"])
        @backend.mutate("update")
        fresh = preflight
        verify_receipt_preservation(plan["inventory"], fresh["inventory"])
        done(op, fresh["inventory"])
        # Explicit update may advance clean approved checkouts. It cannot silently
        # introduce new tap/receipt identity work or change package targets.
        update_changed = material(plan).reject { |key, _| key == "identity" } != material(fresh).reject { |key, _| key == "identity" } ||
                         identity_material(plan).reject { |key, _| key == "taps" } != identity_material(fresh).reject { |key, _| key == "taps" }
        if update_changed
          @journal.data["pending_approval"] = material(fresh)
          persist
          display(fresh)
          unless approve(fresh, changed: true)
            raise Error, "changed plan declined; update stopped before package mutations; use --resume"
          end
        end
        accept_plan!(fresh, approved: update_changed)
        plan = fresh
      end
      dependency_checks(plan)
      plan["packages"].each do |package|
        next if package["action"] == "none" || completed("package", package["name"])
        install_package(package)
        self_handoff! if package["name"] == "arcana"
      end
      @journal.complete!
      say "Manager bundle verified; use the refreshed code on the next invocation." if @command == "self-update"
      say "Arcana #{@command} complete: #{@journal.data['operations'].count { |op| op['stage'] == 'done' }} verified steps. Sources unchanged; no apps restarted."
      0
    rescue KeyError, TypeError, ArgumentError => e
      raise Error, "invalid workflow metadata or journal: #{e.message}#{@journal ? "; evidence: #{@journal.path}" : ''}"
    ensure
      @journal&.close
    end
  end
end
