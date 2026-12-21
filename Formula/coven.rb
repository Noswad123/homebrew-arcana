class Coven < Formula
  desc "Magic-themed multi-agent workspaces backed by local files and kitsune"
  homepage "https://github.com/Noswad123/coven"
  url "https://github.com/Noswad123/coven.git", branch: "main"
  version "0.1.0-dev"
  license "MIT"
  revision 2
  head "https://github.com/Noswad123/coven.git", branch: "main"

  depends_on "pkgconf" => :build
  depends_on "rust" => :build
  depends_on "kitsune"
  depends_on "openssl@3"

  def install
    ENV["OPENSSL_DIR"] = Formula["openssl@3"].opt_prefix.to_s
    system "cargo", "install", *std_cargo_args
    (pkgshare/"examples").install Dir["examples/*"]
  end

  def caveats
    <<~EOS
      coven is a native executable and does not require Python or a legacy runner.

      Installation does not enable Kitsune integration or provider hooks, rewrite
      integration receipts, or restart applications. With compatible Kitsune,
      source-only Coven integration is opt-in: startup discovery can invoke the
      intended public command and pin the selected native payload.

      Explicit runtime configurations and managed receipts retain their executable
      and state root; Arcana source selection does not rewrite those pins. Follow
      upstream's guarded handoff procedure before changing managed routes, then
      restart Kitsune and open new panes or reload affected providers as needed.

      New workspaces default to the Herdr multiplexer. Install Herdr or tmux
      and the configured agent commands separately as needed by your workspace.
      Local init and task commands do not require a multiplexer.
    EOS
  end

  test do
    assert_match "Manage multi-agent coven workspaces", shell_output("#{bin}/coven --help")

    with_env(PATH: "", COVEN_HOME: nil, COVEN_EXAMPLES_DIR: nil,
             COVEN_COMMAND: nil, ARCANA_PUBLIC_COVEN: nil) do
      assert_match "--state-root", shell_output("#{bin}/coven integration runtime --help")
      assert_match "--from-kitsune", shell_output("#{bin}/coven agent report-native --help")
      workspace = testpath/"test-coven"
      system bin/"coven", "init", workspace, "--blank", "--agents", "orchestrator,architect"
      system bin/"coven", "refresh", workspace
      system bin/"coven", "task", "add", workspace, "Native install smoke"
      tasks = JSON.parse(shell_output("#{bin}/coven task list #{workspace} --json"))
      assert_includes tasks.fetch("tasks").map { |task| task.fetch("title") }, "Native install smoke"
      assert_path_exists workspace/"coven.json"
      assert_path_exists workspace/"state/tasks.json"
      assert_path_exists workspace/"tmux/coven.toml"

      with_env(COVEN_EXAMPLES_DIR: (pkgshare/"examples").to_s) do
        demo = testpath/"demo"
        system bin/"coven", "init", demo, "--example", "interactive-demo"
        assert_equal (pkgshare/"examples/interactive-demo/goal.md").read, (demo/"goal.md").read
      end
    end
    assert_path_exists pkgshare/"examples/interactive-demo/example.json"
    refute_path_exists libexec/"runner"
  end
end
