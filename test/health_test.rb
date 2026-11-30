require "test_helper"
require "socket"

# Health checks (test --all), token expiry, metadata refresh, and retrying throttled requests.
class HealthTest < Minitest::Test
  include CliHelper

  # -- token expiry --

  def test_mls_shows_bearer_token_expiry
    add_bearer("Fresh", token: jwt_expiring_at(Time.now + 3 * 3600 + 120))
    add_bearer("Stale", token: jwt_expiring_at(Time.now - 60))
    add_bearer("Opaque", token: "not-a-jwt")

    list = cli("mls").json.to_h { |m| [m["name"], m] }
    refute list["Fresh"]["token_expired"]
    assert_match(/\A3h \d+m\z/, list["Fresh"]["token_expires_in"])
    assert list["Stale"]["token_expired"]
    refute list["Stale"].key?("token_expires_in")
    refute list["Opaque"].key?("token_expires"), "tokens that aren't JWTs have no known expiry"
  end

  def test_expired_token_hint
    entry = { "authentication" => { "access_token" => jwt_expiring_at(Time.now - 60) } }
    message = ResoCli.send(:with_expiry_hint, "credentials rejected (HTTP 401)", entry)
    assert_match(/bearer token expired at .*replace it with \/mls-setup/, message)

    fresh = { "authentication" => { "access_token" => jwt_expiring_at(Time.now + 600) } }
    assert_equal "x", ResoCli.send(:with_expiry_hint, "x", fresh)
  end

  def test_human_duration
    assert_equal "5m", ResoCli.send(:human_duration, 5 * 60 + 30)
    assert_equal "2h 5m", ResoCli.send(:human_duration, 2 * 3600 + 5 * 60)
    assert_equal "3d 4h", ResoCli.send(:human_duration, 76 * 3600)
  end

  # -- test --all --

  def test_test_all_reports_each_mls_and_fails_if_any_fail
    # Nothing listens on port 9 locally, so both connections fail fast and offline
    add_bearer("Down One", endpoint: "http://127.0.0.1:9/odata")
    add_bearer("Down Two", endpoint: "http://127.0.0.1:9/other/odata")

    result = cli("test", "--all")
    refute result.success?, "exit status is non-zero when any MLS fails"
    results = result.json
    assert_equal ["Down One", "Down Two"], results.map { |r| r["name"] }
    results.each do |r|
      refute r["ok"]
      assert_match(/could not connect/, r["error"])
    end
    assert_equal [false, true], results.map { |r| r["active"] }
  end

  # -- refresh --

  def test_refresh_all_clears_the_cache
    cache = File.join(@tmpdir, "cache")
    FileUtils.mkdir_p(cache)
    %w[metadata-aaa.xml metadata-bbb.xml keep.txt].each { |f| File.write(File.join(cache, f), "x") }

    result = cli("refresh", "--all")
    assert result.success?, result.stderr
    assert_equal 2, result.json["deleted"]
    assert_equal ["keep.txt"], Dir.children(cache)
  end

  # -- retries --

  # reso_transport does the retrying (its own tests cover the waits); these check that reso_cli
  # turns it on, says so on stderr, and reports a server that stays busy.
  class RetryTest < Minitest::Test
    include CliHelper

    # A tiny MLS server that answers the first `busy` data requests with `status`, then normally.
    # Retry-After: 0 keeps the tests from waiting.
    def start_server(busy:, status: 503)
      @server = TCPServer.new("127.0.0.1", 0)
      @requests = 0
      metadata = File.read(File.join(FIXTURES, "metadata.xml"))
      @thread = Thread.new do
        loop do
          client = @server.accept
          line = client.gets.to_s
          nil while (h = client.gets) && h != "\r\n"
          path = line.split[1].to_s
          code, type, body =
            if path.include?("$metadata") then [200, "application/xml", metadata]
            elsif (@requests += 1) <= busy then [status, "text/plain", "busy"]
            else [200, "application/json", { "@odata.count" => 7, "value" => [{ "ListingKey" => "1" }] }.to_json]
            end
          client.write("HTTP/1.1 #{code} X\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\nRetry-After: 0\r\nConnection: close\r\n\r\n#{body}")
          client.close
        rescue IOError, Errno::EBADF
          break
        end
      end
      "http://127.0.0.1:#{@server.addr[1]}/odata"
    end

    def teardown
      @server&.close
      @thread&.kill
      super
    end

    def test_a_busy_server_is_retried_and_says_so
      add_bearer("A", endpoint: start_server(busy: 2, status: 429))
      result = cli("count", "Property")
      assert result.success?, result.stderr
      assert_equal 7, result.json["count"]
      assert_equal 3, @requests
      assert_includes result.stderr, "The MLS server is busy (HTTP 429); retrying in 0s (attempt 2 of 4)..."
      assert_includes result.stderr, "(attempt 3 of 4)..."
    end

    def test_every_kind_of_request_is_retried
      add_bearer("A", endpoint: start_server(busy: 1))
      assert cli("search", "Property", "--top", "1").success?
      @requests = 0
      got = cli("get", "Property", "1")
      assert got.success?, got.stderr
      assert_includes got.stderr, "retrying", "a lookup by key"
      @requests = 0
      tested = cli("test")
      assert tested.success?, tested.stderr
      assert_includes tested.stderr, "retrying", "the connection check"
    end

    def test_gives_up_after_four_attempts
      add_bearer("A", endpoint: start_server(busy: 99))
      result = cli("count", "Property")
      refute result.success?
      assert_equal 4, @requests
      assert_includes result.stderr, "Received 503 for Property"
      assert_equal 3, result.stderr.scan("retrying").size
    end

    def test_other_errors_are_not_retried
      add_bearer("A", endpoint: start_server(busy: 99, status: 400))
      result = cli("count", "Property")
      refute result.success?
      assert_equal 1, @requests
      refute_includes result.stderr, "retrying"
    end
  end
end
