require "test_helper"
require "socket"

# `get` (one record by key) and quoting in filters, against a tiny local MLS server
class GetTest < Minitest::Test
  include CliHelper

  RECORD = { "ListingKey" => "abc", "City" => "Irvine", "ModificationTimestamp" => "2024-03-05T10:20:30Z" }.freeze

  # Answers Property('abc') with RECORD and any other key with 404; queries return RECORD when
  # their $filter names 'abc'. Every request path is kept in @paths, decoded.
  def start_server
    @server = TCPServer.new("127.0.0.1", 0)
    @paths = []
    metadata = File.read(File.join(FIXTURES, "metadata.xml"))
    @thread = Thread.new do
      loop do
        client = @server.accept
        line = client.gets.to_s
        nil while (h = client.gets) && h != "\r\n"
        path = URI.decode_www_form_component(line.split[1].to_s)
        @paths << path
        status, type, body =
          if path.include?("$metadata") then [200, "application/xml", metadata]
          elsif path.include?("Property('abc')") then [200, "application/json", RECORD.to_json]
          elsif path.include?("Property(") then [404, "application/json", { error: { message: "Not found" } }.to_json]
          elsif path.include?("'abc'") then [200, "application/json", { value: [RECORD] }.to_json]
          else [200, "application/json", { value: [] }.to_json]
          end
        client.write("HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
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

  def data_paths = @paths.reject { |p| p.include?("$metadata") }

  def test_get_by_key
    add_bearer("A", endpoint: start_server)
    result = cli("get", "Property", "abc", "--select", "ListingKey,ModificationTimestamp")
    assert result.success?, result.stderr
    record = result.json
    assert_equal "abc", record["ListingKey"]
    assert_match(/\A2024-03-05T10:20:30/, record["ModificationTimestamp"], "parsed once, not lost")
    assert_equal ["/odata/Property('abc')?$select=ListingKey,ModificationTimestamp"], data_paths
  end

  def test_get_a_key_that_does_not_exist
    add_bearer("A", endpoint: start_server)
    result = cli("get", "Property", "nope")
    refute result.success?
    assert_includes result.stderr, "No Property with ListingKey nope."
  end

  def test_get_with_standing_filters_queries_by_key
    endpoint = start_server
    added = cli("add", "A", "--endpoint", endpoint, "--token", "t", "--filter", "City eq 'Irvine'", "--no-check")
    assert added.success?, added.stderr

    found = cli("get", "Property", "abc")
    assert found.success?, found.stderr
    assert_equal "abc", found.json["ListingKey"]
    assert_equal ["/odata/Property?$filter=ListingKey eq 'abc' and City eq 'Irvine'&$top=1"], data_paths

    missing = cli("get", "Property", "other")
    refute missing.success?
    assert_includes missing.stderr, "No Property with ListingKey other matches this MLS's standing filters"
  end

  def test_quotes_in_values_are_doubled
    add_bearer("A", endpoint: start_server)
    result = cli("search", "Property", "--eq", "City=O'Brien", "--top", "1")
    assert result.success?, result.stderr
    assert_equal ["/odata/Property?$filter=City eq 'O''Brien'&$top=1"], data_paths
  end
end
