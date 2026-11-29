require "test_helper"
require "socket"

# Debug mode: `reso_cli debug on|off` and the box of request details printed after a command
class DebugTest < Minitest::Test
  include CliHelper

  # A tiny MLS server: metadata, a token endpoint and Property queries
  def start_server(ratelimit: true)
    @server = TCPServer.new("127.0.0.1", 0)
    @requests = Queue.new
    metadata = File.read(File.join(FIXTURES, "metadata.xml"))
    @thread = Thread.new do
      loop do
        client = @server.accept
        line = client.gets.to_s
        headers = {}
        while (h = client.gets) && h != "\r\n"
          k, v = h.split(":", 2)
          headers[k.downcase] = v.strip
        end
        client.read(headers["content-length"].to_i) if headers["content-length"]
        method, path = line.split
        @requests << "#{method} #{path}"
        status, type, body =
          if path.include?("$metadata") then [200, "application/xml", metadata]
          elsif path.start_with?("/token") then [200, "application/json", { access_token: "tok-SECRET-123", expires_in: 3600 }.to_json]
          elsif path.include?("%24count=true") then [200, "application/json", { "@odata.count" => 1234, "value" => [] }.to_json]
          else
            [200, "application/json", { "@odata.context" => "x", "@odata.nextLink" => "http://next",
                                        "value" => [{ "ListingKey" => "1", "City" => "Irvine" },
                                                    { "ListingKey" => "2", "City" => "Irvine" }] }.to_json]
          end
        extra = ratelimit ? "X-RateLimit-Remaining: 4998\r\n" : ""
        client.write("HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\n#{extra}Connection: close\r\n\r\n#{body}")
        client.close
      rescue IOError, Errno::EBADF
        break
      end
    end
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def teardown
    @server&.close
    @thread&.kill
    super
  end

  def test_debug_on_off_and_status
    assert_equal false, cli("debug").json["debug"], "off by default"
    on = cli("debug", "on")
    assert on.success?, on.stderr
    assert on.json["debug"]
    assert_equal true, cli("settings").json["debug"]
    assert cli("debug", "status").json["debug"]
    assert_equal false, cli("debug", "off").json["debug"]
    refute cli("debug", "maybe").success?
  end

  def test_no_box_when_off
    base = start_server
    add_bearer("A", endpoint: "#{base}/odata")
    result = cli("search", "Property", "--eq", "City=Irvine", "--top", "2")
    assert result.success?, result.stderr
    refute_includes result.stderr, "reso_cli debug"
  end

  def test_box_after_a_search
    base = start_server
    add_bearer("A", endpoint: "#{base}/odata", token: "bearer-SECRET-456")
    cli("debug", "on")
    result = cli("search", "Property", "--eq", "City=Irvine", "--top", "2")
    assert result.success?, result.stderr
    box = result.stderr
    assert_includes box, "<!-- reso_cli debug -->"
    assert_includes box, "<!-- /reso_cli debug -->"
    assert_match(/^\*\*🔧 Debug · A\*\* · 2 requests · [\d,]+ ms on the network · [\d,]+ ms total · output [\d.]+ (B|KB) ≈ /, box)
    assert_includes box, "| # | Request | Status | Time | Records | Size |"
    assert_match(/^\| 1 \| Metadata \| ✅ 200 \| [\d,]+ ms \|  \| [\d.]+ (B|KB) \|$/, box)
    assert_match(/^\| 2 \| Query \| ✅ 200 \| [\d,]+ ms \| 2 · 2 fields · more pages \| [\d.]+ B \|$/, box)
    assert_includes box, "2. GET `#{base}/odata/Property?$filter=City eq 'Irvine'&$top=2`", "the URL is shown readable"
    assert_includes box, "x-ratelimit-remaining: 4998"
    approx = (result.stdout.bytesize / 3.5).round
    assert_includes box, "≈ #{approx.to_s.reverse.scan(/\d{1,3}/).join(',').reverse} tokens (estimate)"
    refute_includes box, "SECRET", "credentials never appear"
    assert result.json, "stdout stays clean JSON"

    again = cli("count", "Property", "--eq", "City=Irvine")
    assert_match(/^\| 1 \| Count \| ✅ 200 \| [\d,]+ ms \| 0 of 1,234 \|/, again.stderr)
    refute_includes again.stderr, "Metadata", "metadata is cached after the first run"
  end

  def test_sign_in_is_shown_without_the_token
    base = start_server(ratelimit: false)
    result = cli("add", "B", "--endpoint", "#{base}/odata", "--token-url", "#{base}/token",
                 "--client-id", "id", "--client-secret", "client-SECRET-789")
    assert result.success?, result.stderr
    result = cli("count", "Property", env: { "RESO_CLI_DEBUG" => "1" })
    assert result.success?, result.stderr
    assert_match(/^\| 1 \| Sign-in \| ✅ 200 \| [\d,]+ ms \|  \| [\d.]+ B \|$/, result.stderr)
    assert_includes result.stderr, "1. POST `#{base}/token`"
    refute_includes result.stderr, "SECRET"
    assert_match(/^\| 3 \| Count \| ✅ 200 \| [\d,]+ ms \| 0 of 1,234 \|/, result.stderr)
    assert_nil cli("debug").json["overridden_by"], "no override without the variable"
  end

  def test_env_override_turns_it_off
    base = start_server
    add_bearer("A", endpoint: "#{base}/odata")
    cli("debug", "on")
    result = cli("count", "Property", env: { "RESO_CLI_DEBUG" => "0" })
    refute_includes result.stderr, "reso_cli debug"
  end

  def test_redacts_credentials_in_urls
    url = ResoCli::Debug.redact("https://api.example.com/odata/Property?access_token=abc123&%24top=5")
    assert_equal "https://api.example.com/odata/Property?access_token=REDACTED&%24top=5", url
  end

  def test_sign_in_on_another_host_counts_as_that_mls
    d = ResoCli::Debug
    d.reset!
    d.record(d::Entry.new(mls: "api.example.com", kind: "sign-in", method: "post", url: "https://auth.example.net/token", status: 200, ms: 5, bytes: 10))
    d.record(d::Entry.new(mls: "api.example.com", kind: "query", method: "get", url: "https://api.example.com/odata/Property", status: 200, ms: 7, bytes: 10))
    box = d.report(names: { "api.example.com" => "MLS-A" }, active: "Other")
    assert_includes box, "**🔧 Debug · MLS-A** ·"
    refute_includes box, "| MLS |", "one MLS: no MLS column"

    d.record(d::Entry.new(mls: "b.example.com", kind: "query", method: "get", url: "https://b.example.com/odata/Property", status: 200, ms: 7, bytes: 10))
    box = d.report(names: { "api.example.com" => "MLS-A", "b.example.com" => "MLS-B" })
    assert_includes box, "**🔧 Debug** ·", "several MLSs: none in the title"
    assert_includes box, "| # | MLS | Request | Status | Time | Records | Size |"
    assert_match(/^\| 1 \| MLS-A \| Sign-in \|/, box)
    assert_match(/^\| 3 \| MLS-B \| Query \|/, box)
  ensure
    d.reset!
  end

  def test_mlss_sharing_a_server_keep_their_own_names
    base = start_server
    add_bearer("First", endpoint: "#{base}/odata")
    add_bearer("Second", endpoint: "#{base}/odata")
    cli("use", "Second")
    result = cli("count", "Property", env: { "RESO_CLI_DEBUG" => "1" })
    assert_includes result.stderr, "**🔧 Debug · Second** ·"
    result = cli("mls-report", "--mls", "First", "--mls", "Second", "--eq", "City=Irvine", "--top", "1", "--no-pdf",
                 env: { "RESO_CLI_DEBUG" => "1" })
    assert_match(/^\| \d+ \| First \| Query \|/, result.stderr)
    assert_match(/^\| \d+ \| Second \| Query \|/, result.stderr)
  end

  def test_status_icons_and_escaping
    d = ResoCli::Debug
    d.reset!
    d.record(d::Entry.new(kind: "query", method: "get", url: "https://a.example.com/odata/Property?%24filter=Name%20eq%20%27a%7Cb%27", status: 429, ms: 5, bytes: 10))
    d.record(d::Entry.new(kind: "query", method: "get", url: "https://a.example.com/odata/Property", status: 400, ms: 5, bytes: 10))
    box = d.report
    assert_match(/^\| 1 \| Query \| ⚠️ 429 \|/, box)
    assert_match(/^\| 2 \| Query \| ❌ 400 \|/, box)
    assert_includes box, "$filter=Name eq 'a|b'", "the URL list isn't a table, so pipes stay"
  ensure
    d.reset!
  end

  def test_kind_for_urls
    d = ResoCli::Debug
    assert_equal "metadata", d.kind_for("get", "https://x/odata/$metadata")
    assert_equal "count", d.kind_for("get", "https://x/odata/Property?%24count=true&%24top=1")
    assert_equal "next page", d.kind_for("get", "https://x/odata/Property?%24skip=200&%24top=200")
    assert_equal "photos", d.kind_for("get", "https://x/odata/Media?%24filter=x")
    assert_equal "query", d.kind_for("get", "https://x/odata/Property?%24top=5")
  end

  def test_errors_are_recorded
    result = cli("add", "Down", "--endpoint", "http://127.0.0.1:1/odata", "--token", "t")
    assert result.success?, result.stderr
    result = cli("search", "Property", "--top", "1", env: { "RESO_CLI_DEBUG" => "1" })
    refute result.success?
    assert_match(/^\| 1 \| Metadata \| ❌ ConnectionFailed \| [\d,]+ ms \|/, result.stderr)
  end
end
