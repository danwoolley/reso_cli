require "test_helper"
require "socket"

# An OAuth access token is kept between commands, so only the first command signs in
class TokenCacheTest < Minitest::Test
  include CliHelper

  # A tiny MLS server: metadata, a token endpoint that hands out tok-1, tok-2, ... and Property
  # queries. Tokens listed in @revoked get a 401.
  def start_server
    @server = TCPServer.new("127.0.0.1", 0)
    @requests = []
    @revoked = []
    issued = 0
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
        @requests << "#{method} #{path.split('?').first}"
        status, type, body =
          if path.start_with?("/token") then [200, "application/json", { access_token: "tok-#{issued += 1}", expires_in: 3600 }.to_json]
          elsif @revoked.include?(headers["authorization"].to_s.delete_prefix("Bearer ")) then [401, "application/json", "{}"]
          elsif path.include?("$metadata") then [200, "application/xml", metadata]
          else [200, "application/json", { "@odata.count" => 7, "value" => [] }.to_json]
          end
        client.write("HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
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

  def add_oauth(name, base, client_id: "id", secret: "s3cret", replace: false)
    args = ["add", name, "--endpoint", "#{base}/odata", "--token-url", "#{base}/token",
            "--client-id", client_id, "--client-secret", secret]
    result = cli(*args, *("--replace" if replace))
    assert result.success?, result.stderr
  end

  def sign_ins = @requests.count("POST /token")
  def token_files = Dir.glob(File.join(@tmpdir, "config", "tokens", "token-*.json"))
  def saved_token = JSON.parse(File.read(token_files.first))["access_token"]

  def test_only_the_first_command_signs_in
    add_oauth("A", start_server)
    first = cli("count", "Property")
    assert first.success?, first.stderr
    assert_equal 1, sign_ins
    assert_equal 1, token_files.size
    assert_equal 0o600, File.stat(token_files.first).mode & 0o777, "only this user can read the token"
    assert_equal "tok-1", saved_token

    second = cli("count", "Property")
    assert second.success?, second.stderr
    assert_equal 1, sign_ins, "the second command reused the saved token"
    refute_includes first.stdout + first.stderr + second.stdout + second.stderr, "tok-1", "the token is never printed"
  end

  def test_a_token_the_server_rejects_is_replaced
    add_oauth("A", start_server)
    cli("count", "Property")
    @revoked << "tok-1"

    result = cli("count", "Property")
    assert result.success?, result.stderr
    assert_equal 7, result.json["count"]
    assert_equal 2, sign_ins
    assert_equal "tok-2", saved_token
  end

  def test_the_connection_test_always_signs_in
    add_oauth("A", start_server)
    cli("count", "Property")
    assert cli("test").success?
    assert_equal 2, sign_ins, "'test' checks the credentials, not a saved token"
    assert_equal "tok-2", saved_token, "and saves the new token"
    cli("count", "Property")
    assert_equal 2, sign_ins
  end

  def test_connections_signing_in_differently_keep_separate_tokens
    base = start_server
    add_oauth("A", base, client_id: "vow")
    add_oauth("B", base, client_id: "bo")
    %w[A B A].each do |name|
      cli("use", name)
      assert cli("count", "Property").success?
    end
    assert_equal 2, sign_ins
    assert_equal 2, token_files.size
  end

  def test_remove_and_replace_delete_the_saved_token
    base = start_server
    add_oauth("A", base)
    cli("count", "Property")
    add_oauth("A", base, secret: "new-secret", replace: true)
    assert_empty token_files, "new credentials start with a fresh sign-in"

    cli("count", "Property")
    assert_equal 1, token_files.size
    removed = cli("remove", "A")
    assert removed.success?, removed.stderr
    assert_equal 1, removed.json["cleaned_up"]["saved_sign_ins"]
    assert_empty token_files
  end

  def test_a_static_bearer_token_is_not_saved
    add_bearer("A", endpoint: "#{start_server}/odata")
    assert cli("count", "Property").success?
    assert_empty token_files
  end
end
