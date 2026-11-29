require "json"
require "stringio"
require "uri"
require "cgi"

module ResoCli
  # Debug mode: records every HTTP request reso_cli sends (sign-in, metadata, queries) and,
  # when the command ends, prints a Markdown report on stderr: each request's URL (readable,
  # with its percent-encoding undone), status, round trip in ms, records returned and response
  # size, plus an estimate of how many tokens the command's printed output adds to an AI
  # agent's context. Response bodies are never printed.
  module Debug
    # A rough characters-per-token ratio for JSON output; good to about ±25%
    CHARS_PER_TOKEN = 3.5
    # Query parameters that could carry a credential; shown as REDACTED
    SECRET_PARAMS = /\A(access_token|token|api_key|apikey|key|client_secret|password)\z/i
    # Response headers worth showing: rate limits
    INTERESTING_HEADERS = /ratelimit|rate-limit/i
    # Don't parse bodies bigger than this just to count listings
    MAX_PARSE_BYTES = 50 * 1024 * 1024

    Entry = Struct.new(:mls, :kind, :method, :url, :status, :ms, :bytes, :listings, :total, :fields,
                       :next_page, :headers, :error, keyword_init: true)

    class << self
      def entries = (@entries ||= [])

      def reset!
        @entries = []
        @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @output = nil
      end

      def started = (@started ||= Process.clock_gettime(Process::CLOCK_MONOTONIC))

      # Count everything printed on stdout, without changing where it goes
      def count_stdout!
        @output = CountingIO.new($stdout)
        $stdout = @output
      end

      def output_bytes = @output ? @output.bytes : 0

      # Attach the recorder to an MLS client: its query connection, and its token connection.
      # Requests are tagged with the MLS's name (or its API host when the name isn't known), so a
      # sign-in on another host still counts as that MLS's, and MLSs sharing a server stay apart.
      def attach(client, name: nil)
        mls = name || host(client.endpoint)
        client.connection.builder.use(Middleware, kind: nil, mls: mls)
        auth = client.authentication
        auth.connection.builder.use(Middleware, kind: "sign-in", mls: mls) if auth.respond_to?(:connection)
        client
      end

      def record(entry) = entries << entry

      def host(url) = (URI(url.to_s).host rescue url.to_s)

      def kind_for(method, url)
        uri = URI(url)
        params = URI.decode_www_form(uri.query.to_s).to_h
        if uri.path.end_with?("$metadata") then "metadata"
        elsif params["$count"] == "true" && %w[0 1].include?(params["$top"]) then "count"
        elsif params.key?("$skiptoken") || params.key?("$skip") && params["$skip"].to_i.positive? then "next page"
        elsif uri.path.match?(%r{/Media/?\z}) then "photos"
        elsif method == "get" && params.empty? && uri.path.match?(%r{/odata/?\z}i) then "service check"
        else "query"
        end
      rescue URI::InvalidURIError, ArgumentError
        "query"
      end

      # Hide anything that looks like a credential in a URL's query string
      def redact(url)
        uri = URI(url)
        return url if uri.query.to_s.empty?

        uri.query = uri.query.split("&").map do |pair|
          name, = pair.split("=", 2)
          URI.decode_www_form_component(name.to_s).match?(SECRET_PARAMS) ? "#{name}=REDACTED" : pair
        end.join("&")
        uri.to_s
      rescue URI::InvalidURIError, ArgumentError
        url
      end

      START_MARK = "<!-- reso_cli debug -->".freeze
      END_MARK = "<!-- /reso_cli debug -->".freeze

      # The debug report printed at the end of a command, as Markdown for Claude to paste into
      # its reply as is: a summary line, a table of requests, and each request's URL with its
      # percent-encoding undone so it can be read. names: { "host" => "MLS name" }
      def report(names: {}, active: nil)
        return nil if entries.empty?

        keys = entries.map { |e| e.mls || host(e.url) }
        several = keys.uniq.size > 1
        label = ->(key) { names[key] || key }
        network = entries.sum(&:ms)
        total = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        bytes = output_bytes
        title = ["**🔧 Debug", (label.(keys.first) || active unless several)].compact.join(" · ") + "**"
        summary = [title, "#{entries.size} request#{entries.size == 1 ? '' : 's'}",
                   "#{commas(network)} ms on the network", "#{commas(total)} ms total",
                   "output #{size(bytes)} ≈ #{commas((bytes / CHARS_PER_TOKEN).round)} tokens (estimate)"].join(" · ")

        head = ["#", (several ? "MLS" : nil), "Request", "Status", "Time", "Records", "Size"].compact
        rows = entries.each_with_index.map do |e, i|
          cells = [i + 1, (several ? label.(keys[i]) : nil), e.kind.capitalize, status_cell(e),
                   "#{commas(e.ms)} ms", records_cell(e), e.bytes ? size(e.bytes) : ""].compact
          "| #{cells.map { |c| cell(c) }.join(' | ')} |"
        end
        urls = entries.each_with_index.map do |e, i|
          line = "#{i + 1}. #{e.method.upcase} `#{readable(e.url).gsub('`', '%60')}`"
          line += "  \n   #{e.headers.map { |k, v| "#{k}: #{v}" }.join(' · ')}" unless e.headers.to_h.empty?
          line
        end

        [START_MARK, "", "---", "", summary, "",
         "| #{head.join(' | ')} |", "|#{head.map { '---' }.join('|')}|", *rows, "",
         *urls, "", "---", "", END_MARK].join("\n")
      end

      # The URL with its percent-encoding undone ($filter, quotes, spaces), for reading
      def readable(url)
        CGI.unescape(url.to_s.gsub("+", "%2B")).gsub("%2B", "+")
      rescue ArgumentError
        url.to_s
      end

      private

      def status_cell(e)
        return "❌ #{e.error || 'no response'}" unless e.status

        icon = if e.status < 300 then "✅"
               elsif [429, 502, 503, 504].include?(e.status) then "⚠️"
               else "❌"
               end
        "#{icon} #{e.status}"
      end

      def records_cell(e)
        return "" unless e.listings

        parts = [e.total ? "#{commas(e.listings)} of #{commas(e.total)}" : commas(e.listings)]
        parts << "#{commas(e.fields)} field#{e.fields == 1 ? '' : 's'}" if e.fields
        parts << "more pages" if e.next_page
        parts.join(" · ")
      end

      # A table cell: no pipes or line breaks
      def cell(value) = value.to_s.gsub("|", "\\|").gsub(/\s*\n\s*/, " ")

      def size(bytes)
        return "#{bytes} B" if bytes < 1024
        return format("%.1f KB", bytes / 1024.0) if bytes < 1024 * 1024

        format("%.1f MB", bytes / 1024.0 / 1024)
      end

      def commas(n) = n.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end

    # Faraday middleware that times each request and notes what came back
    class Middleware < Faraday::Middleware
      def initialize(app, options = {})
        super(app)
        @kind = options[:kind]
        @mls = options[:mls]
      end

      def call(env)
        method = env.method.to_s
        url = env.url.to_s
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @app.call(env).on_complete do |response|
          Debug.record(entry(method, url, started, response))
        end
      rescue Faraday::Error => e
        Debug.record(Entry.new(mls: @mls, kind: @kind || Debug.kind_for(method, url), method: method, url: Debug.redact(url),
                               ms: elapsed(started), error: e.class.name.split("::").last))
        raise
      end

      private

      def elapsed(started) = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round

      def entry(method, url, started, response)
        body = response.body.to_s
        e = Entry.new(mls: @mls, kind: @kind || Debug.kind_for(method, url), method: method, url: Debug.redact(url),
                      status: response.status, ms: elapsed(started), bytes: body.bytesize,
                      headers: interesting_headers(response.response_headers))
        count_records(e, body) unless @kind == "sign-in" # the token response holds a credential: never read it
        e
      end

      def count_records(e, body)
        return if body.bytesize > Debug::MAX_PARSE_BYTES || !body.lstrip.start_with?("{")

        json = JSON.parse(body)
        return unless json.is_a?(Hash)

        if json["value"].is_a?(Array)
          e.listings = json["value"].size
          e.fields = json["value"].first.keys.count { |k| !k.start_with?("@") } if json["value"].first.is_a?(Hash)
        elsif json.key?("@odata.context") && !json.key?("value")
          e.listings = 1
          e.fields = json.keys.count { |k| !k.start_with?("@") }
        end
        e.total = json["@odata.count"] if json["@odata.count"]
        e.next_page = true if json["@odata.nextLink"]
      rescue JSON::ParserError
        nil
      end

      def interesting_headers(headers)
        (headers || {}).select { |k, _| k.to_s.match?(Debug::INTERESTING_HEADERS) }.to_h
      end
    end

    # Passes writes through to the real stdout while counting bytes
    class CountingIO
      attr_reader :bytes

      def initialize(io)
        @io = io
        @bytes = 0
      end

      def write(*parts)
        parts.each { |p| @bytes += p.to_s.bytesize }
        @io.write(*parts)
      end

      def <<(part)
        write(part)
        self
      end

      def print(*parts) = write(*parts.map(&:to_s))

      def puts(*parts)
        buffer = StringIO.new
        buffer.puts(*parts)
        write(buffer.string)
        nil
      end

      def method_missing(name, ...) = @io.public_send(name, ...)
      def respond_to_missing?(name, include_private = false) = @io.respond_to?(name, include_private)
    end
  end
end
