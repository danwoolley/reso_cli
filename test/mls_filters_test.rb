require "test_helper"
require "digest"

# Standing filters: parsing and checking expressions, and ANDing them into every query (no server).
class MlsFiltersTest < Minitest::Test
  F = ResoCli::MlsFilters

  def setup
    @md_dir = Dir.mktmpdir("reso_cli-md")
    md_file = File.join(@md_dir, "metadata.xml")
    FileUtils.cp(File.join(FIXTURES, "metadata_filters.xml"), md_file)
    @client = ResoTransport::Client.new(
      endpoint: "https://api.example.com/odata",
      authentication: { access_token: "unused", token_type: "Bearer" },
      md_file: md_file,
      logger: Logger.new(File::NULL)
    )
    @property = @client.resources.fetch("Property")
  end

  def teardown
    FileUtils.remove_entry(@md_dir)
  end

  def params_for(*args)
    options = ResoCli.send(:parse_query_options, ["Property", *args])
    options.delete(:resource)
    ResoCli.send(:build_query, @property, options).send(:compile_params)
  end

  def test_field_names_skip_literals_keywords_and_functions
    assert_equal %w[OriginatingSystemName], F.field_names("OriginatingSystemName eq 'City and Status'")
    assert_equal %w[City ListPrice], F.field_names("contains(City, 'Irvine') and ListPrice ge 500000")
    assert_equal %w[StandardStatus], F.field_names("StandardStatus has Example.Enums.StandardStatus'Active'")
    assert_equal %w[ModificationTimestamp], F.field_names("ModificationTimestamp gt 2026-01-01T00:00:00Z")
    assert_equal %w[Media], F.field_names("Media/any(m: m/Order eq 1)")
    assert_equal %w[City], F.field_names("not (City eq 'X') and City ne null")
  end

  def test_no_standing_filters_leaves_queries_alone
    assert_equal "City eq 'Irvine'", params_for("--eq", "City=Irvine")["$filter"]
  end

  def test_standing_filters_are_anded_into_every_query
    @client.default_filters = F::Standing.new(["OriginatingSystemName eq 'CRMLS'", "ListPrice gt 0 or City eq 'X'"])
    assert_equal "City eq 'Irvine' and OriginatingSystemName eq 'CRMLS' and (ListPrice gt 0 or City eq 'X')",
                 params_for("--eq", "City=Irvine")["$filter"]
    assert_equal "OriginatingSystemName eq 'CRMLS' and (ListPrice gt 0 or City eq 'X')", params_for("--top", "1")["$filter"]
  end

  def test_raw_filter_with_or_is_grouped
    @client.default_filters = F::Standing.new(["OriginatingSystemName eq 'CRMLS'"])
    assert_equal "(City eq 'A' or City eq 'B') and OriginatingSystemName eq 'CRMLS'",
                 params_for("--filter", "City eq 'A' or City eq 'B'")["$filter"]
    assert_equal "(City eq 'A' or City eq 'B') and OriginatingSystemName eq 'CRMLS'",
                 params_for("--eq", "City=A", "--eq", "City=B")["$filter"]
  end

  def test_filters_only_go_to_resources_with_their_fields
    @client.default_filters = F::Standing.new(["OriginatingSystemName eq 'CRMLS'", "City eq 'Irvine'"])
    office = @client.resources.fetch("Office").query.limit(1).send(:compile_params)
    lookup = @client.resources.fetch("Lookup").query.limit(1).send(:compile_params)
    assert_equal "OriginatingSystemName eq 'CRMLS'", office["$filter"]
    refute lookup.key?("$filter")
  end

  # reso_transport groups filters with a top-level "or" before ANDing them; standing filters rely on it
  def test_top_level_or
    or_ = ->(expr) { ResoTransport.top_level_or?(expr) }
    assert or_.("A eq 1 or B eq 2")
    refute or_.("(A eq 1 or B eq 2)")
    refute or_.("City eq 'this or that'")
    refute or_.("Orientation eq 1")
  end

  def test_check_accepts_a_good_filter
    result = F.check(@property, "OriginatingSystemName eq 'CRMLS'")
    assert_empty result.errors
    assert_empty result.notes
    assert_equal "OriginatingSystemName eq 'CRMLS'", result.expression
  end

  def test_check_fixes_field_case_and_enum_display_names
    result = F.check(@property, "standardstatus eq 'Active Under Contract' and city eq 'Irvine'")
    assert_empty result.errors
    assert_equal "StandardStatus eq 'ActiveUnderContract' and City eq 'Irvine'", result.expression
    assert_equal 3, result.notes.size
  end

  def test_check_leaves_literals_alone_when_fixing_case
    result = F.check(@property, "city eq 'city'")
    assert_equal "City eq 'city'", result.expression
  end

  def test_check_suggests_close_field_names
    result = F.check(@property, "OriginatingSystemNam eq 'CRMLS'")
    assert_match(/no field named OriginatingSystemNam\. Did you mean OriginatingSystemName/, result.errors.first)
  end

  def test_check_rejects_unknown_enum_values_with_a_suggestion
    result = F.check(@property, "StandardStatus eq 'Activ'")
    assert_match(/'Activ' isn't a value of StandardStatus\. Did you mean 'Active'/, result.errors.first)
  end

  def test_check_rejects_broken_syntax
    assert_equal ["Unbalanced quotes"], F.check(@property, "City eq 'Irvine").errors
    assert_equal ["Unbalanced parentheses"], F.check(@property, "(City eq 'Irvine'").errors
    assert_equal ["The filter is empty"], F.check(@property, "  ").errors
    assert_match(/doesn't name any field/, F.check(@property, "true").errors.first)
  end
end

# The filter commands and config handling, through the real CLI (offline: metadata is pre-cached, --no-check)
class MlsFilterCliTest < Minitest::Test
  include CliHelper

  ENDPOINT = "https://api.example.com/odata".freeze

  def setup
    super
    cache = File.join(@tmpdir, "cache")
    FileUtils.mkdir_p(cache)
    # Metadata is cached per connection, so pre-cache it for each token these tests use
    %w[secret-token-xyz t].each do |token|
      key = ResoCli.metadata_cache_key(ENDPOINT, { "access_token" => token, "token_type" => "Bearer" })
      FileUtils.cp(File.join(FIXTURES, "metadata_filters.xml"), File.join(cache, "metadata-#{key}.xml"))
    end
    add_bearer("Nationwide", endpoint: ENDPOINT)
  end

  def test_add_list_remove_and_clear
    result = cli("filter", "add", "originatingsystemname eq 'CRMLS'", "--no-check")
    assert result.success?, result.stderr
    assert_equal "OriginatingSystemName eq 'CRMLS'", result.json["added"]
    assert_equal "originatingsystemname eq 'CRMLS'", result.json["changed_from"]
    assert_equal %w[Property Office], result.json["applies_to"]

    assert cli("filter", "add", "ListPrice gt 0", "--no-check").success?
    assert_equal ["OriginatingSystemName eq 'CRMLS'", "ListPrice gt 0"], config_data["mls"]["Nationwide"]["filters"]
    listed = cli("filter", "list").json["filters"]
    assert_equal [1, 2], listed.map { |f| f["number"] }

    dup = cli("filter", "add", "OriginatingSystemName  eq 'CRMLS'", "--no-check")
    refute dup.success?
    assert_match(/already has the filter/, dup.stderr)

    assert_equal "ListPrice gt 0", cli("filter", "remove", "2").json["removed"]
    assert_equal "OriginatingSystemName eq 'CRMLS'", cli("filter", "remove", "originatingsystemname eq 'crmls'").json["removed"]
    refute config_data["mls"]["Nationwide"].key?("filters")

    assert cli("filter", "add", "ListPrice gt 0", "--no-check").success?
    assert cli("filter", "clear").success?
    refute config_data["mls"]["Nationwide"].key?("filters")
  end

  def test_bad_filter_is_not_saved
    result = cli("filter", "add", "OriginatingSystemNam eq 'CRMLS'", "--no-check")
    refute result.success?
    assert_match(/Did you mean OriginatingSystemName/, result.stderr)
    refute config_data["mls"]["Nationwide"].key?("filters")
  end

  def test_mls_list_shows_filters_and_replace_and_rename_keep_them
    assert cli("filter", "add", "OriginatingSystemName eq 'CRMLS'", "--no-check", "--mls", "nationwide").success?
    entry = cli("mls").json.find { |m| m["name"] == "Nationwide" }
    assert_equal ["OriginatingSystemName eq 'CRMLS'"], entry["filters"]

    replaced = cli("add", "Nationwide", "--endpoint", ENDPOINT, "--token", "new-token", "--replace")
    assert replaced.success?, replaced.stderr
    assert_equal ["OriginatingSystemName eq 'CRMLS'"], config_data["mls"]["Nationwide"]["filters"]

    assert cli("rename", "Nationwide", "CRMLS-only").success?
    assert_equal ["OriginatingSystemName eq 'CRMLS'"], config_data["mls"]["CRMLS-only"]["filters"]
  end

  def test_add_takes_filters
    result = cli("add", "Second", "--endpoint", ENDPOINT, "--token", "t", "--filter", "City eq 'Irvine'",
                 "--filter", "OriginatingSystemName eq 'CRMLS'", "--no-check")
    assert result.success?, result.stderr
    assert_equal ["City eq 'Irvine'", "OriginatingSystemName eq 'CRMLS'"], result.json["filters"]
    assert_equal result.json["filters"], config_data["mls"]["Second"]["filters"]
  end

  def test_add_with_a_bad_filter_saves_the_mls_without_it
    result = cli("add", "Second", "--endpoint", ENDPOINT, "--token", "t", "--filter", "Cty eq 'Irvine'", "--no-check")
    refute result.success?
    assert_equal "Second", result.json["added"]
    assert_match(/no field named Cty/, result.json["filter_errors"].first["error"])
    refute config_data["mls"]["Second"].key?("filters")
  end

  def test_rename_checks
    refute cli("rename", "Nationwide").success?
    refute cli("rename", "Nope", "X").success?
    add_bearer("Other", endpoint: ENDPOINT)
    clash = cli("rename", "Nationwide", "other")
    refute clash.success?
    assert_match(/already exists/, clash.stderr)
    assert_equal "Other", config_data["active"]
    assert cli("rename", "Other", "Renamed").success?
    assert_equal "Renamed", config_data["active"]
    assert_equal %w[Nationwide Renamed], config_data["mls"].keys
  end
end
