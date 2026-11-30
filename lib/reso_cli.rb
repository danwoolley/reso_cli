require "reso_transport"
require "json"
require "yaml"
require "fileutils"
require "pathname"
require "cgi"
require "tmpdir"
require "logger"
require "digest"
require "optparse"
require "csv"
require "time"
require_relative "reso_cli/environment"
require_relative "reso_cli/doctor"
require_relative "reso_cli/feedback"
require_relative "reso_cli/postman"
require_relative "reso_cli/slideshow"
require_relative "reso_cli/detail_page"
require_relative "reso_cli/compare"
require_relative "reso_cli/compare_page"
require_relative "reso_cli/compare_report"
require_relative "reso_cli/history"
require_relative "reso_cli/comps"
require_relative "reso_cli/comps_page"
require_relative "reso_cli/mls_report"
require_relative "reso_cli/mls_filters"
require_relative "reso_cli/debug"

module ResoCli
  # Retry requests the server rejects as busy/throttled, waiting between attempts
  RETRYABLE_STATUSES = [429, 502, 503, 504].freeze
  MAX_ATTEMPTS       = 4
  MAX_RETRY_WAIT     = 60
  # Safety limit for `search --all`, so a broad query can't pull millions of records by accident
  DEFAULT_MAX_RECORDS = 10_000
  # Listing content that is creative work owned by agents, brokers or photographers: written
  # remarks, photos and virtual tours. `search` and `get` leave these out of what they print
  # unless --include-protected is given, so an AI agent reading the output doesn't see them.
  # Files saved with --output keep every field.
  PROTECTED_FIELD = /\A(?:\w*Remarks|Media|MediaURL|OriginalMediaUrl|MediaHTML|X_MediaStream|VirtualTourURL\w*)\z/

  def self.protected_field?(name)
    PROTECTED_FIELD.match?(name.to_s)
  end

  # Drop protected fields from records; returns [records, sorted names of the fields dropped]
  def self.without_protected(records)
    omitted = []
    cleaned = records.map do |record|
      record.reject do |key, _|
        next false unless protected_field?(key)
        omitted << key.to_s
        true
      end
    end
    [cleaned, omitted.uniq.sort]
  end
  CONFIG_HEADER      = <<~YAML
    # reso_cli MLS connections. Contains credentials: don't commit or share this file.
    # Managed by `reso_cli add / use / remove` (or /mls-setup and /mls-use in Claude Code).
  YAML

  # The metadata cache file's id for a connection: a hash of its endpoint and the parts of its
  # credentials that identify who signs in (the OAuth token URL, client ID, scope and username,
  # or the bearer token). Never the client secret or password, which can change without
  # changing what the server shows. The id is a one-way hash, so it reveals nothing.
  def self.metadata_cache_key(endpoint, authentication)
    auth = (authentication || {}).to_h { |k, v| [k.to_s, v] }
    identity = if auth.key?("access_token")
                 ["bearer", auth["access_token"]]
               else
                 ["oauth2", auth["endpoint"], auth["client_id"], auth["scope"], auth["username"]]
               end
    Digest::SHA256.hexdigest([endpoint, *identity].map(&:to_s).join("\n"))[0, 12]
  end

  # Print an HTML file to PDF with headless Chrome, waiting for photos to load (lazy-loaded
  # images are made eager first). Returns the PDF path, or nil if there's no browser or it failed.
  def self.print_pdf(html_path, pdf_path, timeout: 90)
    chrome = chrome_path
    return nil unless chrome

    tmp = "#{html_path.sub(/\.html\z/, '')}.print.html"
    File.write(tmp, File.read(html_path).gsub(' loading="lazy"', ""))
    FileUtils.rm_f(pdf_path)
    url = "file://" + tmp.split("/").map { |seg| CGI.escape(seg).gsub("+", "%20") }.join("/")
    Dir.mktmpdir("reso_cli-chrome") do |profile|
      pid = Process.spawn(chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check",
                          "--user-data-dir=#{profile}", "--no-pdf-header-footer", "--virtual-time-budget=15000",
                          "--print-to-pdf=#{pdf_path}", url, out: File::NULL, err: File::NULL)
      deadline = Time.now + timeout
      until Process.wait(pid, Process::WNOHANG)
        if Time.now > deadline
          begin
            Process.kill("KILL", pid)
            Process.wait(pid)
          rescue SystemCallError
            nil
          end
          break
        end
        sleep 0.2
      end
    end
    File.size?(pdf_path) ? pdf_path : nil
  ensure
    FileUtils.rm_f(tmp) if tmp
  end

  class << self
    def run(args)
      command = args.shift
      debug = debug_on? && command != "debug"
      if debug
        Debug.reset!
        Debug.count_stdout!
      end

      case command
      when "resources" then cmd_resources(args)
      when "fields"    then cmd_fields(args)
      when "search"    then cmd_search(args)
      when "get"       then cmd_get(args)
      when "count"     then cmd_count(args)
      when "mls"       then cmd_mls(args)
      when "use"       then cmd_use(args)
      when "add"       then cmd_add(args)
      when "remove"    then cmd_remove(args)
      when "rename"    then cmd_rename(args)
      when "filter", "filters" then cmd_filter(args)
      when "test"      then cmd_test(args)
      when "postman"   then cmd_postman(args)
      when "refresh"   then cmd_refresh(args)
      when "photos"    then cmd_photos(args)
      when "details"   then cmd_details(args)
      when "compare"   then cmd_compare(args)
      when "compare-report" then cmd_compare_report(args)
      when "comps"     then cmd_comps(args)
      when "mls-report" then cmd_mls_report(args)
      when "copy-report" then cmd_copy_report(args)
      when "settings"  then cmd_settings(args)
      when "debug"     then cmd_debug(args)
      when "doctor"    then exit Doctor.run(args)
      when "feedback"  then cmd_feedback(args)
      when "update"    then abort "Run updates through the wrapper: ./reso_cli update"
      when "help", nil, "-h", "--help" then cmd_help
      else
        abort "Unknown command: #{command}. Run 'reso_cli help' for usage."
      end
    rescue ResoTransport::AccessDenied => e
      abort "Error: #{e.message}"
    rescue ResoTransport::RequestError => e
      abort "Error: #{e.message}"
    rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError => e
      abort "Error: Could not connect to #{@config&.dig(:endpoint) || 'the MLS server'} (#{e.message}).\n" \
            "Check the URL and your network/VPN. Some MLSs only accept connections from approved IP addresses."
    rescue => e
      abort "Error: #{e.class}: #{e.message}"
    ensure
      print_debug_report if debug
    end

    private

    # -- Config storage --
    #
    # MLS connections live outside the repo (so credentials can't be committed); see
    # ResoCli.resolve_config_path for where.
    # Format: { "active" => NAME, "mls" => { NAME => { "endpoint" => ..., "authentication" => {...} } } }

    def config_path
      @config_path ||= ResoCli.resolve_config_path
    end

    # Settings for the active MLS (endpoint, authentication, localizations, ...)
    def config
      @config ||= begin
        name = active_mls_name
        entry = mls_entries[name]
        abort "Active MLS '#{name}' is not defined. Run 'reso_cli mls' to list MLSs." unless entry
        symbolize(entry)
      end
    end

    # Parsed config file; a missing or empty file means "no MLSs yet"
    def config_file
      @config_file ||= begin
        migrate_legacy_config
        data = File.exist?(config_path) ? (YAML.load_file(config_path) || {}) : {}
        abort "Invalid config in #{config_path}: expected a mapping" unless data.is_a?(Hash)
        data["mls"] ||= {}
        data
      end
    end

    def save_config(data)
      dir = File.dirname(config_path)
      FileUtils.mkdir_p(dir, mode: 0o700)
      tmp = "#{config_path}.tmp-#{Process.pid}"
      File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
        f.write(CONFIG_HEADER + "\n" + data.to_yaml.delete_prefix("---\n"))
      end
      File.rename(tmp, config_path)
      @config_file = nil
      @config = nil
    end

    # Move a config from the old in-repo location (config/mls.yml) to config_path.
    # Handles both the multi-MLS format and the original single-MLS format.
    def migrate_legacy_config
      return if File.exist?(config_path) || !File.exist?(LEGACY_CONFIG_PATH)

      legacy = YAML.load_file(LEGACY_CONFIG_PATH)
      return unless legacy.is_a?(Hash) && !legacy.empty?

      data = if legacy["mls"].is_a?(Hash)
               legacy
             elsif legacy["endpoint"]
               { "active" => "default", "mls" => { "default" => legacy } }
             end
      return unless data

      save_config(data)
      warn "Moved your MLS config from #{LEGACY_CONFIG_PATH} to #{config_path}.\n" \
           "You can delete #{LEGACY_CONFIG_PATH}; it's no longer used and contains credentials."
    end

    def mls_entries(require_any: true)
      entries = config_file["mls"]
      abort "No MLSs configured yet. Run /mls-setup in Claude Code (or 'reso_cli add') to add one." if require_any && entries.empty?
      entries
    end

    def active_mls_name
      return @mls_override if @mls_override

      name = config_file["active"]
      return name if name && mls_entries.key?(name)
      return mls_entries.keys.first if mls_entries.size == 1
      abort "No active MLS set. Choose one with 'reso_cli use NAME' (see 'reso_cli mls')."
    end

    def find_mls_name(query)
      names = mls_entries(require_any: false).keys
      names.find { |n| n == query } || names.find { |n| n.casecmp?(query) }
    end

    def symbolize(obj)
      case obj
      when Hash  then obj.to_h { |k, v| [k.to_sym, symbolize(v)] }
      when Array then obj.map { |v| symbolize(v) }
      else obj
      end
    end

    # One metadata cache file per connection (endpoint plus credentials), so two MLSs on the
    # same server with different credentials, e.g. a VOW and a back-office feed, each keep
    # the metadata their own credentials see. Connections with identical settings share it.
    def metadata_cache_path(entry = config)
      File.join(CACHE_DIR, "metadata-#{ResoCli.metadata_cache_key(entry[:endpoint], entry[:authentication])}.xml")
    end

    # Where an MLS's OAuth access token is kept between commands, so each command doesn't sign
    # in again while the token is still valid. Next to the MLS config, private like it, and
    # named like the metadata cache: by a one-way hash of the connection's sign-in identity.
    # Static bearer tokens have no file: they're already in the config.
    def token_dir
      File.join(File.dirname(config_path), "tokens")
    end

    def token_cache_path(entry = config)
      File.join(token_dir, "token-#{ResoCli.metadata_cache_key(entry[:endpoint], entry[:authentication])}.json")
    end

    def client
      @client ||= build_client(config, name: @mls_override || active_mls_name_or_nil)
    end

    # A client for any MLS entry (symbolized), not just the active one
    def build_client(entry, name: nil)
      FileUtils.mkdir_p(CACHE_DIR)
      mls_client = ResoTransport::Client.new(
        endpoint: entry[:endpoint],
        authentication: entry[:authentication],
        md_file: metadata_cache_path(entry),
        token_store: token_cache_path(entry),
        use_replication_endpoint: entry.fetch(:use_replication_endpoint, false),
        logger: Logger.new(File::NULL)
      )
      # Standing filters ANDed into every query to this MLS (see MlsFilters)
      mls_client.mls_filters = Array(entry[:filters])
      debug_on? ? Debug.attach(mls_client, name: name) : mls_client
    end

    # -- Retries --

    # Sleep function, swappable in tests
    def sleeper
      @sleeper ||= ->(seconds) { sleep(seconds) }
    end
    attr_writer :sleeper

    # Run the block, retrying when the server says it's busy or throttling us
    # (HTTP 429/502/503/504). Honors Retry-After; otherwise waits 1, 2, 4... seconds.
    def with_retries(what = "request")
      attempt = 1
      begin
        yield
      rescue ResoTransport::RequestError => e
        status = e.response.is_a?(Hash) ? e.response[:status] : nil
        raise unless RETRYABLE_STATUSES.include?(status) && attempt < MAX_ATTEMPTS

        wait = retry_wait(e.response, attempt)
        warn "The MLS server is busy (HTTP #{status}); retrying #{what} in #{wait}s (attempt #{attempt + 1} of #{MAX_ATTEMPTS})..."
        sleeper.call(wait)
        attempt += 1
        retry
      end
    end

    def retry_wait(response, attempt)
      headers = (response[:response_headers] || {}).to_h { |k, v| [k.to_s.downcase, v] }
      value = headers["retry-after"].to_s.strip
      seconds = if value.match?(/\A\d+\z/)
                  value.to_i
                elsif !value.empty?
                  (Time.httpdate(value) - Time.now).ceil rescue nil
                end
      (seconds && seconds >= 0 ? seconds : 2**(attempt - 1)).clamp(0, MAX_RETRY_WAIT)
    end

    # -- Token expiry --

    # Expiry time of a JWT bearer token, or nil if the token isn't a JWT with an `exp` claim
    def token_expiry(entry)
      token = (entry["authentication"] || {})["access_token"].to_s
      parts = token.split(".")
      return nil unless parts.size == 3

      payload = JSON.parse((parts[1].tr("-_", "+/") + "=" * (-parts[1].size % 4)).unpack1("m"))
      exp = payload.is_a?(Hash) ? payload["exp"] : nil
      exp.is_a?(Numeric) ? Time.at(exp).utc : nil
    rescue ArgumentError, JSON::ParserError
      nil
    end

    def expiry_info(entry)
      expires = token_expiry(entry)
      return {} unless expires

      remaining = expires - Time.now
      info = { token_expires: expires.iso8601, token_expired: remaining <= 0 }
      info[:token_expires_in] = human_duration(remaining) if remaining > 0
      info
    end

    def human_duration(seconds)
      minutes = (seconds / 60).floor
      return "#{minutes}m" if minutes < 60

      hours = minutes / 60
      return "#{hours}h #{minutes % 60}m" if hours < 48

      "#{hours / 24}d #{hours % 24}h"
    end

    def resolve_resource(name)
      resource = client.resources[name]
      unless resource
        available = client.resources.keys.join(", ")
        abort "Resource '#{name}' not found. Available: #{available}"
      end

      if resource.localizations.any?
        loc = config.dig(:localizations, name.to_sym)
        if loc
          resource.localization(loc)
        else
          abort "Resource '#{name}' requires a localization.\n" \
                "Available: #{resource.localizations.keys.join(', ')}\n" \
                "Set it for this MLS in #{config_path}:\n  localizations:\n    #{name}: <choice>"
        end
      end

      resource
    end

    # -- Commands --

    def auth_type(entry)
      (entry["authentication"] || {}).key?("access_token") ? "bearer" : "oauth2"
    end

    # List configured MLSs (never prints credentials)
    def cmd_mls(_args)
      entries = mls_entries(require_any: false)
      warn "No MLSs configured yet. Run /mls-setup in Claude Code (or 'reso_cli add') to add one." if entries.empty?
      active = entries.empty? ? nil : active_mls_name_or_nil
      output = entries.map do |name, entry|
        info = { name: name, endpoint: entry["endpoint"], auth: auth_type(entry), active: name == active }
        info[:filters] = entry["filters"] if Array(entry["filters"]).any?
        info.merge(expiry_info(entry))
      end
      puts JSON.pretty_generate(output)
    end

    def active_mls_name_or_nil
      name = config_file["active"]
      return name if name && config_file["mls"].key?(name)
      config_file["mls"].size == 1 ? config_file["mls"].keys.first : nil
    end

    # Set the active MLS by name (case-insensitive)
    def cmd_use(args)
      query = args.join(" ").strip
      abort "Usage: reso_cli use NAME (see 'reso_cli mls')" if query.empty?

      name = find_mls_name(query)
      abort "No MLS named '#{query}'. Available: #{mls_entries.keys.join(', ')}" unless name

      data = config_file
      data["active"] = name
      save_config(data)
      puts JSON.pretty_generate(active: name, endpoint: data["mls"][name]["endpoint"])
    end

    # Add (or replace) an MLS connection and make it active.
    # Credentials come from flags or from a Postman collection; they're never printed.
    def cmd_add(args)
      opts = { scope: "", activate: true, filters: [], check: true, force: false }
      parser = OptionParser.new do |o|
        o.banner = "Usage: reso_cli add NAME --endpoint URL (--token TOKEN | --token-url URL --client-id ID --client-secret SECRET [--scope SCOPE])\n" \
                   "       reso_cli add NAME --from-postman FILE [--postman-auth AUTH_NAME] [--endpoint URL]\n" \
                   "       Either form takes --filter EXPR (repeatable) to add a standing filter to every query"
        o.on("--endpoint URL", "OData service root, e.g. https://api.example.com/odata") { |v| opts[:endpoint] = v }
        o.on("--token TOKEN", "Static bearer token") { |v| opts[:token] = v }
        o.on("--token-url URL", "OAuth2 token endpoint") { |v| opts[:token_url] = v }
        o.on("--client-id ID", "OAuth2 client ID") { |v| opts[:client_id] = v }
        o.on("--client-secret SECRET", "OAuth2 client secret") { |v| opts[:client_secret] = v }
        o.on("--scope SCOPE", "OAuth2 scope (default: none)") { |v| opts[:scope] = v }
        o.on("--from-postman FILE", "Read auth settings from a Postman collection") { |v| opts[:postman] = v }
        o.on("--postman-auth NAME", "Which auth in the collection to use (see 'reso_cli postman FILE')") { |v| opts[:postman_auth] = v }
        o.on("--replace", "Replace an existing MLS with the same name") { opts[:replace] = true }
        o.on("--no-activate", "Don't make the new MLS active") { opts[:activate] = false }
        o.on("--filter EXPR", "Standing OData filter for every query, e.g. \"OriginatingSystemName eq 'CRMLS'\" (repeatable)") { |v| opts[:filters] << v }
        o.on("--no-check", "Save --filter without checking it against the metadata and live feed") { opts[:check] = false }
        o.on("--force", "Save a --filter even if it matches no listings") { opts[:force] = true }
      end
      rest = parser.parse(args)
      name = rest.join(" ").strip
      abort parser.banner if name.empty?

      authentication = nil
      if opts[:postman]
        collection = Postman.new(opts[:postman])
        auth = collection.find_auth(opts[:postman_auth])
        unless auth
          names = collection.auths.select(&:usable?).map(&:name)
          abort "Choose which auth to use with --postman-auth. Options: #{names.join(', ')}" if names.any?
          abort "No usable OAuth2 or bearer-token settings found in #{collection.path}"
        end
        abort "The '#{auth.name}' auth in the collection is missing credentials" unless auth.usable?
        authentication = auth.authentication
        authentication["scope"] = opts[:scope] if opts[:scope] != "" && auth.oauth2?
        opts[:endpoint] ||= auth.endpoints.first
      elsif opts[:token]
        authentication = { "access_token" => opts[:token].strip, "token_type" => "Bearer" }
      elsif opts[:token_url] || opts[:client_id] || opts[:client_secret]
        missing = %i[token_url client_id client_secret].reject { |k| opts[k].to_s.strip != "" }
        abort "Missing for OAuth2: #{missing.map { |k| "--#{k.to_s.tr('_', '-')}" }.join(', ')}" if missing.any?
        authentication = {
          "endpoint" => opts[:token_url].strip,
          "client_id" => opts[:client_id].strip,
          "client_secret" => opts[:client_secret].strip,
          "scope" => opts[:scope].strip
        }
      else
        abort "Give credentials: --token, or --token-url/--client-id/--client-secret, or --from-postman FILE"
      end

      endpoint = opts[:endpoint].to_s.strip.sub(%r{/\$metadata\z}i, "").sub(%r{/+\z}, "")
      abort "Missing --endpoint (the OData service root URL)" if endpoint.empty?
      abort "Endpoint must start with http:// or https://" unless endpoint.match?(%r{\Ahttps?://}i)

      data = config_file
      existing = data["mls"].keys.find { |n| n.casecmp?(name) }
      if existing && !opts[:replace]
        abort "An MLS named '#{existing}' already exists. Use --replace to overwrite it, or choose another name."
      end
      # Replacing credentials (e.g. an expired token) keeps the MLS's standing filters
      kept_filters = existing ? Array(data["mls"][existing]["filters"]) : []
      replaced_entry = existing
      data["mls"].delete(existing) if existing

      data["mls"][name] = { "endpoint" => endpoint, "authentication" => authentication }
      data["mls"][name]["filters"] = kept_filters if kept_filters.any?
      data["active"] = name if opts[:activate] || data["active"].nil?
      save_config(data)
      if replaced_entry
        delete_unused_metadata(data)
        # New credentials start with a fresh sign-in, even when they sign in as the same client
        FileUtils.rm_f(token_cache_path(symbolize(data["mls"][name])))
        delete_unused_tokens(data)
      end

      # Each new filter is checked (metadata + live feed) and saved only if it passes
      filter_errors = []
      opts[:filters].each do |expr|
        add_mls_filter(name, expr, check: opts[:check], force: opts[:force])
      rescue FilterError => e
        filter_errors << { filter: expr, error: e.message }
      end

      output = {
        added: name, endpoint: endpoint, auth: auth_type(data["mls"][name]),
        active: data["active"] == name, replaced: !existing.nil?, config: config_path
      }
      filters = Array(mls_entries[name]["filters"])
      output[:filters] = filters if filters.any?
      if filter_errors.any?
        output[:filter_errors] = filter_errors
        output[:note] = "The MLS was saved without these filters. Fix them and add them with 'reso_cli filter add EXPR --mls #{name}'."
      end
      puts JSON.pretty_generate(output)
      exit 1 if filter_errors.any?
    end

    def cmd_remove(args)
      query = args.join(" ").strip
      abort "Usage: reso_cli remove NAME (see 'reso_cli mls')" if query.empty?

      name = find_mls_name(query)
      abort "No MLS named '#{query}'. Available: #{mls_entries(require_any: false).keys.join(', ')}" unless name

      data = config_file
      removed = data["mls"].delete(name)
      data["active"] = data["mls"].keys.first if data["active"] == name
      data.delete("active") if data["active"].nil?
      save_config(data)
      cleaned = {
        metadata_files: delete_unused_metadata(data),
        comps_pages: delete_comps_pages(name, data["mls"].keys)
      }
      tokens = delete_unused_tokens(data)
      cleaned[:saved_sign_ins] = tokens if tokens.positive?
      puts JSON.pretty_generate(removed: name, active: data["active"], cleaned_up: cleaned,
                                note: "Details and photo pages are named by listing number, not MLS, so they're kept; " \
                                      "so are MLS comparison reports. Clear them by deleting #{CACHE_DIR}.")
    end

    # Delete every cached metadata file that no configured connection uses: a removed or
    # replaced connection's, and files left from older versions that cached per server address.
    # Returns how many were deleted.
    def delete_unused_metadata(data)
      in_use = data["mls"].values.map { |e| metadata_cache_path(symbolize(e)) }
      unused = Dir.glob(File.join(CACHE_DIR, "metadata-*.xml")) - in_use
      unused.each { |f| File.delete(f) }
      unused.size
    rescue StandardError
      0
    end

    # Delete every saved access token that no configured connection uses. Returns how many.
    def delete_unused_tokens(data)
      in_use = data["mls"].values.map { |e| token_cache_path(symbolize(e)) }
      unused = Dir.glob(File.join(token_dir, "token-*.json")) - in_use
      unused.each { |f| File.delete(f) }
      unused.size
    rescue StandardError
      0
    end

    # Delete the comps pages built on a removed MLS (comps-<MLS>-<listing>.html). A file counts
    # as the removed MLS's only if no remaining MLS has a longer name that also matches, so
    # removing "cdl" never touches "cdl-vail-bo"'s pages. Returns how many were deleted.
    def delete_comps_pages(name, remaining)
      safe = ->(str) { str.to_s.gsub(/[^\w.-]/, "_") }
      prefixes = ([name] + remaining).map { |n| ["comps-#{safe.(n)}-", n] }.sort_by { |p, _| -p.size }
      files = Dir.glob(File.join(CACHE_DIR, "comps", "comps-*.html")).select do |f|
        _, owner = prefixes.find { |p, _| File.basename(f).start_with?(p) }
        owner == name
      end
      files.each { |f| File.delete(f) }
      files.size
    rescue StandardError
      0
    end

    # Rename an MLS connection. Its endpoint, credentials and active status stay the same.
    def cmd_rename(args)
      abort "Usage: reso_cli rename OLD_NAME NEW_NAME (see 'reso_cli mls')" unless args.size == 2

      query, new_name = args.map(&:strip)
      abort "The new name can't be empty" if new_name.empty?

      name = find_mls_name(query)
      abort "No MLS named '#{query}'. Available: #{mls_entries(require_any: false).keys.join(', ')}" unless name

      data = config_file
      clash = data["mls"].keys.find { |n| n != name && n.casecmp?(new_name) }
      abort "An MLS named '#{clash}' already exists. Choose another name." if clash

      # Rebuild the hash so the renamed MLS keeps its place in the list
      data["mls"] = data["mls"].to_h { |n, entry| [n == name ? new_name : n, entry] }
      data["active"] = new_name if data["active"] == name
      save_config(data)
      puts JSON.pretty_generate(renamed: name, to: new_name, active: data["active"] == new_name)
    end

    # -- Standing filters (an MLS's "filters" list, ANDed into every query; see MlsFilters) --

    FILTER_USAGE = <<~USAGE.freeze
      Usage: reso_cli filter [list]                 Show the active MLS's standing filters
             reso_cli filter add "EXPR"           Check a filter (metadata + live feed) and save it
             reso_cli filter remove NUMBER|"EXPR" Remove one (NUMBER as shown by 'filter list', from 1)
             reso_cli filter clear                Remove them all
             reso_cli filter test                 Re-check every saved filter against the live feed
             reso_cli filter values FIELD         Show a field's allowed values and the values in use
      Options: --mls NAME (default: the active MLS), --no-check and --force (add only), --sample N (values only)
    USAGE

    def cmd_filter(args)
      args = args.dup
      mls = take_option(args, "--mls")
      sample = take_option(args, "--sample")
      check = !args.delete("--no-check")
      force = !args.delete("--force").nil?
      sub = args.shift || "list"
      name = mls ? find_mls_name(mls) : active_mls_name
      abort "No MLS named '#{mls}'. Available: #{mls_entries.keys.join(', ')}" unless name

      case sub
      when "list"
        puts JSON.pretty_generate(mls: name, filters: filters_for(name).each_with_index.map { |f, i| { number: i + 1, filter: f } })
      when "add"
        expr = args.join(" ").strip
        abort FILTER_USAGE if expr.empty?
        puts JSON.pretty_generate(add_mls_filter(name, expr, check: check, force: force))
      when "remove"
        target = args.join(" ").strip
        abort FILTER_USAGE if target.empty?
        filters = filters_for(name)
        index = target.match?(/\A\d+\z/) ? target.to_i - 1 : filters.index { |f| same_filter?(f, target) }
        abort "#{name} has no filter #{target.inspect}. Its filters: #{filters.empty? ? 'none' : filters.join(' | ')}" unless index && index >= 0 && filters[index]
        removed = filters.delete_at(index)
        save_filters(name, filters)
        puts JSON.pretty_generate(mls: name, removed: removed, filters: filters)
      when "clear"
        removed = filters_for(name)
        save_filters(name, [])
        puts JSON.pretty_generate(mls: name, removed: removed, filters: [])
      when "test"
        puts JSON.pretty_generate(test_mls_filters(name))
      when "values"
        field = args.join(" ").strip
        abort "Usage: reso_cli filter values FIELD [--mls NAME] [--sample N]" if field.empty?
        puts JSON.pretty_generate(field_values(name, field, sample: (sample || 1000).to_i))
      else
        abort FILTER_USAGE
      end
    rescue FilterError => e
      abort "Error: #{e.message}"
    end

    # Remove "--flag VALUE" from args and return VALUE
    def take_option(args, flag)
      i = args.index(flag) or return nil
      _, value = args.slice!(i, 2)
      abort "Missing value for #{flag}" unless value
      value
    end

    def filters_for(name)
      Array(mls_entries[name]["filters"]).dup
    end

    def save_filters(name, filters)
      data = config_file
      if filters.empty?
        data["mls"][name].delete("filters")
      else
        data["mls"][name]["filters"] = filters
      end
      save_config(data)
    end

    def same_filter?(a, b)
      a.gsub(/\s+/, " ").strip.casecmp?(b.gsub(/\s+/, " ").strip)
    end

    # Check a filter against the MLS's Property metadata and live feed, then save it.
    # Raises FilterError (and saves nothing) when it isn't usable.
    def add_mls_filter(name, expr, check: true, force: false)
      existing = filters_for(name)
      with_mls(name) do
        resource = resolve_resource("Property")
        result = MlsFilters.check(resource, expr)
        raise FilterError, result.errors.join("\n") if result.errors.any?

        fixed = result.expression
        raise FilterError, "#{name} already has the filter #{fixed}" if existing.any? { |f| same_filter?(f, fixed) }

        report = { mls: name, added: fixed }
        report[:changed_from] = expr.strip if fixed != expr.strip
        report[:notes] = result.notes if result.notes.any?
        if check
          report[:listings] = live_filter_counts(resource, existing, fixed, force: force)
        else
          report[:checked] = false
        end
        report[:applies_to] = client.resources.select { |_, r| MlsFilters.applies_to?(r, fixed) }.keys

        save_filters(name, existing + [fixed])
        report[:filters] = existing + [fixed]
        report
      end
    end

    # Property listing counts without filters, with the current ones, and with the new one added
    def live_filter_counts(resource, existing, expr, force: false)
      counts = { all: live_count(resource, []) }
      counts[:with_current_filters] = live_count(resource, existing) if existing.any?
      counts[:with_new_filter] = live_count(resource, existing + [expr])
      if counts[:with_new_filter].zero?
        message = "#{expr} matches no listings#{existing.any? ? ' together with the current filters' : ''}."
        hint = value_hint(resource, expr)
        message += "\n#{hint}" if hint
        message += "\nAdd --force to save it anyway." unless force
        raise FilterError, message unless force

        counts[:warning] = message
      end
      counts
    end

    # How many records match these filters (nil = some, but the MLS doesn't report counts).
    # Raises FilterError with the MLS's own explanation when it rejects the filter.
    def live_count(resource, filters)
      saved = client.mls_filters
      client.mls_filters = filters
      total = with_retries { resource.query.count }
      return total if total.positive?

      with_retries { resource.query.limit(1).results }.any? ? nil : 0
    rescue ResoTransport::RequestError => e
      raise FilterError, "The MLS rejected the filter: #{server_error_text(e)}\n" \
                         "Filters sent: #{filters.join(' and ')}\n" \
                         "Check the field names and values with 'reso_cli filter values FIELD'."
    ensure
      client.mls_filters = saved
    end

    # The error the server gave, from its response body when it has one
    def server_error_text(error)
      response = error.response.is_a?(Hash) ? error.response : {}
      body = response[:body].to_s
      detail = begin
        parsed = JSON.parse(body)
        raise JSON::ParserError unless parsed.is_a?(Hash)
        # OData errors ({"error": {"message"}}) or RFC 9457 problem details ({"title", "detail"})
        [parsed.dig("error", "message") || parsed["message"] || (parsed["error"] if parsed["error"].is_a?(String)),
         parsed["title"], parsed["detail"]].compact.uniq.join(" ")
      rescue JSON::ParserError
        body[0, 300]
      end
      [("HTTP #{response[:status]}" if response[:status]), detail.to_s.strip].compact.reject(&:empty?).join(": ")
    end

    # For "Field eq 'x'" that matched nothing: the values the field actually has
    def value_hint(resource, expr)
      field = expr[/\A\s*\(?\s*([A-Za-z_]\w*)\s+(?:eq|ne|has)\s/, 1] or return nil
      return nil unless resource.property(field)

      values = sampled_values(resource, field, 500)
      return nil if values.empty?

      "Values of #{field} in a sample of listings: #{values.first(15).map { |v, n| "'#{v}' (#{n})" }.join(', ')}"
    rescue ResoTransport::RequestError, FilterError
      nil
    end

    # Tally a field's values over up to `sample` records, ignoring the standing filters
    def sampled_values(resource, field, sample)
      saved = client.mls_filters
      client.mls_filters = []
      query = resource.query.select(field).limit([sample, 200].min)
      records = fetch_results(query, all: true, max: sample)[:records]
      records.flat_map { |r| Array(r[field] || r[field.to_sym]) }.compact.map(&:to_s).tally.sort_by { |v, n| [-n, v] }
    ensure
      client.mls_filters = saved
    end

    def field_values(name, field, sample:)
      with_mls(name) do
        resource = resolve_resource("Property")
        property = resource.property(field) || resource.properties.find { |p| p.name.casecmp?(field) }
        unless property
          hint = DidYouMean::SpellChecker.new(dictionary: resource.properties.map(&:name)).correct(field).first(3)
          abort "Property has no field named #{field}." + (hint.any? ? " Did you mean #{hint.join(', ')}?" : "")
        end

        out = { mls: name, field: property.name, type: property.data_type }
        members = property.enum&.members || []
        out[:allowed_values] = members.map { |m| m.annotation || m.name } if members.any?
        values = sampled_values(resource, property.name, sample)
        out[:sampled_listings] = values.sum { |_, n| n } if values.any?
        out[:values_in_sample] = values.first(50).to_h
        out[:note] = "Counts come from a sample of up to #{sample} listings (raise it with --sample N), " \
                     "not the whole feed; a value missing here may still exist."
        out
      end
    end

    # Re-run every saved filter against the live feed, one at a time and all together
    def test_mls_filters(name)
      filters = filters_for(name)
      return { mls: name, filters: [], note: "#{name} has no standing filters." } if filters.empty?

      with_mls(name) do
        resource = resolve_resource("Property")
        results = filters.map do |f|
          errors = MlsFilters.check(resource, f).errors
          next({ filter: f, ok: false, error: errors.join(" ") }) if errors.any?

          n = live_count(resource, [f])
          { filter: f, ok: n != 0, listings: n }
        rescue FilterError => e
          { filter: f, ok: false, error: e.message }
        end
        combined = begin
          live_count(resource, filters)
        rescue FilterError => e
          e.message
        end
        all = begin
          live_count(resource, [])
        rescue FilterError
          nil
        end
        ok = results.all? { |r| r[:ok] } && combined != 0 && !combined.is_a?(String)
        { mls: name, ok: ok, all_listings: all, with_all_filters: combined, filters: results }
      end.tap { |report| exit_after_print(report) unless report[:ok] }
    end

    # Print a failing report and exit non-zero
    def exit_after_print(report)
      puts JSON.pretty_generate(report)
      exit 1
    end

    # Check that the active MLS accepts our credentials (always makes a live, authenticated request)
    def cmd_test(args)
      return cmd_test_all if args.include?("--all")

      name = active_mls_name
      result = check_connection(client, mls_entries[name])
      abort "Error: #{name}: #{result[:error]}" unless result[:ok]

      resources = client.resources
      puts JSON.pretty_generate(
        { mls: name, endpoint: config[:endpoint], ok: true, http_status: result[:http_status], resources: resources.keys }
          .merge(expiry_info(mls_entries[name]))
      )
    end

    # Check every configured MLS; one result per MLS. Exits non-zero if any failed.
    def cmd_test_all
      results = mls_entries.map do |name, entry|
        warn "Checking #{name}..."
        { name: name, endpoint: entry["endpoint"], active: name == active_mls_name_or_nil }
          .merge(check_connection(build_client(symbolize(entry), name: name), entry))
          .merge(expiry_info(entry))
      end
      puts JSON.pretty_generate(results)
      exit 1 unless results.all? { |r| r[:ok] }
    end

    # Make one live, authenticated request. Returns { ok:, http_status:, error: } and never raises.
    # It signs in again rather than reusing a saved access token, so it checks the credentials.
    def check_connection(mls_client, entry)
      mls_client.authentication.reset
      mls_client.connection.options.open_timeout = 15
      mls_client.connection.options.timeout = 30
      response = with_retries("the connection check") do
        r = mls_client.connection.get("") { |req| req.headers["Accept"] = "application/json" }
        raise ResoTransport::RequestError.new(nil, r, "service root") if RETRYABLE_STATUSES.include?(r.status)
        r
      end
      return { ok: true, http_status: response.status } if response.success?

      error = case response.status
              when 401, 403 then "credentials rejected (HTTP #{response.status})"
              when 404 then "endpoint not found (HTTP 404); check the URL"
              else "unexpected response (HTTP #{response.status})"
              end
      { ok: false, http_status: response.status, error: with_expiry_hint(error, entry) }
    rescue ResoTransport::AccessDenied => e
      { ok: false, error: with_expiry_hint(e.message, entry) }
    rescue ResoTransport::RequestError => e
      { ok: false, error: e.message }
    rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError => e
      { ok: false, error: "could not connect (#{e.message}); check the URL and network, or whether the MLS only allows approved IP addresses" }
    end

    def with_expiry_hint(message, entry)
      expires = token_expiry(entry)
      return message unless expires && expires <= Time.now

      "#{message}. The bearer token expired at #{expires.iso8601}; replace it with /mls-setup"
    end

    # Re-download metadata for the active MLS, or delete every cached copy with --all
    def cmd_refresh(args)
      if args.include?("--all")
        files = Dir.glob(File.join(CACHE_DIR, "metadata-*.xml"))
        files.each { |f| File.delete(f) }
        puts JSON.pretty_generate(deleted: files.size, cache_dir: CACHE_DIR,
                                  note: "Each MLS's metadata will be downloaded again the next time it's used.")
        return
      end

      name = active_mls_name
      path = metadata_cache_path
      File.delete(path) if File.exist?(path)
      resources = with_retries("the metadata download") { client.resources }
      puts JSON.pretty_generate(mls: name, endpoint: config[:endpoint], refreshed: true, resources: resources.keys)
    end

    # Build a photo slideshow page for one listing and open it in the browser
    def cmd_photos(args)
      listing_page(args, command: "photos") do |listing, photos|
        Slideshow.html(listing, photos, mls_name: active_mls_name)
      end
    end

    # Build a portal-style detail page (photos, key facts, map, every field) and open it
    def cmd_details(args)
      listing_page(args, command: "details") do |listing, photos|
        @history = listing_history(listing)
        DetailPage.html(listing, photos, mls_name: active_mls_name, history: @history)
      end
    end

    # Price/status history: HistoryTransactional when the feed has it, else derived from the listing record
    def listing_history(listing)
      records = fetch_history(listing)
      events = History.from_transactions(records)
      if events.any?
        # History records often omit the close price; the listing has it
        close = History.number(listing["ClosePrice"])
        events.each { |e| e.price ||= close if e.event == "Sold" }
        return { events: events, source: :transactions }
      end

      { events: History.from_record(listing), source: :record }
    end

    def fetch_history(listing)
      resource = client.resources["HistoryTransactional"]
      key = listing["ListingKey"]
      return [] unless resource && key && resource.property("ResourceRecordKey")
      return history_cache[key.to_s] if history_cache.key?(key.to_s)

      query = resource.query.eq(ResourceRecordKey: key).limit(200)
      fetch_results(query, all: true, max: 2000)[:records]
    rescue ResoTransport::RequestError
      []
    end

    def history_cache = (@history_cache ||= {})

    # Look up the change history of many listings in a few requests (20 listings each)
    # rather than one request per listing; fetch_history then reads from the cache.
    # A batch the server rejects is left uncached, so those listings are looked up one by one.
    def prefetch_history(listings)
      resource = client.resources["HistoryTransactional"]
      return unless resource && resource.property("ResourceRecordKey")

      keys = listings.filter_map { |l| l["ListingKey"]&.to_s }.reject(&:empty?).uniq - history_cache.keys
      keys.each_slice(20) do |batch|
        filter = batch.map { |k| "ResourceRecordKey eq '#{k.gsub("'", "''")}'" }.join(" or ")
        query = resource.query.set_query_params("$filter" => filter).limit(200)
        records = fetch_results(query, all: true, max: 2000 * batch.size)[:records]
        found = records.group_by { |r| r["ResourceRecordKey"].to_s }
        batch.each { |k| history_cache[k] = found[k] || [] }
      rescue ResoTransport::RequestError
        next
      end
    end

    # Shared by photos and details: find the listing, build the page, save it, open it
    def listing_page(args, command:)
      id = nil
      output = nil
      open_page = ENV["RESO_CLI_NO_OPEN"].to_s.empty?
      until args.empty?
        arg = args.shift
        case arg
        when "--no-open" then open_page = false
        when "--output"
          output = args.shift
          abort "Missing value for --output" unless output
        else
          abort "Unexpected argument: #{arg}" if id
          id = arg
        end
      end
      abort "Usage: reso_cli #{command} LISTING_ID [--output FILE.html] [--no-open]  (MLS number or ListingKey)" unless id

      listing = find_listing_with_media(id)
      abort "No listing found with MLS number or ListingKey '#{id}' on #{active_mls_name}." unless listing

      photos = Slideshow.photos(listing["Media"])
      name = "#{command}-#{(listing['ListingId'] || id).to_s.gsub(/[^\w.-]/, '_')}.html"
      path = ResoCli.user_path(output || File.join(CACHE_DIR, command, name))
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, yield(listing, photos))

      opened = open_page && open_in_browser(path)
      result = { listing_id: listing["ListingId"], address: Slideshow.address(listing), photos: photos.size, saved: path, opened: opened }
      if command == "details"
        result[:fields] = listing.count { |k, v| k != "Media" && !DetailPage.empty?(v) }
        result[:history_events] = @history[:events].size
        result[:history_source] = @history[:source] == :transactions ? "HistoryTransactional" : "listing record (feed has no change history)"
      end
      result[:note] = "Photo links from this MLS may expire; run this command again if photos stop loading." if photos.any?
      result[:note] = "This listing has no photos." if photos.empty?
      puts JSON.pretty_generate(result)
    end

    # Run the block against a named MLS instead of the active one (config and client swapped temporarily)
    def with_mls(query)
      name = find_mls_name(query)
      abort "No MLS named '#{query}'. Available: #{mls_entries.keys.join(', ')}" unless name

      saved = [@config, @client, @mls_override]
      @config = symbolize(mls_entries[name])
      @client = nil
      @mls_override = name
      yield name
    ensure
      @config, @client, @mls_override = saved if saved
    end

    # Parse "--mls A --mls B" (exactly two) out of args; returns [a, b]
    def two_mls(args)
      names = []
      while (i = args.index("--mls"))
        _, value = args.slice!(i, 2)
        abort "Missing value for --mls" unless value
        names << value
      end
      abort "Give exactly two MLSs to compare, e.g. --mls CDL --mls CRMLS (see 'reso_cli mls')" unless names.size == 2

      names
    end

    # Compare one listing between two MLS connections, field by field, as a web page
    def cmd_compare(args)
      a_query, b_query = two_mls(args)
      id = nil
      output = nil
      open_page = ENV["RESO_CLI_NO_OPEN"].to_s.empty?
      until args.empty?
        arg = args.shift
        case arg
        when "--no-open" then open_page = false
        when "--output"
          output = args.shift
          abort "Missing value for --output" unless output
        else
          abort "Unexpected argument: #{arg}" if id
          id = arg
        end
      end
      abort "Usage: reso_cli compare LISTING_ID --mls A --mls B [--output FILE.html] [--no-open]" unless id

      a_name = b_name = nil
      a = with_mls(a_query) { |n| a_name = n; find_listing_with_media(id) } || {}
      b = with_mls(b_query) { |n| b_name = n; find_listing_with_media(id) } || {}
      abort "Listing '#{id}' wasn't found in #{a_name} or #{b_name}." if a.empty? && b.empty?

      safe = ->(s) { s.to_s.gsub(/[^\w.-]/, "_") }
      path = ResoCli.user_path(output || File.join(CACHE_DIR, "compare", "compare-#{safe.(id)}-#{safe.(a_name)}-vs-#{safe.(b_name)}.html"))
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, ComparePage.html(a_name, a, b_name, b))

      counts = Compare.summary(Compare.compare(a, b))
      result = { listing_id: id, a: a_name, b: b_name }
      result[:missing] = [a.empty? ? a_name : nil, b.empty? ? b_name : nil].compact if a.empty? || b.empty?
      result[:counts] = counts.transform_keys { |k| k.to_s }
      result[:photos] = { a_name => Slideshow.photos(a["Media"]).size, b_name => Slideshow.photos(b["Media"]).size }
      result[:saved] = path
      result[:opened] = open_page && open_in_browser(path)
      puts JSON.pretty_generate(result)
    end

    MLS_REPORT_MAX = 25

    # Run the same listing query on two MLS connections, time each round trip, and write an
    # HTML report: the prompt, each MLS's exact query URL and time, which was faster, and a
    # red/green diff of every listing the baseline (first --mls) returned.
    def cmd_mls_report(args)
      a_query, b_query = two_mls(args)
      take = lambda do |flag|
        i = args.index(flag)
        next nil unless i

        _, value = args.slice!(i, 2)
        abort "Missing value for #{flag}" unless value
        value
      end
      prompt = take.("--prompt")
      open_page = ENV["RESO_CLI_NO_OPEN"].to_s.empty?
      open_page = false if args.delete("--no-open")
      make_pdf = !args.delete("--no-pdf")
      options = parse_query_options(["Property", *args])
      options.delete(:resource)
      output = options.delete(:output)
      abort "mls-report compares a handful of listings: use --top N (1-#{MLS_REPORT_MAX}), not --all" if options[:all]
      options[:top] ||= 5
      abort "--top must be between 1 and #{MLS_REPORT_MAX}" unless (1..MLS_REPORT_MAX).cover?(options[:top])
      options[:orderby] ||= "ModificationTimestamp desc"
      options[:expand] = Array(options[:expand]) | ["Media"]
      abort "Add search filters, e.g. --eq City=Irvine, so both MLSs are asked for the same listings" if options[:filter].nil? && %i[eq ne gt ge lt le].all? { |op| options[op].empty? }

      runs = []
      records = {}
      [a_query, b_query].each do |q|
        with_mls(q) do |name|
          resource = resolve_resource("Property")   # loads metadata first, so it isn't timed
          client.authentication.ensure_valid_access! # signs in first, so it isn't timed
          query = build_query(resource, options)
          url = client.connection.build_url(resource.url, query.send(:compile_params)).to_s
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          found = query.results
          ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
          runs << { name: name, url: url, ms: ms, count: found.size }
          records[name] = found
        end
      end

      a_name, b_name = runs.map { |r| r[:name] }
      want = options[:top]
      b_by_id = records[b_name].to_h { |r| [r["ListingId"].to_s, r] }

      # Only listings both MLSs have are diffed. The baseline's own results come first; any the other
      # MLS doesn't have (looked up there by MLS number) are skipped, and the baseline's next
      # matches fill their places. These extra lookups aren't timed.
      pairs = []
      skipped = []
      seen = {}
      take = lambda do |candidates|
        fresh = candidates.reject { |r| seen[r["ListingId"].to_s] }
        fresh.each { |r| seen[r["ListingId"].to_s] = true }
        missing = fresh.map { |r| r["ListingId"].to_s }.reject { |id| b_by_id.key?(id) }
        b_by_id.merge!(mls_report_lookup(b_query, missing)) if missing.any?
        fresh.each do |rec|
          break if pairs.size >= want

          id = rec["ListingId"].to_s
          if b_by_id[id]
            pairs << { id: id, a: rec, b: b_by_id[id] }
          else
            skipped << id
          end
        end
      end
      take.(records[a_name])
      if pairs.size < want && records[a_name].size >= want
        more = options.merge(top: [want * 4, MLS_REPORT_MAX * 4].min)
        candidates = with_mls(a_query) { fetch_results(build_query(resolve_resource("Property"), more))[:records] }
        take.(candidates)
      end
      extra_b = records[b_name].map { |r| r["ListingId"].to_s } - records[a_name].map { |r| r["ListingId"].to_s }

      prompt ||= "Compare #{a_name} and #{b_name}: the #{want} listings matching #{mls_report_filters(options)}, ordered by #{options[:orderby]}"
      safe = ->(s) { s.to_s.gsub(/[^\w.-]/, "_") }
      stamp = Time.now.strftime("%Y%m%d-%H%M%S")
      path = ResoCli.user_path(output || File.join(CACHE_DIR, "mls-reports", "mls-report-#{safe.(a_name)}-vs-#{safe.(b_name)}-#{stamp}.html"))
      path = "#{path}.html" unless path.end_with?(".html")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, MlsReport.html(prompt: prompt, runs: runs, pairs: pairs, extra_b: extra_b, skipped: skipped, wanted: want))
      pdf = make_pdf ? ResoCli.print_pdf(path, path.sub(/\.html\z/, ".pdf")) : nil

      a_ms, b_ms = runs.map { |r| r[:ms] }
      result = {
        report: path,
        queries: runs.map { |r| { mls: r[:name], url: r[:url], ms: r[:ms], listings: r[:count] } },
        faster: a_ms == b_ms ? nil : (a_ms < b_ms ? a_name : b_name),
        diff_ms: (a_ms - b_ms).abs,
        listings: pairs.map do |p|
          counts = Compare.summary(Compare.compare(p[:a], p[:b]))
          { listing_id: p[:id], different: counts[:different], only_a: counts[:only_a], only_b: counts[:only_b], format: counts[:format] }
        end
      }
      result[:skipped_not_in_b] = skipped if skipped.any?
      result[:note] = "Only #{pairs.size} of the #{want} listings asked for are in both MLSs." if pairs.size < want
      result[:only_in_b_results] = extra_b if extra_b.any?
      if make_pdf
        result[:pdf] = pdf
        result[:pdf_note] = ResoCli.chrome_path ? "The PDF couldn't be made." : "No PDF: install Google Chrome (or set RESO_CLI_CHROME) to get one." unless pdf
      end
      result[:opened] = open_page && open_in_browser(path)
      puts JSON.pretty_generate(result)
    end

    # Listings by MLS number from another MLS connection, with Media, keyed by ListingId (batches of 20)
    def mls_report_lookup(mls_query, ids)
      found = {}
      with_mls(mls_query) do
        resource = resolve_resource("Property")
        ids.each_slice(20) do |batch|
          query = build_query(resource, { eq: { "ListingId" => batch }, ne: {}, gt: {}, ge: {}, lt: {}, le: {},
                                          top: batch.size, expand: ["Media"] })
          with_retries { query.results }.each { |r| found[r["ListingId"].to_s] = r }
        end
      end
      found
    end

    # The search filters as one line, e.g. "City eq Irvine, ListPrice ge 500000"
    def mls_report_filters(options)
      return options[:filter] if options[:filter]

      %i[eq ne gt ge lt le].flat_map do |op|
        options[op].map { |f, v| Array(v).map { |one| "#{f} #{op} #{one}" }.join(op == :eq ? " or " : " and ") }
      end.join(", ")
    end

    # -- Settings (non-secret preferences, next to the MLS config) --

    def settings_path
      File.join(File.dirname(config_path), "settings.yml")
    end

    def settings
      return {} unless File.exist?(settings_path)

      YAML.safe_load_file(settings_path) || {}
    end

    def save_settings(data)
      FileUtils.mkdir_p(File.dirname(settings_path))
      File.write(settings_path, YAML.dump(data))
    end

    # reso_cli settings                       show settings
    # reso_cli settings drive-folder PATH     set the folder reports are copied to
    def cmd_settings(args)
      key = args.shift
      case key
      when nil
        puts JSON.pretty_generate(settings.merge("file" => settings_path))
      when "drive-folder"
        value = args.shift
        abort "Usage: reso_cli settings drive-folder PATH  (a folder inside your Google Drive for desktop folder)" unless value
        folder = ResoCli.user_path(value)
        created = !Dir.exist?(folder)
        if created
          abort "The folder above it doesn't exist: #{File.dirname(folder)}" unless Dir.exist?(File.dirname(folder))
          FileUtils.mkdir_p(folder)
        end
        data = settings.merge("drive_folder" => folder)
        save_settings(data)
        result = { drive_folder: folder, created: created }
        result[:note] = "This folder isn't inside Google Drive for desktop (~/Library/CloudStorage/GoogleDrive-…), so copies won't sync to Drive." unless folder.include?("/CloudStorage/GoogleDrive-")
        puts JSON.pretty_generate(result)
      else
        abort "Unknown setting: #{key}. Available: drive-folder"
      end
    end

    # -- Feedback (star the repo, or comment on the "MLSs where this is working" discussion) --

    # reso_cli feedback [status]      whether to offer it, and how it would be sent
    # reso_cli feedback star          star the repo (with gh), or open the page to click Star
    # reso_cli feedback comment TEXT  post TEXT on the discussion (with gh), or copy it and open the page
    # reso_cli feedback off           don't offer it again (also: done)
    # reso_cli feedback on            offer it again after the next successful setup
    def cmd_feedback(args)
      case (action = args.shift)
      when nil, "status"
        puts JSON.pretty_generate(
          offer: settings["feedback"] != "off",
          github_cli: Feedback.github_cli_status,
          repo_url: Feedback::REPO_URL,
          discussion_url: Feedback::DISCUSSION_URL
        )
      when "off", "done", "on"
        save_settings(settings.merge("feedback" => action == "on" ? "on" : "off"))
        puts JSON.pretty_generate(offer: action == "on")
      when "star"
        puts JSON.pretty_generate(feedback_star)
      when "comment"
        text = args.join(" ").strip
        abort "Usage: reso_cli feedback comment TEXT" if text.empty?
        abort "That comment is too long (#{text.length} characters; the limit is #{Feedback::MAX_COMMENT})." if text.length > Feedback::MAX_COMMENT
        puts JSON.pretty_generate(feedback_comment(text))
      else
        abort "Usage: reso_cli feedback [status|star|comment TEXT|off|on]"
      end
    end

    def feedback_star
      if Feedback.github_cli_status == "signed_in"
        ok, error = Feedback.star_with_gh
        return { starred: true, url: Feedback::REPO_URL } if ok
      end
      result = { starred: false, url: Feedback::REPO_URL, opened: feedback_open(Feedback::REPO_URL),
                 next: "Click ★ Star at the top right of the page (you may need to sign in to GitHub first)." }
      result[:github_cli_error] = error if error
      result
    end

    def feedback_comment(text)
      if Feedback.github_cli_status == "signed_in"
        url, error = Feedback.comment_with_gh(text)
        return { posted: true, url: url } if url
      end
      copied = Feedback.copy_to_clipboard(text)
      result = { posted: false, url: Feedback::DISCUSSION_URL, copied_to_clipboard: copied,
                 opened: feedback_open(Feedback::DISCUSSION_URL),
                 next: copied ? "Paste the comment into the box at the bottom of the page and click Comment (sign in to GitHub first if needed)." :
                                "Copy the comment, paste it into the box at the bottom of the page and click Comment (sign in to GitHub first if needed)." }
      result[:github_cli_error] = error if error
      result
    end

    def feedback_open(url)
      ENV["RESO_CLI_NO_OPEN"].to_s.empty? ? open_in_browser(url) : false
    end

    # -- Debug mode --

    # On when `reso_cli debug on` was run; RESO_CLI_DEBUG=1 or 0 overrides it for one command
    def debug_on?
      env = ENV["RESO_CLI_DEBUG"].to_s.strip.downcase
      return %w[1 on true yes].include?(env) unless env.empty?

      settings["debug"] == true
    rescue StandardError
      false
    end

    # reso_cli debug [on|off|status]
    def cmd_debug(args)
      case (value = args.shift)
      when "on", "off"
        save_settings(settings.merge("debug" => value == "on"))
      when nil, "status"
        nil
      else
        abort "Usage: reso_cli debug [on|off|status]"
      end
      on = debug_on?
      result = { debug: on }
      result[:note] = "Each command that contacts an MLS server now prints a debug report on stderr." if value == "on"
      result[:overridden_by] = "RESO_CLI_DEBUG" unless ENV["RESO_CLI_DEBUG"].to_s.strip.empty?
      puts JSON.pretty_generate(result)
    end

    # The debug report goes to the real stderr, after everything the command printed
    def print_debug_report
      $stdout.flush
      entries = (mls_entries(require_any: false) rescue {}) || {}
      names = entries.each_with_object({}) do |(name, entry), map|
        host = URI(entry["endpoint"] || entry[:endpoint]).host rescue nil
        map[host] ||= name if host
      end
      report = Debug.report(names: names, active: (active_mls_name_or_nil rescue nil))
      $stderr.puts("\n#{report}") if report
    rescue StandardError => e
      $stderr.puts("(reso_cli debug report failed: #{e.class}: #{e.message})")
    end

    # Copy a report's PDF (default: the newest MLS comparison report) into the Drive folder.
    # Drive displays PDFs but shows HTML as code, so the PDF is what's shared.
    # Only the files are copied; their contents are never printed.
    #   --with-html   also copy the HTML      --html-only   copy just the HTML
    def cmd_copy_report(args)
      to = nil
      if (i = args.index("--to"))
        _, to = args.slice!(i, 2)
        abort "Missing value for --to" unless to
      end
      with_html = !args.delete("--with-html").nil?
      html_only = !args.delete("--html-only").nil?
      args.delete("--pdf-only") # the default now; still accepted
      abort "Use --with-html or --html-only, not both" if with_html && html_only
      source = args.shift || "latest"
      abort "Unexpected argument: #{args.first}" if args.any?

      if source == "latest"
        reports = Dir.glob(File.join(CACHE_DIR, "mls-reports", "*.html")).reject { |f| f.end_with?(".print.html") }
        abort "No MLS comparison reports yet. Make one with 'reso_cli mls-report'." if reports.empty?
        source = reports.max_by { |f| File.mtime(f) }
      else
        source = ResoCli.user_path(source)
        abort "No such file: #{source}" unless File.file?(source)
      end

      folder = to ? ResoCli.user_path(to) : settings["drive_folder"]
      abort "No Drive folder set. Set one with: reso_cli settings drive-folder PATH" unless folder
      abort "The Drive folder doesn't exist: #{folder}" unless Dir.exist?(folder)

      # The report and its PDF (same name, .pdf), in whichever combination was asked for
      base = source.sub(/\.(html|pdf)\z/i, "")
      html = File.file?("#{base}.html") ? "#{base}.html" : nil
      pdf = File.file?("#{base}.pdf") ? "#{base}.pdf" : nil
      html = source if html.nil? && !source.match?(/\.pdf\z/i)
      files = if html_only then [html]
              elsif with_html then [html, pdf]
              else [pdf]
              end.compact
      if files.empty?
        abort "This report has no PDF. Make it again with mls-report (it needs Google Chrome), or copy the HTML with --html-only." unless html_only
        abort "Nothing to copy"
      end

      copied = files.map do |file|
        dest = File.join(folder, File.basename(file))
        n = 2
        while File.exist?(dest)
          dest = File.join(folder, "#{File.basename(file, '.*')}-#{n}#{File.extname(file)}")
          n += 1
        end
        FileUtils.cp(file, dest)
        { from: file, to: dest, bytes: File.size(dest) }
      end
      result = { folder: folder, copied: copied }
      result[:note] = "No PDF for this report, so only the HTML was copied. Google Drive shows HTML as code, not as a page." if with_html && pdf.nil?
      puts JSON.pretty_generate(result)
    end

    # Compare many listings between two MLS connections and write a Markdown report
    def cmd_compare_report(args)
      a_query, b_query = two_mls(args)
      take = lambda do |flag|
        i = args.index(flag)
        return nil unless i

        _, value = args.slice!(i, 2)
        abort "Missing value for #{flag}" unless value
        value
      end
      ids_arg = take.("--ids")
      ids_file = take.("--ids-file")
      output = take.("--output")
      save_data = take.("--save-data")
      max = (take.("--max") || 2000).to_i
      lookup_limit = (take.("--lookup-limit") || 200).to_i
      abort "--max needs a positive number" unless max.positive?

      ids = nil
      ids = ids_arg.split(/[\s,]+/).reject(&:empty?) if ids_arg
      if ids_file
        path = ResoCli.user_path(ids_file)
        abort "File not found: #{path}" unless File.exist?(path)
        ids = (ids || []) + File.read(path).split(/[\s,]+/).reject(&:empty?)
      end
      options = parse_query_options(["Property", *args])
      options.delete(:resource)
      has_filters = %i[eq ne gt ge lt le].any? { |k| options[k].any? } || options[:filter]
      unless ids || has_filters
        abort "Say which listings to compare: search filters (e.g. --eq City=Irvine --eq StandardStatus=Active), --ids ID1,ID2, or --ids-file FILE"
      end
      abort "Use either --ids/--ids-file or search filters, not both" if ids && has_filters
      options[:top] ||= 200

      pull = lambda do |mls|
        with_mls(mls) do |name|
          warn "Fetching listings from #{name}..."
          resource = resolve_resource("Property")
          records, capped = ids ? fetch_by_ids(resource, ids) : fetch_query(resource, options, max)
          [name, records, capped, config[:endpoint], Time.now]
        end
      end
      a_name, a_records, a_capped, a_endpoint, a_pulled = pull.(a_query)
      b_name, b_records, b_capped, b_endpoint, b_pulled = pull.(b_query)

      a_ids = a_records.map { |r| r["ListingId"].to_s }
      b_ids = b_records.map { |r| r["ListingId"].to_s }
      lookup = lambda do |mls, wanted|
        found = {}
        with_mls(mls) do |name|
          warn "Looking up #{[wanted.size, lookup_limit].min} listing(s) missing from the other feed in #{name}..." if wanted.any?
          resource = resolve_resource("Property")
          wanted.first(lookup_limit).each do |id|
            found[id] = with_retries { resource.query.eq(ListingId: id).limit(1).results.first }
          end
        end
        found
      end
      lookups_in_b = lookup.(b_query, a_ids - b_ids)
      lookups_in_a = lookup.(a_query, b_ids - a_ids)

      selection = if ids
                    "#{ids.size} MLS numbers given with --ids/--ids-file"
                  else
                    parts = %i[eq ne gt ge lt le].flat_map do |op|
                      options[op].map do |f, v|
                        joiner = op == :eq ? " or " : " and "
                        Array(v).map { |one| "#{f} #{op} #{one}" }.join(joiner)
                      end
                    end
                    parts << "filter: #{options[:filter]}" if options[:filter]
                    "every listing matching #{parts.join(', ')}"
                  end
      meta = {
        generated_at: Time.now, a_pulled_at: a_pulled, b_pulled_at: b_pulled, a_endpoint: a_endpoint, b_endpoint: b_endpoint,
        selection: selection, filters: options[:eq].transform_values { |v| v.is_a?(Array) ? v.map(&:to_s) : v.to_s }, max: max, capped: a_capped || b_capped,
        requested_ids: ids
      }
      report = CompareReport.build(a_name: a_name, b_name: b_name, a_records: a_records, b_records: b_records,
                                   lookups_in_a: lookups_in_a, lookups_in_b: lookups_in_b, meta: meta)

      safe = ->(str) { str.to_s.gsub(/[^\w.-]/, "_") }
      path = ResoCli.user_path(output || "compare-report-#{safe.(a_name)}-vs-#{safe.(b_name)}-#{Time.now.strftime('%Y%m%d-%H%M')}.md")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, report + "\n")
      if save_data
        dir = ResoCli.user_path(save_data)
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "#{safe.(a_name)}.json"), JSON.pretty_generate(a_records))
        File.write(File.join(dir, "#{safe.(b_name)}.json"), JSON.pretty_generate(b_records))
      end

      puts JSON.pretty_generate(
        report: path, a: a_name, b: b_name, a_listings: a_records.size, b_listings: b_records.size,
        matched: (a_ids & b_ids).size, only_in_a: (a_ids - b_ids).size, only_in_b: (b_ids - a_ids).size,
        capped: meta[:capped], data: save_data ? ResoCli.user_path(save_data) : nil
      )
    end

    def fetch_query(resource, options, max)
      fetched = fetch_results(build_query(resource, options), all: true, max: max)
      [fetched[:records], fetched[:hit_max]]
    end

    # Fetch listings by MLS number, in batches of OR'd ListingId filters
    def fetch_by_ids(resource, ids)
      records = []
      ids.uniq.each_slice(40) do |batch|
        filter = batch.map { |id| "ListingId eq '#{id.gsub("'", "''")}'" }.join(" or ")
        query = resource.query.set_query_params("$filter" => filter).limit(200)
        records.concat(fetch_results(query, all: true, max: 10_000)[:records])
      end
      [records, false]
    end

    # Comparable sales for a listing, as a web page with a value range, map and ranked table
    def cmd_comps(args)
      take = lambda do |flag|
        i = args.index(flag)
        return nil unless i

        _, value = args.slice!(i, 2)
        abort "Missing value for #{flag}" unless value
        value
      end
      months = (take.("--months") || 6).to_i
      radius = (take.("--radius") || 1).to_f
      max = (take.("--max") || 10).to_i
      output = take.("--output")
      open_page = ENV["RESO_CLI_NO_OPEN"].to_s.empty?
      open_page = false if args.delete("--no-open")
      details = !args.delete("--no-details")
      abort "--months, --radius and --max must be positive" unless months.positive? && radius.positive? && max.positive?
      id = args.shift
      abort "Unexpected argument: #{args.first}" if args.any?
      abort "Usage: reso_cli comps LISTING_ID [--months 6] [--radius 1] [--max 10] [--output FILE.html] [--no-open] [--no-details]" unless id

      subject = find_listing_with_media(id)
      abort "No listing found with MLS number or ListingKey '#{id}' on #{active_mls_name}." unless subject

      resource = resolve_resource("Property")
      # Ask only for the fields comps uses (those this MLS has); fall back to whole records
      # if the server rejects $select
      fields = Comps::FIELDS.select { |f| resource.property(f) }
      search = lambda do |m, r|
        options = Comps.criteria(subject, months: m, radius: r).merge(top: 200)
        candidates = begin
          fetch_results(build_query(resource, options.merge(select: fields)), all: true, max: 1000)[:records]
        rescue ResoTransport::RequestError => e
          raise unless e.response.is_a?(Hash) && e.response[:status] == 400

          fetch_results(build_query(resource, options), all: true, max: 1000)[:records]
        end
        Comps.rank(subject, candidates, radius: r, months: m, max: max)
      end
      comps = search.(months, radius)
      widened = false
      if comps.size < 3
        months *= 2
        radius *= 2
        comps = search.(months, radius)
        widened = true
      end

      with_media = listings_with_media(resource, comps.map { |c| c.record["ListingId"].to_s })
      photo_for = { subject["ListingId"].to_s => Slideshow.photos(subject["Media"]).first&.dig("url") }
      with_media.each { |lid, r| photo_for[lid] = Slideshow.photos(r["Media"]).first&.dig("url") }
      estimate = Comps.estimate(subject, comps)

      safe = ->(str) { str.to_s.gsub(/[^\w.-]/, "_") }
      path = ResoCli.user_path(output || File.join(CACHE_DIR, "comps", "comps-#{safe.(active_mls_name)}-#{safe.(subject['ListingId'] || id)}.html"))
      FileUtils.mkdir_p(File.dirname(path))

      # A details page for the subject and each comp, linked from the comps page
      detail_for = {}
      if details
        listings = [subject] + comps.map do |c|
          listing = with_media[c.record["ListingId"].to_s] || full_listing(resource, c.record)
          listing["Media"] ||= fetch_media(listing)
          listing
        end
        prefetch_history(listings)
        listings.each do |listing|
          page = write_detail_page(listing)
          detail_for[listing["ListingId"].to_s] = Pathname.new(page).relative_path_from(File.dirname(path)).to_s
        end
      end

      File.write(path, CompsPage.html(subject, comps, estimate: estimate, photo_for: photo_for, mls_name: active_mls_name,
                                                      months: months, radius: radius, widened: widened, detail_for: detail_for))

      result = {
        listing_id: subject["ListingId"], address: Slideshow.address(subject), comps: comps.size,
        months: months, radius_miles: radius, widened: widened
      }
      if estimate
        result[:median_price_per_sqft] = estimate[:median_ppsf].round
        result[:value_range] = [estimate[:low], estimate[:high]] if estimate[:low]
      end
      result[:detail_pages] = detail_for.size if details
      result[:saved] = path
      result[:opened] = open_page && open_in_browser(path)
      puts JSON.pretty_generate(result)
    end

    # A comp's whole record, for its details page, when the batch lookup didn't return it
    # (the comps search itself asks only for the fields comps uses)
    def full_listing(resource, record)
      id = record["ListingId"].to_s
      found = with_retries { resource.query.eq(ListingId: id).limit(1).results.first } unless id.empty?
      found || record.dup
    rescue ResoTransport::RequestError
      record.dup
    end

    # Full records with Media expanded, keyed by ListingId, fetched in batches.
    # Returns what it got so far if the server rejects the request (e.g. no $expand support).
    def listings_with_media(resource, ids)
      found = {}
      ids.each_slice(20) do |batch|
        filter = batch.map { |i| "ListingId eq '#{i.gsub("'", "''")}'" }.join(" or ")
        records = with_retries { resource.query.set_query_params("$filter" => filter).expand("Media").limit(50).results }
        records.each { |r| found[r["ListingId"].to_s] = r }
      end
      found
    rescue ResoTransport::RequestError
      found
    end

    # Write a listing's details page to the cache (where `details` saves it) and return its path
    def write_detail_page(listing)
      history = listing_history(listing)
      name = "details-#{listing['ListingId'].to_s.gsub(/[^\w.-]/, '_')}.html"
      path = File.join(CACHE_DIR, "details", name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, DetailPage.html(listing, Slideshow.photos(listing["Media"]), mls_name: active_mls_name, history: history))
      path
    end

    # Look a listing up by MLS number (ListingId), then by ListingKey, with its Media expanded
    def find_listing_with_media(id)
      resource = resolve_resource("Property")
      %w[ListingId ListingKey].each do |field|
        next unless resource.property(field)

        found = with_retries { resource.query.eq(field.to_sym => id).limit(1).expand("Media").results.first }
        next unless found

        found["Media"] ||= fetch_media(found) # some servers don't support $expand=Media
        return found
      end
      nil
    end

    def fetch_media(listing)
      media = client.resources["Media"]
      key = listing["ListingKey"]
      return [] unless media && key && media.property("ResourceRecordKey")

      with_retries { media.query.eq(ResourceRecordKey: key).limit(200).results }
    rescue ResoTransport::RequestError
      []
    end

    def open_in_browser(path)
      opener = if RUBY_PLATFORM.include?("darwin") then "open"
               elsif File.exist?("/proc/version") && File.read("/proc/version").match?(/microsoft/i) then "wslview"
               else "xdg-open"
               end
      system(opener, path, out: File::NULL, err: File::NULL) ? true : false
    rescue SystemCallError
      false
    end

    # Show the auth settings in a Postman collection (never prints secrets)
    def cmd_postman(args)
      path = args.first
      abort "Usage: reso_cli postman FILE" unless path

      collection = Postman.new(path)
      puts JSON.pretty_generate(collection: collection.collection_name, auths: collection.auths.map(&:summary))
    end

    def cmd_resources(_args)
      resources = client.resources
      output = resources.map do |name, resource|
        entry = { name: name }
        entry[:localizations] = resource.localizations.keys if resource.localizations.any?
        entry
      end
      puts JSON.pretty_generate(output)
    end

    def cmd_fields(args)
      resource_name = args.shift
      abort "Usage: reso_cli fields RESOURCE [--match PATTERN]" unless resource_name

      pattern = nil
      if args[0] == "--match" && args[1]
        pattern = Regexp.new(args[1], Regexp::IGNORECASE)
      end

      resource = resolve_resource(resource_name)
      fields = resource.properties.map do |prop|
        { name: prop.name, type: prop.data_type }
      end

      fields.select! { |f| f[:name].match?(pattern) } if pattern

      puts JSON.pretty_generate(fields)
    end

    def cmd_search(args)
      options = parse_query_options(args)
      resource_name = options.delete(:resource)
      abort "Usage: reso_cli search RESOURCE [options]" unless resource_name

      resource = resolve_resource(resource_name)
      query = build_query(resource, options)

      fetched = fetch_results(query, all: options[:all], max: options[:max] || DEFAULT_MAX_RECORDS)

      if options[:output]
        puts JSON.pretty_generate(save_summary(options[:output], fetched))
      else
        records, omitted = options[:include_protected] ? [fetched[:records], []] : ResoCli.without_protected(fetched[:records])
        output = { count: records.length, results: records }
        output[:next_link] = fetched[:next_link] if fetched[:next_link]
        output[:note] = "Stopped at the --max limit of #{fetched[:max]} records" if fetched[:hit_max]
        output[:protected_fields_omitted] = omitted if omitted.any?
        puts JSON.pretty_generate(output)
      end
    end

    # Run a query and return its records. With all: true, follow @odata.nextLink pages
    # until there are no more or `max` records have been fetched.
    def fetch_results(query, all: false, max: DEFAULT_MAX_RECORDS)
      records = with_retries { query.results }
      next_link = query.next_link
      hit_max = false

      if all
        while next_link
          if records.length >= max
            hit_max = true
            break
          end
          warn "Fetched #{records.length} records so far..."
          link = next_link
          parsed = with_retries("the next page") { query.handle_response(query.resource.get_next_link_results(link)) }
          records.concat(query.resource.parse(Array(parsed["value"])))
          next_link = parsed["@odata.nextLink"]
        end
        if records.length > max
          records = records.first(max)
          hit_max = true
        end
      end

      { records: records, next_link: next_link, hit_max: hit_max, max: max }
    end

    # Write records to FILE (CSV if it ends in .csv, otherwise JSON) and describe what was saved
    def save_summary(file, fetched)
      path = write_records(file, fetched[:records])
      summary = { saved: path, format: File.extname(path).casecmp?(".csv") ? "csv" : "json", count: fetched[:records].length }
      if fetched[:hit_max]
        summary[:note] = "Stopped at the --max limit of #{fetched[:max]} records; more matches exist. Raise --max to save more."
      elsif fetched[:next_link]
        summary[:note] = "More matching records exist. Add --all to save every page."
      end
      summary
    end

    def write_records(file, records)
      path = ResoCli.user_path(file)
      FileUtils.mkdir_p(File.dirname(path))
      if File.extname(path).casecmp?(".csv")
        File.write(path, records_to_csv(records))
      else
        File.write(path, JSON.pretty_generate(records) + "\n")
      end
      path
    end

    # One row per record, one column per field (the union of all records' fields, in first-seen order).
    # Lists and nested objects (e.g. Media) are written as JSON text in their cell.
    def records_to_csv(records)
      columns = records.each_with_object([]) { |r, cols| r.each_key { |k| cols << k unless cols.include?(k) } }
      CSV.generate do |csv|
        csv << columns
        records.each do |r|
          csv << columns.map do |c|
            v = r[c]
            v.is_a?(Hash) || v.is_a?(Array) ? v.to_json : v
          end
        end
      end
    end

    def cmd_get(args)
      resource_name = args.shift
      key = args.shift
      abort "Usage: reso_cli get RESOURCE KEY [--select FIELD1,FIELD2] [--output FILE] [--include-protected]" unless resource_name && key

      select_fields = nil
      output_file = nil
      include_protected = false
      until args.empty?
        if args.first == "--include-protected"
          args.shift
          include_protected = true
          next
        end
        flag, val = args.shift(2)
        abort "Missing value for #{flag}" unless val
        case flag
        when "--select" then select_fields = val
        when "--output" then output_file = val
        else abort "Unknown option for get: #{flag}"
        end
      end

      resource = resolve_resource(resource_name)

      # A direct lookup by key can't carry a $filter, so with standing filters, search by key instead
      if MlsFilters.applicable(resource).any? && (pk = resource.entity_type.primary_key)
        pk_type = resource.property(pk)&.data_type
        literal = pk_type.nil? || pk_type == "Edm.String" ? "'#{key.gsub("'", "''")}'" : key
        query = resource.query.set_query_params("$filter" => "#{pk} eq #{literal}").limit(1)
        query = query.select(*select_fields.split(",")) if select_fields
        parsed = with_retries { query.handle_response(query.response) }["value"]&.first
        abort "No #{resource_name} with #{pk} #{key} matches this MLS's standing filters (see 'reso_cli filter list')." unless parsed
        print_get_result(resource, parsed, output_file, include_protected)
        return
      end

      url = "#{resource.url}('#{key}')"
      url += "?$select=#{select_fields}" if select_fields

      response = with_retries do
        r = client.connection.get(url) { |req| req.headers["Accept"] = "application/json" }
        raise ResoTransport::RequestError.new(nil, r, resource_name) if RETRYABLE_STATUSES.include?(r.status)
        r
      end

      unless response.success?
        abort "Error: Received #{response.status} for #{resource_name}('#{key}')"
      end

      parsed = JSON.parse(response.body)
      print_get_result(resource, parsed, output_file, include_protected)
    end

    def print_get_result(resource, parsed, output_file, include_protected)
      resource.entity_type.parse(parsed)

      if output_file
        puts JSON.pretty_generate(save_summary(output_file, { records: [parsed], next_link: nil, hit_max: false }))
      elsif include_protected
        puts JSON.pretty_generate(parsed)
      else
        (record,), omitted = ResoCli.without_protected([parsed])
        record["protected_fields_omitted"] = omitted if omitted.any?
        puts JSON.pretty_generate(record)
      end
    end

    def cmd_count(args)
      options = parse_query_options(args)
      resource_name = options.delete(:resource)
      abort "Usage: reso_cli count RESOURCE [options]" unless resource_name
      abort "--output, --all and --max only work with search" if options[:output] || options[:all] || options[:max]

      resource = resolve_resource(resource_name)
      query = build_query(resource, options)

      total = with_retries { query.count }
      puts JSON.generate({ count: total })
    end

    def cmd_help
      puts <<~HELP
        reso_cli - Query the local MLS via RESO Web API

        Usage: reso_cli COMMAND [options]

        Commands:
          resources                     List available resources
          fields RESOURCE               List fields for a resource
          search RESOURCE [options]     Search records
          get RESOURCE KEY              Get a single record by key
          count RESOURCE [options]      Count matching records
          mls                           List configured MLSs (marks the active one)
          use NAME                      Switch the active MLS
          add NAME [options]            Add an MLS connection (run 'reso_cli add --help')
          remove NAME                   Remove an MLS connection
          rename OLD NEW                Rename an MLS connection (endpoint and credentials unchanged)
          filter [list|add|remove|clear|test|values] [--mls NAME]
                                        Standing OData filters ANDed into every query to an MLS, e.g.
                                        filter add "OriginatingSystemName eq 'CRMLS'" (checked against the
                                        metadata and live feed before it's saved; run 'reso_cli filter' for more)
          test [--all]                  Check that the active MLS (or every MLS) accepts your credentials
          refresh [--all]               Re-download the active MLS's metadata (--all: clear every cache)
          photos LISTING_ID             Open a photo slideshow for a listing (MLS number or ListingKey)
          details LISTING_ID            Open a full listing detail page: photos, key facts, map, every field
                                        [--output FILE.html] [--no-open]
          compare LISTING_ID --mls A --mls B
                                        Compare one listing between two MLS connections as a red/green diff (A is the baseline)
          comps LISTING_ID              Comparable recent sales with a value range, map and table,
                                        linked to a details page for each listing (--no-details: skip them)
                                        [--months 6] [--radius 1] [--max 10] [--output FILE.html] [--no-open] [--no-details]
          compare-report --mls A --mls B (SEARCH FILTERS | --ids ID,... | --ids-file FILE)
                                        Compare many listings and write a Markdown report
                                        [--output FILE.md] [--max N] [--save-data DIR]
          mls-report --mls A --mls B SEARCH FILTERS
                                        Run the same query on both MLSs, time each round trip, and write an HTML
                                        report (plus a PDF, via Google Chrome) with each query URL, which was
                                        faster, and a diff per listing (only listings both MLSs have)
                                        [--top 5] [--orderby "ModificationTimestamp desc"] [--prompt TEXT]
                                        [--no-pdf]
                                        [--output FILE.html] [--no-open]
          copy-report [FILE | latest] [--to FOLDER] [--with-html | --html-only]
                                        Copy a report's PDF (default: the newest mls-report) to your Drive folder
          settings [drive-folder PATH]  Show settings, or set the Google Drive folder reports are copied to
          debug [on|off]                Show (or turn on/off) debug mode: after each command, a Markdown report on stderr
                                        with every request's URL, status, round trip, records returned and
                                        size, plus an estimate of the tokens the output adds to Claude's context
          postman FILE                  Show the MLS auth settings in a Postman collection
          setup                         Install reso_cli's Ruby gems (first-time setup)
          doctor [--offline]            Check that everything reso_cli needs is in place, with how to fix
                                        what isn't (--offline: skip testing each MLS connection)
          feedback [status|star|comment TEXT|off|on]
                                        Star reso_cli on GitHub, or add a comment to the discussion of MLSs
                                        where it works (through your GitHub account; nothing is sent otherwise)
          update                        Download the latest version (git pull), install any new gems, and
                                        run doctor; stops without changing anything if files were edited
          help                          Show this help

        Search/Count Options:
          --eq FIELD=VALUE              Equality filter (repeatable; one field given several values matches any of them)
          --ne FIELD=VALUE              Not-equal filter (repeatable; every value is excluded)
          --gt FIELD=VALUE              Greater-than filter (repeatable)
          --ge FIELD=VALUE              Greater-or-equal filter (repeatable)
          --lt FIELD=VALUE              Less-than filter (repeatable)
          --le FIELD=VALUE              Less-or-equal filter (repeatable)
          --filter ODATA_EXPR           Raw OData $filter (overrides structured filters)
          --select FIELD1,FIELD2        Fields to return
          --expand ASSOC1,ASSOC2        Associations to expand
          --orderby "FIELD [desc]"      Sort order
          --top N                       Limit results
          --skip N                      Skip N results

        Saving results (search and get):
          --output FILE                 Save results to FILE: .csv for a spreadsheet, otherwise JSON
          --all                         Fetch every page of matches, not just the first (search only)
          --max N                       With --all, stop after N records (default: 10,000)

        Protected listing content (search and get):
          Remarks, photo/media links and virtual tours are creative work owned by agents,
          brokers or photographers. They are left out of printed results and listed under
          protected_fields_omitted. Files saved with --output keep them.
          --include-protected           Print them too

        Fields Options:
          --match PATTERN               Regex to filter field names

        Get Options:
          --select FIELD1,FIELD2        Fields to return
          --output FILE                 Save the record to FILE (.csv or JSON)

        Config: ~/.config/reso_cli/mls.yml (override with RESO_CLI_CONFIG)

        Examples:
          reso_cli resources
          reso_cli fields Property
          reso_cli fields Property --match "List|Price"
          reso_cli search Property --eq City=Austin --ge ListPrice=500000 --top 10
          reso_cli search Property --filter "City eq 'Austin' and ListPrice ge 500000" --top 10
          reso_cli search Property --select ListingKey,City,ListPrice,BedroomsTotal --top 5
          reso_cli get Property 12345
          reso_cli get Property 12345 --select ListingKey,City,ListPrice
          reso_cli count Property --eq City=Austin
          reso_cli search Property --eq City=Austin --eq StandardStatus=Active --all --output austin.csv
      HELP
    end

    # -- Query building --

    def build_query(resource, options)
      query = resource.query

      if options[:filter]
        query = query.set_query_params("$filter" => options[:filter])
      else
        # A field given several values for --eq matches any of them: (f eq a or f eq b).
        # Repeats of the other operators all apply: f ne a and f ne b.
        options[:eq]&.each do |f, v|
          if v.is_a?(Array)
            query = query.any { v.each { |one| eq(f.to_sym => one) } }
          else
            query = query.eq(f.to_sym => v)
          end
        end
        %i[ne gt ge lt le].each do |op|
          options[op]&.each { |f, v| Array(v).each { |one| query = query.public_send(op, f.to_sym => one) } }
        end
      end

      query = query.limit(options[:top]) if options[:top]
      query = query.offset(options[:skip]) if options[:skip]
      query = query.select(*options[:select]) if options[:select]
      query = query.expand(*options[:expand]) if options[:expand]

      if options[:orderby]
        parts = options[:orderby].split
        query = query.order(parts[0], parts[1]&.to_sym)
      end

      query
    end

    def parse_query_options(args)
      options = { eq: {}, ne: {}, gt: {}, ge: {}, lt: {}, le: {} }

      # First non-flag arg is the resource name
      options[:resource] = args.shift unless args.first&.start_with?("--")

      i = 0
      while i < args.length
        arg = args[i]
        val = args[i + 1]

        case arg
        when "--eq", "--ne", "--gt", "--ge", "--lt", "--le"
          abort "Missing value for #{arg}" unless val
          field, fval = val.split("=", 2)
          abort "Invalid format for #{arg}: expected FIELD=VALUE, got '#{val}'" unless fval
          op = arg.delete_prefix("--").to_sym
          value = coerce_value(fval)
          # Repeating a field keeps every value, as an Array (see build_query for how they combine)
          options[op][field] = if !options[op].key?(field) then value
                               elsif options[op][field].is_a?(Array) then options[op][field] + [value]
                               else [options[op][field], value]
                               end
          i += 2
        when "--filter"
          abort "Missing value for --filter" unless val
          options[:filter] = val
          i += 2
        when "--select"
          abort "Missing value for --select" unless val
          options[:select] = val.split(",")
          i += 2
        when "--expand"
          abort "Missing value for --expand" unless val
          options[:expand] = val.split(",")
          i += 2
        when "--orderby"
          abort "Missing value for --orderby" unless val
          options[:orderby] = val
          i += 2
        when "--top"
          abort "Missing value for --top" unless val
          options[:top] = val.to_i
          i += 2
        when "--skip"
          abort "Missing value for --skip" unless val
          options[:skip] = val.to_i
          i += 2
        when "--output"
          abort "Missing value for --output" unless val
          options[:output] = val
          i += 2
        when "--all"
          options[:all] = true
          i += 1
        when "--include-protected"
          options[:include_protected] = true
          i += 1
        when "--max"
          abort "--max needs a positive number" unless val.to_s.match?(/\A[1-9]\d*\z/)
          options[:max] = val.to_i
          i += 2
        else
          abort "Unknown option: #{arg}. Run 'reso_cli help' for usage."
        end
      end

      options
    end

    def coerce_value(value)
      case value
      # Leading zeros mean an identifier (ZIP code, ID), not a number: keep it as text
      when /\A(0|[1-9]\d*)\z/          then value.to_i
      when /\A(0|[1-9]\d*)\.\d+\z/     then value.to_f
      when /\Atrue\z/i       then true
      when /\Afalse\z/i      then false
      else value
      end
    end
  end
end
