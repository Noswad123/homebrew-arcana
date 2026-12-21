require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "pathname"
require "rbconfig"
require "shellwords"
require "tmpdir"

module CovenPackagingSandbox
  class InstallPath < Pathname
    def /(other)
      self.class.new(super)
    end

    def install(files)
      FileUtils.mkdir_p(self)
      files.each { |file| FileUtils.mv(file, self) }
    end
  end

  class Formula
    class << self
      attr_accessor :openssl_prefix, :formula_revision

      def desc(*args); end
      def homepage(*args); end
      def url(*args); end
      def head(*args); end
      def version(*args); end
      def license(*args); end
      def revision(value) = self.formula_revision = value
      def test; end

      def dependencies = @dependencies ||= []
      def depends_on(dependency) = dependencies << dependency

      def [](name)
        raise "unexpected dependency #{name}" unless name == "openssl@3"

        Struct.new(:opt_prefix).new(openssl_prefix)
      end
    end

    attr_reader :bin, :libexec, :pkgshare, :commands, :openssl_dir

    def initialize(root, cargo_artifact)
      @prefix = root
      @cargo_artifact = cargo_artifact
      @bin = InstallPath.new(root/"bin")
      @libexec = InstallPath.new(root/"libexec")
      @pkgshare = InstallPath.new(root/"share/coven")
      @commands = []
    end

    def std_cargo_args
      ["--locked", "--path", ".", "--root", @prefix.to_s]
    end

    def system(*args)
      raise "unexpected build command: #{args.inspect}" unless args == ["cargo", "install", *std_cargo_args]

      @commands << args
      @openssl_dir = ENV.fetch("OPENSSL_DIR")
      # Fake Cargo output for packaging checks, not a real native Coven binary.
      FileUtils.mkdir_p(bin)
      FileUtils.cp(@cargo_artifact, bin/"coven", preserve: true)
    end
  end

  formula_path = File.expand_path("../Formula/coven.rb", __dir__)
  module_eval(File.read(formula_path), formula_path, 1)
end

class CovenPackagingTest < Minitest::Test
  def setup
    @original_openssl_dir = ENV["OPENSSL_DIR"]
    @tmp = Dir.mktmpdir("coven packaging ")
    root = Pathname.new(@tmp)/"prefix with spaces ' $;"
    @source = Pathname.new(@tmp)/"source"
    FileUtils.mkdir_p(@source/"bin")
    FileUtils.mkdir_p(@source/"runner")
    (@source/"bin/coven").write("Legacy source launcher fixture, deliberately not installed.\n")
    (@source/"runner/legacy.py").write("Legacy runner fixture, deliberately not installed.\n")
    @cargo_artifact = @source/"fake cargo probe"
    @cargo_artifact.write(<<~RUBY)
      #!#{RbConfig.ruby}
      require "json"
      # Packaging probe only; this is not the native Coven executable.
      keys = %w[PATH COVEN_HOME COVEN_EXAMPLES_DIR COVEN_COMMAND ARCANA_PUBLIC_COVEN]
      STDOUT.write(JSON.generate(argv: ARGV, env: keys.to_h { |key| [key, ENV[key]] },
                                 cwd: Dir.pwd, stdin: STDIN.read(4096)))
      STDERR.write("fake cargo probe stderr\\n")
      exit 37
    RUBY
    @cargo_artifact.chmod(0755)
    @formula = CovenPackagingSandbox::Coven.new(root, @cargo_artifact)
    @openssl_prefix = root/"openssl stable opt"
    CovenPackagingSandbox::Formula.openssl_prefix = @openssl_prefix
    ENV["OPENSSL_DIR"] = "/unrelated inherited openssl"

    %w[interactive-demo custom-example].each do |name|
      example = @source/"examples"/name
      FileUtils.mkdir_p(example)
      (example/"example.json").write("{\"name\":\"#{name}\"}\n")
      (example/"goal.md").write("Packaged #{name} goal\n")
      FileUtils.mkdir_p(example/"assets/nested")
      (example/"assets/nested/payload.bin").binwrite("#{name}\x00asset\n")
    end
    Dir.chdir(@source) { @formula.install }
  end

  def teardown
    ENV["OPENSSL_DIR"] = @original_openssl_dir
    FileUtils.remove_entry(@tmp) if @tmp
  end

  def test_native_build_dependencies_replace_python
    dependencies = CovenPackagingSandbox::Coven.dependencies
    assert_includes dependencies, { "rust" => :build }
    assert_includes dependencies, { "pkgconf" => :build }
    assert_includes dependencies, "openssl@3"
    assert_includes dependencies, "kitsune"
    refute dependencies.any? { |dependency| dependency.to_s.include?("python") }
    assert_equal 2, CovenPackagingSandbox::Coven.formula_revision
  end

  def test_build_uses_standard_locked_cargo_install_and_brew_openssl
    assert_equal [["cargo", "install", "--locked", "--path", ".", "--root", @formula.bin.parent.to_s]],
                 @formula.commands
    assert_equal @openssl_prefix.to_s, @formula.openssl_dir
  end

  def test_installs_cargo_artifact_without_a_wrapper_or_legacy_runner
    binary = @formula.bin/"coven"
    assert_equal @cargo_artifact.binread, binary.binread
    assert_equal @cargo_artifact.stat.mode & 0777, binary.stat.mode & 0777
    refute binary.symlink?
    refute (@formula.libexec/"runner").exist?
    assert (@source/"runner/legacy.py").file?
    assert (@source/"bin/coven").file?
    assert_equal ["coven"], @formula.bin.children.map { |path| path.basename.to_s }
    assert_equal %w[bin share], @formula.bin.parent.children.map { |path| path.basename.to_s }.sort
  end

  def test_examples_are_installed_beside_native_prefix
    %w[interactive-demo custom-example].each do |name|
      example = @formula.pkgshare/"examples"/name
      assert_equal "{\"name\":\"#{name}\"}\n", (example/"example.json").read
      assert_equal "Packaged #{name} goal\n", (example/"goal.md").read
      assert_equal "#{name}\x00asset\n", (example/"assets/nested/payload.bin").binread
    end
  end

  def test_opt_symlink_preserves_probe_arguments_environment_and_stdio
    opt = Pathname.new(@tmp)/"opt with spaces ' $;"/"coven"
    FileUtils.mkdir_p(opt.parent)
    File.symlink(@formula.bin.parent, opt)
    physical_cwd = Pathname.new(@tmp)/"working directory ' $;"
    FileUtils.mkdir_p(physical_cwd)
    cwd = Pathname.new(@tmp)/"working directory alias"
    File.symlink(physical_cwd, cwd)
    args = ["integration", "runtime", "", "space and ' quotes", "$HOME; $(not-a-command)"]
    input = "bounded stdin roundtrip\n"

    [nil, "", "selected source ' $;"].each do |value|
      env = %w[COVEN_HOME COVEN_EXAMPLES_DIR COVEN_COMMAND ARCANA_PUBLIC_COVEN].to_h do |key|
        [key, value]
      end.merge("PATH" => "")
      command = Shellwords.join([(opt/"bin/coven").to_s, *args])
      stdout, stderr, status = Open3.capture3(env, command, stdin_data: input, chdir: cwd.to_s)

      assert_equal({ "argv" => args, "env" => env, "cwd" => cwd.realpath.to_s, "stdin" => input },
                   JSON.parse(stdout))
      assert_equal "fake cargo probe stderr\n", stderr
      assert_equal 37, status.exitstatus
    end
  end

  def test_formula_structurally_pairs_native_help_routes_with_expected_flags
    source = File.read(File.expand_path("../Formula/coven.rb", __dir__))
    assert_includes source, 'assert_match "--state-root", shell_output("#{bin}/coven integration runtime --help")'
    assert_includes source, 'assert_match "--from-kitsune", shell_output("#{bin}/coven agent report-native --help")'
  end
end
