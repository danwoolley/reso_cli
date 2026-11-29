require "test_helper"

# `reso_cli doctor`: setup checks with advice on fixing what's missing.
class DoctorTest < Minitest::Test
  include CliHelper

  # Runs lib/reso_cli/doctor.rb with plain Ruby, the way the ./reso_cli wrapper does
  def doctor(*args, env: {})
    env = {
      "RESO_CLI_CONFIG" => @config_path,
      "RESO_CLI_LEGACY_CONFIG" => File.join(@tmpdir, "legacy-mls.yml"),
      "RESO_CLI_PWD" => @tmpdir,
      "RESO_CLI_CACHE_DIR" => File.join(@tmpdir, "cache"),
      "RESO_CLI_CHROME" => File.join(@tmpdir, "no-chrome"),
      "RESO_CLI_NO_OPEN" => "1"
    }.merge(env)
    out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(APP_ROOT, "lib", "reso_cli", "doctor.rb"), *args)
    CliHelper::Result.new(out, err, status)
  end

  def write_config(text)
    FileUtils.mkdir_p(File.dirname(@config_path), mode: 0o700)
    File.write(@config_path, text)
    File.chmod(0o600, @config_path)
  end

  def test_fresh_install_passes_with_a_note_to_add_an_mls
    result = doctor("--offline")
    assert result.success?, result.stdout
    assert_match(/✓ Ruby #{Regexp.escape(RUBY_VERSION)}/, result.stdout)
    assert_match(/✓ Bundler/, result.stdout)
    assert_match(/✓ Ruby gems: installed/, result.stdout)
    assert_match(%r{! MLS connections: none yet\n\s+→ Run /mls-setup}, result.stdout)
    assert_match(/✓ Cache folder/, result.stdout)
    assert_match(/! Google Chrome: not found; only needed for PDF copies/, result.stdout)
    assert_match(/reso_cli is ready\. 2 notes above\./, result.stdout)
    assert_match(/Skipped the MLS connection tests/, result.stdout)
  end

  def test_lists_mls_names_without_any_credentials
    add_bearer("Alpha", token: "secret-token-alpha")
    add_bearer("Beta", token: "secret-token-beta")

    result = doctor("--offline")
    assert result.success?, result.stdout
    assert_match(/✓ MLS connections: 2 MLSs: Alpha, Beta \(active: Beta\)/, result.stdout)
    assert_match(/✓ Config file: .*private to you/, result.stdout)
    refute_match(/secret-token|api\.example\.com/, result.stdout)
  end

  def test_warns_when_others_can_read_the_config
    add_bearer("Alpha")
    File.chmod(0o644, @config_path)
    File.chmod(0o755, File.dirname(@config_path))

    result = doctor("--offline")
    assert result.success?, "loose permissions are a warning, not a failure"
    assert_match(/! Config file: .*other users on this computer can read it/, result.stdout)
    assert_includes result.stdout, "→ chmod 600 #{@config_path}"
    assert_includes result.stdout, "→ chmod 700 #{File.dirname(@config_path)}"
  end

  def test_invalid_config_fails_without_quoting_it
    write_config("mls:\n  Broken:\n    authentication: {access_token: \"secret-in-file\"\n  bad: [\n")

    result = doctor("--offline")
    refute result.success?
    assert_match(/✗ MLS connections: .*isn't valid YAML \(line \d+\)/, result.stdout)
    refute_match(/secret-in-file/, result.stdout)
    assert_match(/1 problem to fix/, result.stdout)
  end

  def test_undefined_active_mls_fails_with_a_fix
    write_config({ "active" => "Gone", "mls" => { "Alpha" => { "endpoint" => "https://x/odata" } } }.to_yaml)

    result = doctor("--offline")
    refute result.success?
    assert_match(/✗ MLS connections: 1 MLS: Alpha \(the active one, 'Gone', isn't defined\)/, result.stdout)
    assert_includes result.stdout, '→ ./reso_cli use "Alpha"'
  end

  def test_unwritable_cache_folder_fails
    blocker = File.join(@tmpdir, "a-file")
    File.write(blocker, "")

    result = doctor("--offline", env: { "RESO_CLI_CACHE_DIR" => File.join(blocker, "cache") })
    refute result.success?
    assert_match(/✗ Cache folder: can't write to #{Regexp.escape(blocker)}/, result.stdout)
  end

  def test_old_in_repo_config_is_pointed_out
    legacy = File.join(@tmpdir, "legacy-mls.yml")
    File.write(legacy, { "endpoint" => "https://x/odata" }.to_yaml)

    result = doctor("--offline")
    assert_match(/! MLS connections: found an old config at #{Regexp.escape(legacy)}/, result.stdout)
    assert File.exist?(legacy), "doctor doesn't move it; it only says how"
  end

  def test_tests_each_connection_unless_offline
    # Nothing listens on port 9 locally, so the connection fails fast and offline
    add_bearer("Down", endpoint: "http://127.0.0.1:9/odata")

    result = doctor
    refute result.success?
    assert_match(/✗ Connection: Down: could not connect/, result.stdout)
    assert_match(%r{→ If the token expired .* /mls-setup}, result.stdout)

    offline = doctor("--offline")
    assert offline.success?
    refute_match(/Connection: Down/, offline.stdout)
  end

  def test_runs_from_the_main_cli_too
    result = cli("doctor", "--offline", env: { "RESO_CLI_CHROME" => File.join(@tmpdir, "no-chrome") })
    assert result.success?, result.stderr
    assert_match(/\Areso_cli doctor\n/, result.stdout)
    assert_match(/✓ Ruby gems: installed/, result.stdout)
  end
end
