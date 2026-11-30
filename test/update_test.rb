require "test_helper"
require "pty"
require "timeout"

# `./reso_cli update`: pull the latest version, install new gems, run doctor.
# Each test makes an "upstream" clone of this repo and a "user" clone of that, entirely offline.
class UpdateTest < Minitest::Test
  include CliHelper

  def setup
    super
    @upstream = File.join(@tmpdir, "upstream")
    @user = File.join(@tmpdir, "user")
    git(@tmpdir, "clone", "-q", APP_ROOT, @upstream)
    git(@upstream, "checkout", "-q", "-B", "main")
    # Use this working copy's wrapper and doctor, so uncommitted changes are what's tested
    FileUtils.cp(File.join(APP_ROOT, "reso_cli"), File.join(@upstream, "reso_cli"))
    FileUtils.cp(File.join(APP_ROOT, "lib", "reso_cli", "doctor.rb"), File.join(@upstream, "lib", "reso_cli", "doctor.rb"))
    FileUtils.cp(File.join(APP_ROOT, "lib", "reso_cli", "environment.rb"), File.join(@upstream, "lib", "reso_cli", "environment.rb"))
    commit_all(@upstream, "Use the wrapper under test")
    git(@tmpdir, "clone", "-q", @upstream, @user)
  end

  # Isolated from the user's git config and from the test run's own Bundler setup
  def env
    vars = {
      "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_AUTHOR_NAME" => "Test", "GIT_AUTHOR_EMAIL" => "test@example.com",
      "GIT_COMMITTER_NAME" => "Test", "GIT_COMMITTER_EMAIL" => "test@example.com",
      "RESO_CLI_CONFIG" => @config_path,
      "RESO_CLI_LEGACY_CONFIG" => File.join(@tmpdir, "legacy-mls.yml"),
      "RESO_CLI_CACHE_DIR" => File.join(@tmpdir, "cache"),
      "RESO_CLI_CHROME" => File.join(@tmpdir, "no-chrome")
    }
    %w[BUNDLE_GEMFILE BUNDLE_BIN_PATH BUNDLER_SETUP BUNDLER_VERSION RUBYOPT].each { |k| vars[k] = nil }
    # Where this test run's gems are installed, if Bundler was told to use a folder (as CI does)
    if defined?(Bundler) && Bundler.settings[:path]
      vars["BUNDLE_PATH"] = File.expand_path(Bundler.settings[:path], Bundler.root)
    end
    vars
  end

  def git(dir, *args)
    out, status = Open3.capture2e(env, "git", *args, chdir: dir)
    assert status.success?, "git #{args.join(' ')} failed: #{out}"
    out
  end

  # --allow-empty: the copied files match the clone when this working copy has no uncommitted changes
  def commit_all(dir, message)
    git(dir, "add", "-A")
    git(dir, "commit", "-q", "--allow-empty", "-m", message)
  end

  def update(dir = @user)
    out, err, status = Open3.capture3(env, File.join(dir, "reso_cli"), "update", chdir: @tmpdir)
    CliHelper::Result.new(out, err, status)
  end

  def head(dir) = git(dir, "rev-parse", "HEAD").strip

  def test_pulls_new_changes_lists_them_and_runs_doctor
    File.write(File.join(@upstream, "NEW_FEATURE.md"), "new\n")
    commit_all(@upstream, "Add a new feature")
    File.open(File.join(@upstream, "README.md"), "a") { |f| f.puts "", "A new README section." }
    commit_all(@upstream, "Document the new feature")
    before = head(@user)

    result = update
    assert result.success?, result.stdout + result.stderr
    assert_equal head(@upstream), head(@user)
    assert File.exist?(File.join(@user, "NEW_FEATURE.md"))
    assert_match(/Updated reso_cli from #{before[0, 7]} to #{head(@user)[0, 7]} \(2 change\(s\)\):/, result.stdout)
    assert_match(/  - Document the new feature\n  - Add a new feature/, result.stdout)
    assert_includes result.stdout, "The README changed. To see how: git diff #{before} #{head(@user)} -- README.md"
    assert_match(/^reso_cli doctor$/, result.stdout)
    assert_match(/✓ Ruby gems: installed/, result.stdout)
  end

  # In a terminal, git would show the list of changes in its pager and wait for a keypress.
  # The pager here only leaves a mark, so the test shows whether git started it.
  def test_never_opens_a_pager_in_a_terminal
    File.write(File.join(@upstream, "NEW_FEATURE.md"), "new\n")
    commit_all(@upstream, "Add a new feature")

    output = +""
    status = nil
    pager = "echo PAGER-RAN; cat >/dev/null"
    PTY.spawn(env.merge("GIT_PAGER" => pager, "PAGER" => pager), File.join(@user, "reso_cli"), "update",
              chdir: @tmpdir) do |reader, _writer, pid|
      Timeout.timeout(120) do
        loop { output << reader.readpartial(4096) }
      rescue EOFError, Errno::EIO
        nil # the terminal closes when update ends
      end
      _, status = Process.wait2(pid)
    end

    assert status.success?, output
    refute_includes output, "PAGER-RAN"
    assert_includes output, "  - Add a new feature"
    assert_includes output, "reso_cli doctor"
  end

  def test_says_when_already_up_to_date
    result = update
    assert result.success?, result.stdout + result.stderr
    assert_match(/reso_cli is already up to date\./, result.stdout)
    refute_match(/README changed/, result.stdout)
  end

  def test_no_readme_note_when_the_readme_didnt_change
    File.write(File.join(@upstream, "OTHER.md"), "x\n")
    commit_all(@upstream, "Something else")

    result = update
    assert result.success?, result.stdout + result.stderr
    refute_match(/README changed/, result.stdout)
  end

  def test_stops_without_changing_anything_when_files_were_edited
    File.write(File.join(@upstream, "NEW_FEATURE.md"), "new\n")
    commit_all(@upstream, "Add a new feature")
    File.open(File.join(@user, "README.md"), "a") { |f| f.puts "my notes" }
    before = head(@user)

    result = update
    refute result.success?
    assert_equal before, head(@user)
    assert_match(/Didn't update: these reso_cli files have local changes/, result.stderr)
    assert_match(/README\.md/, result.stderr)
    assert_match(/git stash/, result.stderr)
    assert_match(/my notes/, File.read(File.join(@user, "README.md")))
  end

  def test_explains_when_not_a_git_clone
    plain = File.join(@tmpdir, "plain")
    FileUtils.mkdir_p(plain)
    FileUtils.cp(File.join(APP_ROOT, "reso_cli"), plain)

    result = update(plain)
    refute result.success?
    assert_match(/wasn't downloaded with git/, result.stderr)
  end
end
