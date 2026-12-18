require "fileutils"
require "minitest/autorun"
require "pathname"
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

    def initialize(root)
      @prefix = root
      @bin = InstallPath.new(root/"bin")
      @libexec = InstallPath.new(root/"libexec")
      @pkgshare = InstallPath.new(root/"share/coven")
      @commands = []
    end

    def std_cargo_args
      ["--locked", "--path", ".", "--root", @prefix.to_s]
    end

    def system(*args)
      @commands << args
      @openssl_dir = ENV.fetch("OPENSSL_DIR")
      # Stand in for Cargo's compiled output; no runner or source launcher exists.
      FileUtils.mkdir_p(bin)
      (bin/"coven").binwrite("\x7fELFnative executable sentinel\x00")
      (bin/"coven").chmod(0755)
    end
  end

  formula_path = File.expand_path("../Formula/coven.rb", __dir__)
  module_eval(File.read(formula_path), formula_path, 1)
end

class CovenPackagingTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("coven packaging ")
    root = Pathname.new(@tmp)/"prefix with spaces ' $;"
    @formula = CovenPackagingSandbox::Coven.new(root)
    @source = Pathname.new(@tmp)/"source"
    @openssl_prefix = root/"openssl stable opt"
    CovenPackagingSandbox::Formula.openssl_prefix = @openssl_prefix
    @original_openssl_dir = ENV["OPENSSL_DIR"]
    ENV["OPENSSL_DIR"] = "/unrelated inherited openssl"

    %w[interactive-demo custom-example].each do |name|
      example = @source/"examples"/name
      FileUtils.mkdir_p(example)
      (example/"example.json").write("{\"name\":\"#{name}\"}\n")
      (example/"goal.md").write("Packaged #{name} goal\n")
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
    assert_equal [["cargo", "install", *@formula.std_cargo_args]], @formula.commands
    assert_equal @openssl_prefix.to_s, @formula.openssl_dir
  end

  def test_installs_cargo_binary_without_a_wrapper_or_legacy_runner
    binary = @formula.bin/"coven"
    assert_equal "\x7fELFnative executable sentinel\x00", binary.binread
    assert_equal 0755, binary.stat.mode & 0777
    refute (@formula.libexec/"runner").exist?
    refute (@source/"runner").exist?
    refute (@source/"bin/coven").exist?
  end

  def test_examples_are_installed_beside_native_prefix
    %w[interactive-demo custom-example].each do |name|
      example = @formula.pkgshare/"examples"/name
      assert_equal "{\"name\":\"#{name}\"}\n", (example/"example.json").read
      assert_equal "Packaged #{name} goal\n", (example/"goal.md").read
    end
  end
end
