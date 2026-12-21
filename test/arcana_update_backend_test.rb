# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "json"
require "timeout"

class ArcanaUpdateBackendTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  UPDATE = File.join(ROOT, "scripts", "arcana-update.rb")
  HELPER = File.join(ROOT, "scripts", "arcana-brew-helper.rb")
  ENVIRONMENT = %w[HOMEBREW_NO_AUTO_UPDATE HOMEBREW_NO_INSTALL_CLEANUP
                   HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK HOMEBREW_NO_ANALYTICS].freeze

  FAKE = <<~'RUBY'
    require "json"
    $stdout.sync = $stderr.sync = true
    root = ENV.fetch("FIXTURE_ROOT")
    File.write(File.join(root, "pids.json"), JSON.generate("pid" => Process.pid, "group" => Process.getpgrp))
    case ENV.fetch("FAKE_MODE")
    when "stream", "pty"
      puts "native stdout before input"
      warn "native stderr before input"
      print "NATIVE_PROMPT> "
      answer = STDIN.gets
      record = { "argv" => ARGV, "answer" => answer, "tty" => [STDIN.tty?, STDOUT.tty?, STDERR.tty?],
                 "env" => ENV.to_h.select { |key, _| key.start_with?("HOMEBREW_NO_") },
                 "group" => Process.getpgrp, "pid" => Process.pid }
      if ENV["FAKE_MODE"] == "pty"
        bytes = [0].pack("i!")
        STDIN.ioctl(Integer(ENV.fetch("TTY_GET")), bytes)
        record["foreground"] = bytes.unpack1("i!")
      end
      File.write(File.join(root, "native.json"), JSON.generate(record))
      puts "native input received"
    when "failure"
      warn "native build failed visibly"
      exit 17
    when "tree"
      ready, notify = IO.pipe
      child = fork do
        ready.close
        Signal.trap("TERM") do
          File.write(File.join(root, "child-terminated"), Process.pid.to_s)
          exit 0
        end
        notify.write("R")
        notify.close
        sleep 30
        File.write(File.join(root, "child-false-success"), "unexpected")
      end
      notify.close
      abort "child did not start" unless ready.read(1) == "R"
      ready.close
      Signal.trap("TERM") do
        # Only the backend signals the child. Reap it before exiting ourselves.
        reaped = Process.waitpid(child)
        File.write(File.join(root, "child-reaped"), reaped.to_s)
        exit 0
      end
      File.write(File.join(root, "pids.json"), JSON.generate("pid" => Process.pid, "group" => Process.getpgrp, "child" => child))
      puts "TREE_READY"
      sleep 30
      File.write(File.join(root, "package-false-success"), "unexpected")
    when "ignore-term"
      Signal.trap("TERM", "IGNORE")
      puts "IGNORE_TERM_READY"
      sleep 30
    when "stopped"
      Process.kill("STOP", Process.pid)
      File.write(File.join(root, "package-false-success"), "unexpected")
    when "helper", "query"
      request = ENV["FAKE_MODE"] == "helper" ? JSON.parse(STDIN.read) : nil
      warn "private query diagnostics, not native streaming"
      puts JSON.generate("protocol" => 1, "request" => request, "argv" => ARGV,
                         "tty" => [STDIN.tty?, STDOUT.tty?, STDERR.tty?])
    when "malformed"
      STDIN.read
      puts "not JSON"
    when "protocol-error"
      STDIN.read
      puts JSON.generate("protocol" => 1, "error" => "fixture rejected request")
    when "protocol-version"
      STDIN.read
      puts JSON.generate("protocol" => 2)
    when "oversized-stdout", "oversized-stderr"
      STDIN.read
      stream = ENV["FAKE_MODE"].end_with?("stdout") ? STDOUT : STDERR
      stream.write("x" * 4097)
    else
      abort "unexpected fixture mode"
    end
  RUBY

  DRIVER = <<~'RUBY'
    require ENV.fetch("UPDATE_MODULE")
    $stdout.sync = $stderr.sync = true
    Thread.report_on_exception = false
    root = ENV.fetch("FIXTURE_ROOT")
    backend = ArcanaUpdate::Backend.new(brew: ENV.fetch("FAKE_EXECUTABLE"), helper: ENV.fetch("ACTUAL_HELPER"))
    if ENV["SMALL_LIMIT"] == "1"
      ArcanaUpdate.send(:remove_const, :LIMIT)
      ArcanaUpdate.const_set(:LIMIT, 4096)
    end
    foreground = lambda do
      bytes = [0].pack("i!")
      STDIN.ioctl(Integer(ENV.fetch("TTY_GET")), bytes)
      bytes.unpack1("i!")
    end
    result = { "stage" => "running", "group" => Process.getpgrp }
    result["foreground_before"] = foreground.call if ENV["FAKE_MODE"] == "pty"
    interrupter = nil
    begin
      if ENV["DRIVER_MODE"] == "interrupt"
        interrupter = Thread.new do
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
          loop do
            path = File.join(root, "pids.json")
            pids = JSON.parse(File.read(path)) rescue {}
            break if pids["child"]
            raise "fake child did not become ready" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            sleep 0.01
          end
          Process.kill("INT", Process.pid)
        end
      end
      result["return"] = case ENV.fetch("DRIVER_MODE")
      when "helper"
        backend.helper("inventory", names: ["arcana"])
      when "query"
        backend.json("info", "--json=v2", "literal package")
      else
        backend.mutate(*JSON.parse(ENV.fetch("COMMAND_ARGS")),
                       timeout: Float(ENV.fetch("MUTATION_TIMEOUT")), termination_timeout: 0.3)
      end
      result["stage"] = "success"
    rescue Interrupt => error
      result.merge!("stage" => "interrupted", "error" => error.class.name)
    rescue ArcanaUpdate::Error => error
      result.merge!("stage" => "failed", "error" => error.message)
    ensure
      interrupter&.join
      result["parent_env"] = ENV.to_h.select { |key, _| key.start_with?("HOMEBREW_NO_") }
      result["foreground_after"] = foreground.call if ENV["FAKE_MODE"] == "pty"
      path = File.join(root, "pids.json")
      if File.file?(path)
        begin
          result["unreaped_leader"] = Process.waitpid(JSON.parse(File.read(path)).fetch("pid"), Process::WNOHANG)
        rescue Errno::ECHILD
          result["leader_reaped"] = true
        end
      end
      File.write(File.join(root, "result.json"), JSON.generate(result))
    end
    puts "DRIVER_FINISHED"
    exit(result["stage"] == "success" ? 0 : 23)
  RUBY

  def setup
    @dir = Dir.mktmpdir("arcana-backend-", ENV.fetch("TMPDIR"))
    @fake = File.join(@dir, "fake brew;literal")
    @driver = File.join(@dir, "driver.rb")
    File.write(@fake, "#!#{RbConfig.ruby} --disable=gems\n#{FAKE}")
    File.chmod(0o755, @fake)
    File.write(@driver, DRIVER)
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    File.symlink(RbConfig.ruby, File.join(bin, "ruby"))
    @env = { "PATH" => bin, "HOME" => @dir, "TMPDIR" => @dir,
             "XDG_STATE_HOME" => File.join(@dir, "state"), "XDG_CONFIG_HOME" => File.join(@dir, "config"),
             "XDG_CACHE_HOME" => File.join(@dir, "cache"), "FIXTURE_ROOT" => @dir,
             "UPDATE_MODULE" => UPDATE, "ACTUAL_HELPER" => HELPER, "FAKE_EXECUTABLE" => @fake,
             "DRIVER_MODE" => "mutate", "FAKE_MODE" => "stream", "MUTATION_TIMEOUT" => "3",
             "COMMAND_ARGS" => JSON.generate(["install", "--HEAD", "fixture/package"]) }
    ENVIRONMENT.each { |key| @env[key] = "parent-value" }
    @buffers = Hash.new { |hash, io| hash[io] = +"" }
  end

  def teardown
    cleanup_fake
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
  end

  def cleanup_fake
    path = File.join(@dir, "pids.json") if @dir
    return unless path && File.file?(path)
    pids = JSON.parse(File.read(path))
    Process.kill("KILL", -pids.fetch("group")) rescue Errno::ESRCH
  end

  def read_until(io, marker = nil)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 4
    loop do
      return @buffers[io] if marker && @buffers[io].include?(marker)
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert remaining.positive? && IO.select([io], nil, nil, [remaining, 0].max), "timed out reading #{marker.inspect}: #{@buffers[io]}"
      bytes = io.read_nonblock(4096, exception: false)
      next if bytes == :wait_readable
      break if bytes.nil?
      @buffers[io] << bytes
      assert_operator @buffers[io].bytesize, :<=, 64 * 1024, "unbounded driver output"
    end
    flunk "EOF before #{marker.inspect}: #{@buffers[io]}" if marker
    @buffers[io]
  rescue Errno::EIO
    # Linux PTY masters report EIO when the final slave descriptor closes.
    raise if marker && !@buffers[io].include?(marker)
    @buffers[io]
  end

  def with_driver
    Open3.popen3(@env, RbConfig.ruby, "--disable=gems", @driver,
                 chdir: @dir, unsetenv_others: true, pgroup: true) do |input, output, diagnostics, wait|
      begin
        yield input, output, diagnostics
        input.close unless input.closed?
        @stdout = read_until(output)
        @stderr = read_until(diagnostics)
        @status = Timeout.timeout(4) { wait.value }
        @result = JSON.parse(File.read(File.join(@dir, "result.json")))
      ensure
        cleanup_fake
        if wait.alive?
          Process.kill("KILL", -wait.pid) rescue Errno::ESRCH
        end
        Timeout.timeout(2) { wait.value }
      end
    end
  end

  def run_driver
    with_driver { |input, _, _| input.close }
  end

  def assert_failed(message)
    assert_equal 23, @status.exitstatus, "#{@stdout}\n#{@stderr}"
    assert_equal "failed", @result.fetch("stage")
    assert_includes @result.fetch("error"), message
    assert @result.fetch("leader_reaped"), @result.inspect
    refute_path_exists File.join(@dir, "package-false-success")
  end

  def assert_tree_gone
    pids = JSON.parse(File.read(File.join(@dir, "pids.json")))
    assert_equal pids.fetch("pid"), pids.fetch("group")
    assert_equal pids.fetch("child").to_s, File.read(File.join(@dir, "child-terminated"))
    assert_equal pids.fetch("child").to_s, File.read(File.join(@dir, "child-reaped"))
    [pids.fetch("pid"), pids.fetch("child")].each do |pid|
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    end
    assert_raises(Errno::ESRCH) { Process.kill(0, -pids.fetch("group")) }
    refute_path_exists File.join(@dir, "child-false-success")
    refute_path_exists File.join(@dir, "package-false-success")
  end

  def test_mutation_streams_both_outputs_before_reading_non_tty_input_and_scopes_environment
    marker = File.join(@dir, "shell-must-not-run")
    args = ["install", "two words", "", "semi;colon", "$( : > #{marker} )", "'quoted'", "*", "line\nbreak"]
    @env["COMMAND_ARGS"] = JSON.generate(args)
    with_driver do |input, output, diagnostics|
      assert_includes read_until(output, "NATIVE_PROMPT> "), "native stdout before input"
      assert_includes read_until(diagnostics, "native stderr before input"), "native stderr before input"
      refute_path_exists File.join(@dir, "result.json"), "mutate returned before the native prompt completed"
      input.puts "non-tty response"
      input.close
    end
    assert @status.success?, @stderr
    assert_equal "success", @result.fetch("stage")
    assert_nil @result.fetch("return")
    native = JSON.parse(File.read(File.join(@dir, "native.json")))
    assert_equal args, native.fetch("argv")
    assert_equal "non-tty response\n", native.fetch("answer")
    assert_equal [false, false, false], native.fetch("tty")
    ENVIRONMENT.each do |key|
      assert_equal "1", native.fetch("env").fetch(key)
      assert_equal "parent-value", @result.fetch("parent_env").fetch(key)
    end
    assert @result.fetch("leader_reaped")
    refute_path_exists marker
  end

  def test_nonzero_mutation_preserves_native_diagnostics_and_never_returns_success
    @env["FAKE_MODE"] = "failure"
    run_driver
    assert_failed "failed (exit 17)"
    assert_includes @stderr, "native build failed visibly"
  end

  def test_helper_and_query_keep_json_pipes_instead_of_streaming_native_stdio
    %w[helper query].each do |mode|
      @env.merge!("DRIVER_MODE" => mode, "FAKE_MODE" => mode)
      run_driver
      assert @status.success?, @stderr
      reply = @result.fetch("return")
      assert_equal [false, false, false], reply.fetch("tty")
      assert_equal "DRIVER_FINISHED\n", @stdout
      assert_empty @stderr
      if mode == "helper"
        assert_equal ["ruby", "--", HELPER], reply.fetch("argv")
        assert_equal({ "protocol" => 1, "operation" => "inventory", "names" => ["arcana"] }, reply.fetch("request"))
      else
        assert_equal ["info", "--json=v2", "literal package"], reply.fetch("argv")
      end
    end
  end

  def test_helper_rejects_malformed_protocol_and_bounded_stdout_or_stderr
    @env.merge!("DRIVER_MODE" => "helper", "SMALL_LIMIT" => "1")
    { "malformed" => "malformed helper response", "protocol-error" => "invalid helper response",
      "protocol-version" => "invalid helper response", "oversized-stdout" => "Homebrew output exceeds safety limit",
      "oversized-stderr" => "Homebrew output exceeds safety limit", "failure" => "failed: native build failed visibly" }.each do |mode, error|
      @env["FAKE_MODE"] = mode
      run_driver
      assert_failed error
      assert_equal "DRIVER_FINISHED\n", @stdout
      assert_empty @stderr
    end
  end

  def test_timeout_terminates_the_entire_group_and_reaps_parent_and_forked_child
    @env.merge!("FAKE_MODE" => "tree", "MUTATION_TIMEOUT" => "1")
    run_driver
    assert_failed "timed out; inspect the journal"
    assert_includes @stdout, "TREE_READY"
    assert_tree_gone
  end

  def test_timeout_escalates_when_the_command_ignores_term
    @env.merge!("FAKE_MODE" => "ignore-term", "MUTATION_TIMEOUT" => "1")
    run_driver
    assert_failed "timed out; inspect the journal"
    assert_includes @stdout, "IGNORE_TERM_READY"
    pids = JSON.parse(File.read(File.join(@dir, "pids.json")))
    assert_raises(Errno::ESRCH) { Process.kill(0, -pids.fetch("group")) }
  end

  def test_interrupt_cleans_up_group_and_does_not_mark_the_package_successful
    @env.merge!("DRIVER_MODE" => "interrupt", "FAKE_MODE" => "tree")
    run_driver
    assert_equal 23, @status.exitstatus, @stderr
    assert_equal "interrupted", @result.fetch("stage")
    assert_equal "Interrupt", @result.fetch("error")
    assert @result.fetch("leader_reaped")
    assert_tree_gone
  end

  def test_stopped_native_command_is_an_error_and_is_not_left_suspended
    @env["FAKE_MODE"] = "stopped"
    run_driver
    assert_failed "stopped by signal"
    pids = JSON.parse(File.read(File.join(@dir, "pids.json")))
    assert_raises(Errno::ESRCH) { Process.kill(0, -pids.fetch("group")) }
  end

  def test_pty_prompt_owns_controlling_foreground_and_restores_driver_group
    begin
      require "pty"
    rescue LoadError
      skip "PTY standard library unavailable on this OS"
    end
    host = RbConfig::CONFIG.fetch("host_os")
    skip "terminal ioctl unsupported on #{host}" unless host.include?("linux") || host.include?("darwin")
    @env.merge!("FAKE_MODE" => "pty", "TTY_GET" => (host.include?("linux") ? 0x540f : 0x40047477).to_s)
    PTY.spawn(@env, RbConfig.ruby, "--disable=gems", @driver, chdir: @dir, unsetenv_others: true) do |output, input, pid|
      begin
        read_until(output, "NATIVE_PROMPT> ")
        input.puts "native terminal approval"
        @stdout = read_until(output)
        _, @status = Timeout.timeout(4) { Process.waitpid2(pid) }
        @result = JSON.parse(File.read(File.join(@dir, "result.json")))
      ensure
        cleanup_fake
        Process.kill("KILL", -pid) rescue Errno::ESRCH
        begin
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil
        end
      end
    end
    assert @status.success?, @stdout
    native = JSON.parse(File.read(File.join(@dir, "native.json")))
    assert_equal [true, true, true], native.fetch("tty")
    assert_equal "native terminal approval\n", native.fetch("answer")
    assert_equal native.fetch("pid"), native.fetch("group")
    assert_equal native.fetch("group"), native.fetch("foreground")
    refute_equal @result.fetch("group"), native.fetch("group")
    assert_equal @result.fetch("group"), @result.fetch("foreground_before")
    assert_equal @result.fetch("foreground_before"), @result.fetch("foreground_after")
    assert @result.fetch("leader_reaped")
  end
end
