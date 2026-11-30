require_relative "test_helper"

# reso_cli has to work when the shell's locale isn't UTF-8 (LANG=C / POSIX, common in
# containers, cron and CI). Each test runs the CLI under the C locale.
class LocaleTest < Minitest::Test
  include CliHelper

  C_LOCALE = { "LANG" => "C", "LC_ALL" => "C" }.freeze

  def test_reads_a_postman_collection_with_non_ascii_text
    collection = File.read(File.join(FIXTURES, "postman_collection.json"), encoding: "UTF-8")
    path = File.join(@tmpdir, "señor.json")
    File.write(path, collection.sub('"Example MLS"', '"Señor MLS ✓"'))

    result = cli("postman", path, env: C_LOCALE)
    assert result.success?, result.stderr
    assert_equal "Señor MLS ✓", result.json["collection"]
  end

  def test_non_ascii_arguments
    result = cli("add", "Cañon City", "--endpoint", "https://api.example.com/odata", "--token", "t", env: C_LOCALE)
    assert result.success?, result.stderr
    assert_includes config_data["mls"].keys, "Cañon City"
  end

  def test_output_is_utf8
    result = cli("doctor", "--offline", env: C_LOCALE)
    assert_equal Encoding::UTF_8, result.stdout.encoding
    assert_match(/✓ Ruby/, result.stdout)
  end
end
