# frozen_string_literal: true

require "cgi"
require "json"
require "net/http"
require "strscan"
require "time"
require "timeout"
require "uri"

module ArcanaCollect
  class Error < StandardError; end unless const_defined?(:Error, false)

  class Transport
    LIMITS = { max_requests: 50, max_response_bytes: 4 * 1024 * 1024,
               max_total_bytes: 32 * 1024 * 1024, deadline: 120 }.freeze

    # No ambient proxy, automatic retries, redirects, subprocesses, or cookie jar.
    def initialize(http_client: nil, sleeper: ->(seconds) { sleep(seconds) },
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, **limits)
      raise Error, "invalid transport limits" unless (limits.keys - LIMITS.keys).empty?
      @limits = LIMITS.merge(limits)
      unless @limits.all? { |key, value|
        value.is_a?(Numeric) && (key == :deadline || value.is_a?(Integer)) && value.positive? && value <= LIMITS[key]
      }
        raise Error, "invalid transport limits"
      end
      @http_client = http_client || ->(host, port) { Net::HTTP.new(host, port, nil) }
      @sleeper, @clock = sleeper, clock
      start_source!
    end

    def start_source!
      @started = @clock.call
      @requests = @bytes = 0
    end

    def check_deadline!
      raise Error, "source deadline exceeded" if @clock.call - @started >= @limits[:deadline]
    end

    def self.location!(url)
      raise Error, "unsupported source URL" unless url.is_a?(String) && url.bytesize <= 2048
      uri = URI.parse(url)
      allowed = uri.is_a?(URI::HTTPS) && uri.port == 443 && !uri.userinfo && !uri.fragment
      allowed &&= if uri.host == "api.github.com"
                    uri.path.match?(%r{\A/repos/[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]+/releases\z}) &&
                      !%w[. ..].include?(uri.path.split("/")[-2]) &&
                      uri.query.to_s.match?(/\Aper_page=100&page=[1-9][0-9]*\z/)
                  else
                    uri.host == "www.superlogical.com" && uri.path == "/rex/changelog" && uri.query.nil?
                  end
      raise Error, "unsupported source URL" unless allowed
      uri
    rescue URI::InvalidURIError, ArgumentError
      raise Error, "unsupported source URL"
    end

    def get(url, headers: {})
      uri = self.class.location!(url)
      unless headers.is_a?(Hash) && headers.all? { |key, value|
        %w[If-None-Match If-Modified-Since].include?(key) && value.is_a?(String) &&
          value.bytesize <= 4096 && !value.match?(/[\p{Cc}\p{Cf}]/)
      }
        raise Error, "invalid conditional headers"
      end
      2.times do |attempt|
        remaining = @limits[:deadline] - (@clock.call - @started)
        raise Error, "source deadline exceeded" unless remaining.positive?
        raise Error, "source request limit exceeded" if @requests >= @limits[:max_requests]
        @requests += 1
        response = Timeout.timeout(remaining, Error, "source deadline exceeded") do
          http = @http_client.call(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = [5, remaining].min
          http.read_timeout = [10, remaining].min
          http.write_timeout = [10, remaining].min if http.respond_to?(:write_timeout=)
          http.max_retries = 0
          request = Net::HTTP::Get.new(uri.request_uri)
          request["Accept-Encoding"] = "identity"
          request["Accept"] = uri.host == "api.github.com" ? "application/vnd.github+json" : "text/html"
          request["User-Agent"] = "arcana-watch"
          headers.each { |key, value| request[key] = value }
          token = ENV["GITHUB_TOKEN"]
          if uri.host == "api.github.com" && token && !token.empty?
            raise Error, "invalid GitHub credential" if token.match?(/[\p{Cc}\p{Cf}]/)
            request["Authorization"] = "Bearer #{token}"
          end
          result = nil
          http.start do |connection|
            connection.request(request) do |raw|
              status = Integer(raw.code)
              fields = {}
              raw.each_header { |key, value| fields[key.downcase] = value }
              body = +"".b
              raw.read_body do |chunk|
                @bytes += chunk.bytesize
                if body.bytesize + chunk.bytesize > @limits[:max_response_bytes] || @bytes > @limits[:max_total_bytes]
                  raise Error, "source byte limit exceeded"
                end
                raise Error, "source deadline exceeded" if @clock.call - @started >= @limits[:deadline]
                body << chunk.b
              end
              body.force_encoding(Encoding::UTF_8)
              raise Error, "source response is not UTF-8" unless body.valid_encoding?
              result = { "status" => status, "headers" => fields, "body" => body }
            end
          end
          result
        end
        raise Error, "source deadline exceeded" if @clock.call - @started >= @limits[:deadline]
        status, fields = response.values_at("status", "headers")
        limited = status == 429 || (status == 403 && fields["x-ratelimit-remaining"] == "0")
        retryable = limited || (500..599).cover?(status)
        if retryable
          delay = 0.0
          if fields["retry-after"]
            value = fields["retry-after"]
            delay = value.match?(/\A[0-9]+\z/) ? value.to_f : [Time.httpdate(value) - Time.now, 0].max
          end
          raise Error, "rate limited; retry later" if delay > 2 || (limited && attempt == 1)
          raise Error, "source HTTP retry failed" if attempt == 1
          raise Error, "source deadline exceeded" if @clock.call - @started + delay >= @limits[:deadline]
          @sleeper.call(delay)
          next
        end
        raise Error, "source HTTP request failed" unless [200, 304].include?(status)
        return response
      end
      raise Error, "source HTTP retry failed"
    rescue Error
      raise
    rescue StandardError
      # Exceptions from HTTP and URI libraries can contain URLs or credentials.
      raise Error, "source transport failed"
    end
  end

  class Adapters
    GITHUB_NOTE = "GitHub has no server-side release date filter; every release page is revalidated. Unknown backdated releases or edits outside retained history require reconciliation."
    REX_NOTE = "Rex coverage is limited to the releases in the single public HTML changelog; historical completeness and backdated edits outside retained history are not guaranteed."
    UNDATED_NOTE = "Undated entries are retained; timestamp coverage is limited."
    FIELDS = %w[external_id url title body published_at updated_at version platform prerelease].freeze
    REX_URL = "https://www.superlogical.com/rex/changelog"

    def initialize(transport: Transport.new)
      @transport = transport
    end

    # Explicit nil bypasses the default transport; validation is read-only and
    # shares the collector's checks without constructing an HTTP client.
    def self.validate_entry!(entry, project)
      validator = new(transport: nil)
      origin, github = validator.send(:project_origin!, project)
      validator.send(:validate_entry!, entry, origin, github)
      entry
    rescue Error
      raise
    rescue StandardError
      raise Error, "normalized source entry or project is malformed"
    end

    def collect(project, retain_from:, known_ids: [], cached_pages: {})
      if !retain_from.is_a?(Time) && (retain_from.nil? || timestamp!(retain_from) != retain_from)
        raise Error, "retain_from must be a Time or canonical UTC timestamp"
      end
      cutoff = retain_from.is_a?(Time) ? retain_from : Time.iso8601(retain_from)
      origin, github = project_origin!(project)
      if github
        first = "https://api.github.com/repos/#{origin.delete_prefix('https://github.com/')}/releases?per_page=100&page=1"
      else
        first = origin
      end
      Transport.location!(first)
      raise Error, "invalid known IDs" unless known_ids.is_a?(Array) && known_ids.all? { |id| valid_id?(id) }
      raise Error, "invalid page cache" unless cached_pages.is_a?(Hash)
      @transport.start_source! if @transport.respond_to?(:start_source!)
      # Only a complete previous chain is a conditional representation. Missing
      # pagination metadata forces a fresh enumeration, not a false terminal page.
      cache = complete_cache?(cached_pages, first, origin, github) ? cached_pages : {}
      pages, entries = {}, {}
      notes = [github ? GITHUB_NOTE : REX_NOTE]
      url = first
      while url
        raise Error, "source pagination cycle" if pages.key?(url)
        raise Error, "source page limit exceeded; incomplete coverage" if pages.length >= 50
        page_url!(url, first, github)
        baseline = cache[url]
        headers = {}
        headers["If-None-Match"] = baseline["etag"] if baseline && baseline["etag"]
        headers["If-Modified-Since"] = baseline["last_modified"] if baseline && baseline["last_modified"]
        response = @transport.get(url, headers: headers)
        # A representation validator is not a documented GitHub pagination
        # validator. Missing fresh membership headers require unconditional proof.
        if github && response["status"] == 304 && baseline && !headers.empty? && !response.fetch("headers").key?("link")
          response = @transport.get(url, headers: {})
          raise Error, "unconditional pagination response required" if response["status"] == 304
        end
        case response["status"]
        when 304
          unless baseline && !headers.empty?
            raise Error, "304 requires a conditional request and matching complete baseline"
          end
          snapshot = JSON.parse(JSON.generate(baseline))
          fields = response.fetch("headers")
          if github
            snapshot["next"] = github_next(fields.fetch("link"), first)
          elsif fields["link"]
            raise Error, "unsupported Rex pagination"
          end
          snapshot["etag"] = validator!(fields["etag"]) if fields.key?("etag")
          snapshot["last_modified"] = validator!(fields["last-modified"]) if fields.key?("last-modified")
        when 200
          fields = response.fetch("headers")
          body = response.fetch("body")
          unless body.is_a?(String) && body.encoding == Encoding::UTF_8 && body.valid_encoding? && body.bytesize <= 4 * 1024 * 1024
            raise Error, "invalid source body"
          end
          if github
            raw = JSON.parse(body)
            raise Error, "malformed GitHub release page" unless raw.is_a?(Array) && raw.length <= 100
            parsed = raw.each_with_object([]) do |release, result|
              entry = github_entry(release, origin)
              result << entry if entry
            end
            following = github_next(fields["link"], first)
          else
            raise Error, "unsupported Rex pagination" if fields["link"]
            parsed = rex_entries(body)
            following = nil
          end
          snapshot = { "etag" => validator!(fields["etag"]), "last_modified" => validator!(fields["last-modified"]),
                       "next" => following, "entries" => parsed }
        else
          raise Error, "source HTTP request failed"
        end
        snapshot["entries"].each do |entry|
          validate_entry!(entry, origin, github)
          id = entry["external_id"]
          raise Error, "conflicting duplicate source identity" if entries.key?(id) && entries[id] != entry
          entries[id] = entry
          notes << UNDATED_NOTE if entry["published_at"].nil? || (github && entry["updated_at"].nil?)
        end
        snapshot["entries"] = snapshot["entries"].select { |entry| retained?(entry, cutoff, known_ids) }
        pages[url] = snapshot
        url = snapshot["next"]
      end
      result = { "entries" => entries.values.select { |entry| retained?(entry, cutoff, known_ids) },
                 "pages" => pages, "notes" => notes.uniq }
      @transport.check_deadline! if @transport.respond_to?(:check_deadline!)
      result
    rescue Error
      raise
    rescue StandardError
      raise Error, "source response or collection input is malformed"
    end

    private

    def project_origin!(project)
      raise Error, "invalid project" unless project.is_a?(Hash)
      github = project["adapter"] == "github-releases"
      raise Error, "unsupported adapter" unless github || project["adapter"] == "rex-changelog"
      origin = project["url"]
      if github
        unless origin.is_a?(String) && origin.match?(%r{\Ahttps://github\.com/[a-z0-9][a-z0-9-]{0,38}/[a-z0-9_.-]+\z}) &&
               !%w[. ..].include?(origin.split("/").last) && !origin.end_with?(".git")
          raise Error, "invalid canonical project origin"
        end
      else
        raise Error, "invalid canonical project origin" unless origin == REX_URL
      end
      [origin, github]
    end

    def valid_id?(value)
      value.is_a?(String) && value.length <= 200 && value.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/) && !%w[. ..].include?(value)
    end

    def text!(value, limit, body: false)
      raise Error, "invalid source text" unless value.is_a?(String) && value.valid_encoding?
      clean = value.encode(Encoding::UTF_8).gsub(/[\p{Cc}\p{Cf}]/) { |char| body && ["\n", "\t"].include?(char) ? char : "" }
      raise Error, "source text limit exceeded" if (body ? clean.bytesize : clean.length) > limit
      raise Error, "invalid source text" if !body && clean.strip.empty?
      clean
    end

    def timestamp!(value)
      return nil if value.nil?
      unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})\z/)
        raise Error, "malformed source date"
      end
      date = Date.iso8601(value[0, 10])
      time = Time.iso8601(value)
      raise Error, "malformed source date" unless date && value[11, 2].to_i < 24 && value[14, 2].to_i < 60 && value[17, 2].to_i < 60
      time.utc.iso8601(6)
    rescue ArgumentError
      raise Error, "malformed source date"
    end

    def validator!(value)
      return nil if value.nil?
      raise Error, "invalid source validator" unless value.is_a?(String) && value.bytesize <= 4096 && !value.match?(/[\p{Cc}\p{Cf}]/)
      value
    end

    def page_url!(url, first, github)
      uri = Transport.location!(url)
      initial = URI.parse(first)
      unless uri.host == initial.host && uri.path == initial.path && (github || url == first)
        raise Error, "pagination escaped project namespace"
      end
      url
    end

    def complete_cache?(cache, first, origin, github)
      return false if cache.empty? || cache.length > 50
      visited = []
      url = first
      while url
        return false if visited.include?(url)
        page_url!(url, first, github)
        page = cache[url]
        return false unless page.is_a?(Hash) && page.keys.sort == %w[entries etag last_modified next].sort && page["entries"].is_a?(Array)
        return false if page["entries"].length > (github ? 100 : 5000)
        validator!(page["etag"])
        validator!(page["last_modified"])
        page["entries"].each { |entry| validate_entry!(entry, origin, github) }
        visited << url
        url = page["next"]
        return false unless url.nil? || url.is_a?(String)
      end
      visited.sort == cache.keys.sort
    rescue Error
      false
    end

    def retained?(entry, cutoff, known)
      dates = entry.values_at("published_at", "updated_at").compact
      undated = entry["published_at"].nil? || (entry["platform"].nil? && entry["updated_at"].nil?)
      known.include?(entry["external_id"]) || undated || dates.any? { |date| Time.iso8601(date) >= cutoff }
    end

    def validate_entry!(entry, origin, github)
      unless entry.is_a?(Hash) && entry.keys.sort == FIELDS.sort && valid_id?(entry["external_id"])
        raise Error, "invalid normalized source entry"
      end
      if github
        raise Error, "invalid release identity" unless entry["external_id"].match?(/\A[1-9][0-9]*\z/)
        raise Error, "noncanonical release evidence URL" unless github_evidence!(entry["url"], origin) == entry["url"]
        raise Error, "invalid release platform" unless entry["platform"].nil?
      else
        unless entry["url"] == "#{REX_URL}##{entry['external_id']}" && %w[ios mac server windows].include?(entry["platform"])
          raise Error, "untrusted Rex evidence URL"
        end
      end
      raise Error, "invalid release channel" unless [true, false].include?(entry["prerelease"])
      raise Error, "invalid normalized text" unless text!(entry["title"], 1000) == entry["title"] && text!(entry["body"], 128 * 1024, body: true) == entry["body"]
      unless entry["version"].nil?
        raise Error, "invalid release version" unless text!(entry["version"], 200) == entry["version"]
      end
      %w[published_at updated_at].each do |key|
        raise Error, "noncanonical normalized date" unless timestamp!(entry[key]) == entry[key]
      end
    end

    def github_evidence!(url, origin)
      raise Error, "untrusted release evidence URL" unless url.is_a?(String) && url.bytesize <= 2048
      uri = URI.parse(url)
      decoded = URI::DEFAULT_PARSER.unescape(uri.path).force_encoding(Encoding::UTF_8)
      prefix = URI.parse(origin).path + "/releases/tag/"
      unless uri.is_a?(URI::HTTPS) && uri.host.to_s.downcase == "github.com" && uri.port == 443 && !uri.userinfo && !uri.query && !uri.fragment &&
             uri.path[0, prefix.length].to_s.downcase == prefix && uri.path.length > prefix.length && !uri.path.match?(/[\x00-\x20\\]/) &&
             decoded.valid_encoding? && !decoded.match?(/[\p{Cc}\p{Cf}\\]/) && !decoded.split("/").any? { |part| %w[. ..].include?(part) }
        raise Error, "untrusted release evidence URL"
      end
      "#{origin}/releases/tag/#{uri.path[prefix.length..]}"
    end

    def github_entry(raw, origin)
      raise Error, "malformed GitHub release" unless raw.is_a?(Hash) && [true, false].include?(raw["draft"])
      return nil if raw["draft"]
      raise Error, "invalid release identity" unless raw["id"].is_a?(Integer) && raw["id"].positive?
      version = text!(raw["tag_name"], 200)
      raise Error, "invalid release version" unless version == raw["tag_name"]
      entry = { "external_id" => raw["id"].to_s, "url" => github_evidence!(raw["html_url"], origin),
                "title" => text!(raw["name"].nil? || raw["name"] == "" ? version : raw["name"], 1000),
                "body" => text!(raw["body"] || "", 128 * 1024, body: true),
                "published_at" => timestamp!(raw["published_at"]), "updated_at" => timestamp!(raw["updated_at"]),
                "version" => version, "platform" => nil, "prerelease" => raw["prerelease"] }
      validate_entry!(entry, origin, true)
      entry
    end

    def github_next(link, first)
      return nil if link.nil?
      raise Error, "malformed release pagination" unless link.is_a?(String) && link.bytesize <= 16_384
      following = []
      link.split(/,\s*(?=<)/).each do |part|
        match = part.match(/\A\s*<([^<>]+)>;\s*rel="(next|prev|first|last)"\s*\z/)
        raise Error, "unsupported release pagination" unless match
        # GitHub's actual Link headers can use /repositories/NUMERIC_ID rather
        # than /repos/OWNER/REPO. Keep only their page number and always request
        # the configured named repository, never a new numeric namespace.
        uri, initial = URI.parse(match[1]), URI.parse(first)
        unless uri.is_a?(URI::HTTPS) && uri.host == "api.github.com" && uri.port == 443 && !uri.userinfo && !uri.fragment &&
               uri.query.to_s.match?(/\Aper_page=100&page=[1-9][0-9]*\z/) &&
               (uri.path.downcase == initial.path || uri.path.match?(%r{\A/repositories/[1-9][0-9]*/releases\z}))
          raise Error, "pagination escaped project namespace"
        end
        canonical = "https://api.github.com#{initial.path}?#{uri.query}"
        following << canonical if match[2] == "next"
      end
      raise Error, "ambiguous release pagination" if following.length > 1
      following.first
    end

    # A small strict tokenizer for the observed server-rendered Rex release list,
    # not a browser, crawler, script evaluator, or generic body extraction rule.
    # Only the release subtree is parsed; Svelte hydration data is never consumed.
    def rex_entries(html)
      if html.match?(/<(?:a|link|nav|button|form)\b[^>]*(?:\brel\s*=\s*["']next["']|[?&](?:page|cursor)=|\bclass\s*=\s*["'][^"']*pagination)/i)
        raise Error, "unsupported Rex pagination"
      end
      openings = html.to_enum(:scan, /<ol\b[^>]*\bclass="[^"]*\breleases\b[^"]*"[^>]*>/).map { Regexp.last_match }
      raise Error, "unsupported Rex changelog structure" unless openings.length == 1
      scanner = StringScanner.new(html[openings.first.begin(0)..])
      stack, root, count = [], nil, 0
      until scanner.eos?
        if scanner.scan(/<!--.*?-->/m)
          next
        elsif scanner.scan(%r{</([a-z][a-z0-9]*)\s*>})
          raise Error, "unsupported Rex changelog structure" unless stack.last && stack.last[0] == scanner[1]
          stack.pop
          break if stack.empty?
        elsif scanner.scan(/<([a-z][a-z0-9]*)(\s[^<>]*?)?\s*\/?\s*>/m)
          tag, attributes = scanner[1], scanner[2].to_s
          raise Error, "unsupported Rex changelog markup" unless %w[ol ul li p time article h2 h3 h4 h5 div a span strong em b i code pre br hr img blockquote del s kbd table thead tbody tr th td video source picture sup sub].include?(tag)
          attrs = {}
          attr_scan = StringScanner.new(attributes)
          until attr_scan.eos?
            attr_scan.skip(/\s+/)
            break if attr_scan.eos?
            unless attr_scan.scan(/([a-zA-Z_:][a-zA-Z0-9_:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'))?/)
              raise Error, "unsupported Rex changelog attributes"
            end
            key = attr_scan[1]
            raise Error, "duplicate Rex attribute" if attrs.key?(key)
            attrs[key] = CGI.unescapeHTML(attr_scan[2] || attr_scan[3] || "")
          end
          node = [tag, attrs, []]
          stack.last[2] << node unless stack.empty?
          root ||= node
          count += 1
          raise Error, "Rex structure limit exceeded" if count > 100_000 || stack.length >= 64
          stack << node unless %w[br hr img source].include?(tag)
        elsif scanner.scan(/[^<]+/)
          raise Error, "unsupported Rex changelog structure" if stack.empty?
          stack.last[2] << CGI.unescapeHTML(scanner.matched)
        else
          raise Error, "unsupported Rex changelog markup"
        end
      end
      raise Error, "incomplete Rex release list" unless root && stack.empty?
      children = root[2].reject { |node| node.is_a?(String) && node.strip.empty? }
      raise Error, "unsupported empty Rex release list" if children.empty? || children.length > 5000
      children.map do |release|
        unless release.is_a?(Array) && release[0] == "li" && release[1].fetch("class", "").split.include?("release")
          raise Error, "unsupported Rex release structure"
        end
        id = release[1]["id"]
        match = id.is_a?(String) && id.match(/\A(ios|mac|server|windows)-([0-9][A-Za-z0-9_.-]*)\z/)
        raise Error, "invalid Rex fragment identity" unless match && valid_id?(id)
        platform, version = match.captures
        when_node = only_child!(release, "p", "when")
        time = only_child!(when_node, "time")
        article = only_child!(release, "article")
        heading = only_child!(article, "h2")
        anchor = only_child!(heading, "a")
        notes = only_child!(article, "div", "notes")
        unless notes[1].fetch("class", "").split.include?("devlog-prose") && anchor[1]["href"] == "##{id}"
          raise Error, "unsupported Rex entry links or notes"
        end
        title = node_text(anchor).strip
        label = { "ios" => "Rex for iOS", "mac" => "Rex for Mac", "windows" => "Rex for Windows", "server" => "Rex Server" }.fetch(platform)
        raise Error, "inconsistent Rex platform or version" unless title == "#{label} #{version}"
        { "external_id" => id, "url" => "#{REX_URL}##{id}", "title" => text!(title, 1000),
          "body" => text!(node_text(notes).strip, 128 * 1024, body: true),
          "published_at" => timestamp!(time[1]["datetime"]), "updated_at" => nil,
          "version" => text!(version, 200), "platform" => platform,
          "prerelease" => version.include?("-") }
      end
    end

    def only_child!(node, tag, klass = nil)
      matches = node[2].select { |child| child.is_a?(Array) && child[0] == tag && (!klass || child[1].fetch("class", "").split.include?(klass)) }
      raise Error, "unsupported Rex entry structure" unless matches.length == 1
      matches.first
    end

    def node_text(node)
      return node if node.is_a?(String)
      text = node[2].map { |child| node_text(child) }.join
      %w[p li ul ol h2 h3 h4 pre blockquote br hr tr div].include?(node[0]) ? "#{text}\n" : text
    end
  end
end
