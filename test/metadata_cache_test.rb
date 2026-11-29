require "test_helper"

# Metadata is cached per connection: endpoint plus who signs in
class MetadataCacheTest < Minitest::Test
  include CliHelper

  ENDPOINT = "https://api.example.com/odata".freeze

  def key(endpoint = ENDPOINT, auth) = ResoCli.metadata_cache_key(endpoint, auth)

  def oauth(client_id, secret: "s", scope: nil)
    { "endpoint" => "https://auth.example.com/token", "client_id" => client_id, "client_secret" => secret,
      "scope" => scope }.compact
  end

  def test_same_server_different_credentials_get_different_files
    refute_equal key(oauth("vow-client")), key(oauth("bo-client")), "a VOW and a back-office feed on one server"
    refute_equal key(oauth("a")), key(oauth("a", scope: "api")), "a different scope can see different data"
    refute_equal key({ "access_token" => "one" }), key({ "access_token" => "two" })
    refute_equal key(oauth("a")), key("https://other.example.com/odata", oauth("a")), "different servers"
  end

  def test_identical_connections_share_a_file
    assert_equal key(oauth("a")), key(oauth("a")), "e.g. two MLSs on one feed with different standing filters"
    assert_equal key(oauth("a", secret: "old")), key(oauth("a", secret: "new")), "a new secret doesn't change what the server shows"
    assert_equal key(oauth("a")), key(oauth("a").transform_keys(&:to_sym)), "string or symbol keys"
  end

  def test_the_key_reveals_nothing
    k = key({ "access_token" => "secret-token-xyz" })
    assert_match(/\A\h{12}\z/, k)
  end

  def test_two_connections_on_one_server_use_separate_files
    add_bearer("VOW", endpoint: ENDPOINT, token: "vow-token")
    add_bearer("BO", endpoint: ENDPOINT, token: "bo-token")
    cache = File.join(@tmpdir, "cache")
    FileUtils.mkdir_p(cache)
    vow = File.join(cache, "metadata-#{key({ 'access_token' => 'vow-token' })}.xml")
    bo = File.join(cache, "metadata-#{key({ 'access_token' => 'bo-token' })}.xml")
    FileUtils.cp(File.join(FIXTURES, "metadata.xml"), vow)

    cli("use", "VOW")
    assert cli("fields", "Property", "--match", "City").success?, "VOW reads its own cached metadata, offline"
    cli("use", "BO")
    refute cli("fields", "Property").success?, "BO has no cached metadata and can't reach the fake server"
    refute File.exist?(bo)
  end

  def test_remove_and_replace_delete_unused_files
    add_bearer("A", endpoint: ENDPOINT, token: "shared")
    add_bearer("B", endpoint: ENDPOINT, token: "shared")
    add_bearer("C", endpoint: ENDPOINT, token: "only-c")
    cache = File.join(@tmpdir, "cache")
    FileUtils.mkdir_p(cache)
    shared = File.join(cache, "metadata-#{key({ 'access_token' => 'shared' })}.xml")
    only_c = File.join(cache, "metadata-#{key({ 'access_token' => 'only-c' })}.xml")
    [shared, only_c].each { |f| File.write(f, "<x/>") }

    assert cli("remove", "A").success?
    assert File.exist?(shared), "B still uses it"
    assert cli("remove", "B").success?
    refute File.exist?(shared), "nothing uses it now"

    assert cli("add", "C", "--endpoint", ENDPOINT, "--token", "new-c", "--replace").success?
    refute File.exist?(only_c), "the replaced credentials' metadata is gone"
  end

  def test_remove_cleans_up_old_metadata_and_its_comps_pages
    add_bearer("cdl", endpoint: ENDPOINT, token: "a")
    add_bearer("cdl-vail-bo", endpoint: ENDPOINT, token: "b")
    cache = File.join(@tmpdir, "cache")
    comps = File.join(cache, "comps")
    FileUtils.mkdir_p(comps)
    old = File.join(cache, "metadata-#{Digest::SHA256.hexdigest(ENDPOINT)[0, 12]}.xml") # per-address, older versions
    kept = File.join(cache, "metadata-#{key({ 'access_token' => 'b' })}.xml")
    [old, kept].each { |f| File.write(f, "<x/>") }
    pages = %w[comps-cdl-123.html comps-cdl-OC9.html comps-cdl-vail-bo-123.html comps-other-1.html]
    pages.each { |f| File.write(File.join(comps, f), "x") }

    result = cli("remove", "cdl")
    assert result.success?, result.stderr
    assert_equal({ "metadata_files" => 1, "comps_pages" => 2 }, result.json["cleaned_up"])
    refute File.exist?(old)
    assert File.exist?(kept), "cdl-vail-bo still uses it"
    assert_equal %w[comps-cdl-vail-bo-123.html comps-other-1.html], Dir.children(comps).sort,
                 "only the removed MLS's pages go, not those of an MLS whose name starts the same way"
  end
end
