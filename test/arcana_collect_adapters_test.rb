# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/method_stub"
require_relative "../scripts/arcana-collect-adapters"

# In-memory, synthetic fixtures only. No temporary files, child processes, user
# state, installed tools, or live collection. Even accidental HTTP is blocked.
class ArcanaCollectAdaptersTest < Minitest::Test
  include ArcanaTestMethodStub
  GH = { "id" => "example", "adapter" => "github-releases", "url" => "https://github.com/example/tool" }.freeze
  REX = { "id" => "rex", "adapter" => "rex-changelog", "url" => ArcanaCollect::Adapters::REX_URL }.freeze
  FIRST = "https://api.github.com/repos/example/tool/releases?per_page=100&page=1"
  SECOND = FIRST.sub("&page=1", "&page=2")
  CUTOFF = "2026-12-01T00:00:00.000000Z"
  SYNTHETIC_REX = <<~HTML.freeze
    <!doctype html><html><head><title>Changelog - Rex</title></head><body>
    <div class="changelog svelte-example"><main><header class="intro">
    <h1 class="devlog-title">Changelog</h1><nav class="filters" aria-label="Platforms">
    <a href="/rex/changelog">All</a><a href="?platform=mac">Mac</a></nav></header>
    <ol class="releases svelte-example"><!--[-->
    <li class="release svelte-example" id="mac-1.0.1">
    <p class="when"><time class="devlog-meta devlog-date" datetime="2026-12-18T10:00:00.123Z">18 Dec 2026</time></p>
    <article><h2><a href="#mac-1.0.1">Rex for Mac 1.0.1</a><span class="build">Build 123</span></h2>
    <div class="devlog-prose notes"><!--[0--><ul><li><strong>Synthetic:</strong> a &amp; b.</li>
    <li>Includes <a href="/rex/changelog#server-1.1.0-preview.1">server changes</a>.</li></ul></div></article></li>
    <li class="release" id="server-1.1.0-preview.1">
    <p class="when"><time datetime="2026-12-18T09:00:00Z">18 Dec 2026</time></p>
    <article><h2><a href="#server-1.1.0-preview.1">Rex Server 1.1.0-preview.1</a></h2>
    <div class="devlog-prose notes"><p>Synthetic preview.</p><pre><code>one\ntwo</code></pre></div></article></li>
    <!--]--></ol></main></div><script>/* ignored hydration data */</script></body></html>
  HTML

  class FixtureTransport
    attr_reader :calls

    def initialize(responses)
      @responses = responses.transform_values(&:dup)
      @calls = []
    end

    def get(url, headers: {})
      @calls << [url, headers]
      response = @responses.fetch(url) { raise "unexpected fixture URL" }.shift
      raise "fixture exhausted" unless response
      raise response if response.is_a?(Exception)
      response
    end
  end

  class RawResponse
    attr_reader :code

    def initialize(status, headers, chunks, on_chunk = nil)
      @code, @headers, @chunks, @on_chunk = status.to_s, headers, chunks, on_chunk
    end

    def each_header(&block)
      @headers.each(&block)
    end

    def read_body
      @chunks.each do |chunk|
        @on_chunk.call if @on_chunk
        yield chunk
      end
    end
  end

  class HTTPClient
    attr_accessor :use_ssl, :open_timeout, :read_timeout, :write_timeout, :max_retries
    attr_reader :requests

    def initialize(responses)
      @responses = responses.dup
      @requests = []
    end

    def start
      yield self
    end

    def request(request)
      @requests << request
      response = @responses.shift
      raise response if response.is_a?(Exception)
      raise "fixture exhausted" unless response
      yield response
    end
  end

  def run
    with_stub(Net::HTTP, :new, ->(*) { raise "network is forbidden in adapter tests" }) { super }
  end

  def setup
    @previous_token = ENV.delete("GITHUB_TOKEN")
  end

  def teardown
    @previous_token.nil? ? ENV.delete("GITHUB_TOKEN") : ENV["GITHUB_TOKEN"] = @previous_token
  end

  def release(id = 1, **overrides)
    { "id" => id, "draft" => false, "prerelease" => false, "tag_name" => "v#{id}",
      "name" => "Release #{id}", "body" => "Synthetic notes\nwith\ttabs.",
      "html_url" => "#{GH['url']}/releases/tag/v#{id}",
      "published_at" => "2026-12-18T12:00:00Z", "updated_at" => "2026-12-18T13:00:00Z" }.merge(overrides.transform_keys(&:to_s))
  end

  def ok(entries, next_url: nil, etag: '"fixture"', headers: {})
    fields = { "etag" => etag }.merge(headers)
    fields["link"] = "<#{next_url}>; rel=\"next\"" if next_url
    { "status" => 200, "headers" => fields, "body" => JSON.generate(entries) }
  end

  def unchanged(next_url: nil, rex: false)
    link = next_url ? "<#{next_url}>; rel=\"next\"" : "<#{FIRST}>; rel=\"first\""
    { "status" => 304, "headers" => rex ? {} : { "link" => link }, "body" => "" }
  end

  def collect(responses, options = {})
    project = options.fetch(:project, GH)
    options = options.reject { |key, _| key == :project }
    @fixture = FixtureTransport.new(responses)
    ArcanaCollect::Adapters.new(transport: @fixture).collect(project, retain_from: CUTOFF, **options)
  end

  def raw(status = 200, headers = {}, chunks = ["[]"], &block)
    RawResponse.new(status, headers, chunks, block)
  end

  def transport(responses, **options)
    @client = HTTPClient.new(responses)
    @connections, @sleeps = [], []
    factory = ->(host, port) { @connections << [host, port]; @client }
    ArcanaCollect::Transport.new(http_client: factory, sleeper: ->(delay) { @sleeps << delay }, **options)
  end

  def assert_failure(pattern = nil)
    error = assert_raises(ArcanaCollect::Error) { yield }
    assert_match(pattern, error.message) if pattern
    error
  end

  def test_pagination_stable_and_prerelease_drafts_and_exact_fields
    result = collect(FIRST => [ok([release(1), release(2, prerelease: true), release(3, draft: true)], next_url: SECOND)],
                     SECOND => [ok([release(4)])])
    assert_equal %w[1 2 4], result["entries"].map { |entry| entry["external_id"] }
    assert_equal [false, true, false], result["entries"].map { |entry| entry["prerelease"] }
    assert_equal [FIRST, SECOND], result["pages"].keys
    assert_equal ArcanaCollect::Adapters::FIELDS.sort, result["entries"].first.keys.sort
    assert_nil result["entries"].first["platform"]
    assert_equal "2026-12-18T12:00:00.000000Z", result["entries"].first["published_at"]
    assert_includes result["notes"], ArcanaCollect::Adapters::GITHUB_NOTE
  end

  def test_class_entry_validator_is_read_only_returns_entry_and_never_constructs_transport
    github = { "external_id" => "1", "url" => "#{GH['url']}/releases/tag/v1", "title" => "Release 1",
               "body" => "Synthetic notes\nwith\ttabs.", "published_at" => "2026-12-18T12:00:00.000000Z",
               "updated_at" => nil, "version" => "v1", "platform" => nil, "prerelease" => false }.freeze
    rex = github.merge("external_id" => "mac-1.0.1", "url" => "#{REX['url']}#mac-1.0.1",
                       "title" => "Rex for Mac 1.0.1", "version" => "1.0.1", "platform" => "mac").freeze
    original = JSON.generate([github, rex])
    with_stub(ArcanaCollect::Transport, :new, ->(*) { raise "transport construction is forbidden" }) do
      assert_same github, ArcanaCollect::Adapters.validate_entry!(github, GH)
      assert_same rex, ArcanaCollect::Adapters.validate_entry!(rex, REX)
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github.merge("body" => "unsafe\e"), GH) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github.merge("published_at" => "yesterday"), GH) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github.merge("external_id" => "../bad"), GH) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github, GH.merge("url" => "https://github.com/other/tool")) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(rex, GH) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github, REX) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github, GH.merge("adapter" => "unknown")) }
      ["https://github.com/Example/tool", "#{GH['url']}/", "https://github.com/example/..",
       "#{GH['url']}.git", "https://user:SECRET@github.com/example/tool"].each do |origin|
        error = assert_failure { ArcanaCollect::Adapters.validate_entry!(github, GH.merge("url" => origin)) }
        refute_includes error.message, "SECRET"
      end
      assert_failure { ArcanaCollect::Adapters.validate_entry!(nil, GH) }
      assert_failure { ArcanaCollect::Adapters.validate_entry!(github, nil) }
    end
    assert_equal original, JSON.generate([github, rex])
  end

  def test_unchanged_200_and_304_on_every_page
    original = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(2)])])
    fresh = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(2)])])
    assert_equal original, fresh
    baseline = Marshal.load(Marshal.dump(original["pages"]))
    repeated = collect({ FIRST => [unchanged(next_url: SECOND)], SECOND => [unchanged] }, cached_pages: baseline)
    assert_equal original, repeated
    assert_equal original["pages"], baseline
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
    assert @fixture.calls.all? { |_, headers| headers == { "If-None-Match" => '"fixture"' } }
  end

  def test_first_page_304_still_discovers_page_two_edit
    baseline = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(2)])])["pages"]
    edited = release(2, body: "Edited old release", updated_at: "2026-12-19T12:00:00Z")
    result = collect({ FIRST => [unchanged(next_url: SECOND)], SECOND => [ok([edited], etag: '"edited"')] }, cached_pages: baseline)
    assert_equal "Edited old release", result["entries"].last["body"]
    assert_equal '"edited"', result["pages"][SECOND]["etag"]
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
  end

  def test_304_pagination_growth_uses_fresh_link_instead_of_old_terminal_marker
    pages = collect(FIRST => [ok([release])])["pages"]
    result = collect({ FIRST => [unchanged(next_url: SECOND)], SECOND => [ok([release(2)])] }, cached_pages: pages)
    assert_equal %w[1 2], result["entries"].map { |item| item["external_id"] }
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
  end

  def test_304_replacement_validators_are_used_by_the_next_check
    original = collect(FIRST => [ok([release])])
    replacement = unchanged
    replacement["headers"].merge!("etag" => '"replacement"', "last-modified" => "Sat, 19 Dec 2026 12:00:00 GMT")
    updated = collect({ FIRST => [replacement] }, cached_pages: original["pages"])
    assert_equal '"replacement"', updated["pages"][FIRST]["etag"]
    collect({ FIRST => [unchanged] }, cached_pages: updated["pages"])
    assert_equal({ "If-None-Match" => '"replacement"', "If-Modified-Since" => "Sat, 19 Dec 2026 12:00:00 GMT" }, @fixture.calls.first.last)
  end

  def test_304_without_pagination_metadata_requires_unconditional_membership_proof
    pages = collect(FIRST => [ok([release])])["pages"]
    no_link = { "status" => 304, "headers" => {}, "body" => "" }
    result = collect({ FIRST => [no_link, ok([release], next_url: SECOND)], SECOND => [ok([release(2)])] }, cached_pages: pages)
    assert_equal %w[1 2], result["entries"].map { |item| item["external_id"] }
    assert_equal [FIRST, FIRST, SECOND], @fixture.calls.map(&:first)
    assert_empty @fixture.calls[1].last
    assert_failure(/unconditional/) { collect({ FIRST => [no_link, no_link] }, cached_pages: pages) }
  end

  def test_real_github_numeric_repository_links_stay_in_configured_named_namespace
    numeric = SECOND.sub("repos/example/tool", "repositories/975734319")
    result = collect(FIRST => [ok([release], next_url: numeric)], SECOND => [ok([release(2)])])
    assert_equal %w[1 2], result["entries"].map { |item| item["external_id"] }
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
    assert_equal SECOND, result["pages"][FIRST]["next"]
  end

  def test_mixed_case_release_repository_preserves_tag_case_and_normalizes_origin
    payload = release(html_url: "https://GitHub.com/Example/Tool/releases/tag/V1-RC", tag_name: "V1-RC")
    result = collect(FIRST => [ok([payload])])["entries"].first
    assert_equal "https://github.com/example/tool/releases/tag/V1-RC", result["url"]
    assert_equal "V1-RC", result["version"]
    assert_failure { collect(FIRST => [ok([payload.merge("html_url" => "https://github.com/Example/Other/releases/tag/V1-RC")])]) }
  end

  def test_304_requires_baseline_and_missing_metadata_refetches
    assert_failure(/baseline/) { collect(FIRST => [unchanged]) }
    pages = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([])])["pages"]
    pages[FIRST].delete("next")
    collect({ FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([])] }, cached_pages: pages)
    assert @fixture.calls.all? { |_, headers| headers.empty? }
    assert_failure(/baseline/) { collect({ FIRST => [unchanged] }, cached_pages: pages) }
  end

  def test_lost_chain_member_and_disconnected_previous_membership_force_refetch
    pages = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([])])["pages"]
    pages.delete(SECOND)
    collect({ FIRST => [ok([])] }, cached_pages: pages)
    assert_empty @fixture.calls.first.last
    pages[FIRST]["next"] = nil
    pages[SECOND] = pages[FIRST].dup
    collect({ FIRST => [ok([])] }, cached_pages: pages)
    assert_empty @fixture.calls.first.last
  end

  def test_missing_later_baseline_refetches_chain_and_rejects_unsolicited_later_304
    pages = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(2)])])["pages"]
    pages.delete(SECOND)
    result = collect({ FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(2)])] }, cached_pages: pages)
    assert_equal %w[1 2], result["entries"].map { |entry| entry["external_id"] }
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
    assert @fixture.calls.all? { |_, headers| headers.empty? }
    assert_failure(/baseline/) do
      collect({ FIRST => [ok([release], next_url: SECOND)], SECOND => [unchanged] }, cached_pages: pages)
    end
    assert_equal [FIRST, SECOND], @fixture.calls.map(&:first)
    assert @fixture.calls.all? { |_, headers| headers.empty? }
  end

  def test_304_without_sent_validators_fails_even_with_complete_baseline
    pages = collect(FIRST => [ok([release], etag: nil)])["pages"]
    assert_failure(/conditional request/) { collect({ FIRST => [unchanged] }, cached_pages: pages) }
    assert_empty @fixture.calls.first.last
  end

  def test_cached_next_cannot_escape_repository
    pages = collect(FIRST => [ok([release])])["pages"]
    pages[FIRST]["next"] = SECOND.sub("example/tool", "other/tool")
    collect({ FIRST => [ok([])] }, cached_pages: pages)
    assert_empty @fixture.calls.first.last
  end

  def test_last_modified_validator_and_snapshots_are_detached
    original = collect(FIRST => [ok([release], etag: nil, headers: { "last-modified" => "Fri, 18 Dec 2026 12:00:00 GMT" })])
    result = collect({ FIRST => [unchanged] }, cached_pages: original["pages"])
    assert_equal({ "If-Modified-Since" => "Fri, 18 Dec 2026 12:00:00 GMT" }, @fixture.calls.first.last)
    result["pages"][FIRST]["entries"].first["body"] = "changed locally"
    refute_equal result, original
  end

  def test_cutoff_known_ids_updates_undated_equal_boundary_and_future
    old = { published_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z" }
    entries = [release(1, **old), release(2, **old), release(3, **old.merge(updated_at: "2026-12-10T00:00:00Z")),
               release(4, **old.merge(published_at: nil)), release(5, published_at: CUTOFF, updated_at: CUTOFF),
               release(6, published_at: "2027-01-01T00:00:00Z"), release(7, **old.merge(updated_at: nil))]
    result = collect({ FIRST => [ok(entries)] }, known_ids: ["2"])
    assert_equal %w[2 3 4 5 6 7], result["entries"].map { |entry| entry["external_id"] }
    assert_equal result["entries"], result["pages"][FIRST]["entries"]
    assert_includes result["notes"], ArcanaCollect::Adapters::UNDATED_NOTE
    assert_equal result, collect({ FIRST => [unchanged] }, known_ids: ["2"], cached_pages: result["pages"])
  end

  def test_duplicate_ids_are_deduplicated_but_conflicts_fail
    result = collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release])])
    assert_equal 1, result["entries"].length
    assert_failure(/conflicting/) do
      collect(FIRST => [ok([release], next_url: SECOND)], SECOND => [ok([release(body: "edited")])])
    end
    old = release(published_at: "2020-01-01T00:00:00Z", updated_at: "2020-01-01T00:00:00Z")
    assert_failure(/conflicting/) { collect(FIRST => [ok([old, old.merge("body" => "different")])]) }
  end

  def test_empty_github_success_but_malformed_pages_fail
    assert_empty collect(FIRST => [ok([])])["entries"]
    ["{}", "null", "not json", "[null]"].each do |body|
      assert_failure { collect(FIRST => [{ "status" => 200, "headers" => {}, "body" => body }]) }
    end
    assert_failure { collect(FIRST => [ok(Array.new(101) { release })]) }
    assert_failure { collect(FIRST => [{ "status" => 503, "headers" => {}, "body" => "secret" }]) }
  end

  def test_invalid_dates_ids_tags_channels_and_evidence_fail
    cases = [{ id: "1" }, { id: 0 }, { id: -1 }, { id: 10**201 }, { tag_name: nil }, { tag_name: "" },
             { tag_name: "v1\e" }, { tag_name: "v" * 201 }, { prerelease: "false" }, { draft: nil },
             { published_at: "yesterday" }, { updated_at: "2026-02-30T00:00:00Z" },
             { updated_at: "2026-12-18T25:00:00Z" }, { body: 1 }, { body: "x" * (128 * 1024 + 1) },
             { name: "x" * 1001 }]
    cases.each { |changes| assert_failure { collect(FIRST => [ok([release(**changes)])]) } }
    urls = ["http://github.com/example/tool/releases/tag/v1", "https://evil.test/example/tool/releases/tag/v1",
            "https://github.com/example/other/releases/tag/v1", "https://github.com/example/tool/releases/tag/",
            "https://user:secret@github.com/example/tool/releases/tag/v1", "https://github.com:444/example/tool/releases/tag/v1",
            "https://github.com/example/tool/releases/tag/v1?token=secret", "https://github.com/example/tool/releases/tag/%2e%2e/other",
            "https://github.com/example/tool/releases/tag/v1%0aevil", "https://github.com/example/tool/releases/tag/v1#fragment"]
    urls.each { |url| assert_failure { collect(FIRST => [ok([release(html_url: url)])]) } }
  end

  def test_control_sanitizing_and_timezone_canonicalization
    entry = collect(FIRST => [ok([release(body: "hello\e[31m\u200b\n\tworld\r\u0000", name: "Title\u200b",
                                         published_at: "2026-12-18T13:00:00.123456+01:00")])])["entries"].first
    assert_equal "hello[31m\n\tworld", entry["body"]
    assert_equal "Title", entry["title"]
    assert_equal "2026-12-18T12:00:00.123456Z", entry["published_at"]
  end

  def test_canonical_cutoff_or_time_only
    adapter = ArcanaCollect::Adapters.new(transport: FixtureTransport.new(FIRST => [ok([])]))
    assert_empty adapter.collect(GH, retain_from: Time.utc(2026, 12, 1))["entries"]
    [nil, "2026-12-01", "2026-12-01T00:00:00Z", "2026-12-01T01:00:00.000000+01:00"].each do |cutoff|
      assert_failure { adapter.collect(GH, retain_from: cutoff) }
    end
  end

  def test_page_cycles_and_fifty_page_cap_fail_incomplete
    assert_failure(/cycle/) { collect(FIRST => [ok([], next_url: FIRST)]) }
    responses = {}
    50.times do |index|
      url = FIRST.sub("&page=1", "&page=#{index + 1}")
      following = FIRST.sub("&page=1", "&page=#{index + 2}")
      responses[url] = [ok([], next_url: following)]
    end
    assert_failure(/page limit.*incomplete/) { collect(responses) }
    assert_equal 50, @fixture.calls.length
    responses[responses.keys.last] = [ok([])]
    assert_equal 50, collect(responses)["pages"].length
  end

  def test_link_next_must_be_exact_approved_repo_endpoint
    [SECOND.sub("example/tool", "other/tool"), SECOND.sub("https:", "http:"), SECOND + "&extra=1",
     SECOND.sub("page=2", "page=0"), SECOND.sub("page=2", "page=-1"), SECOND.sub("api.github.com", "github.com")].each do |url|
      assert_failure { collect(FIRST => [ok([], next_url: url)]) }
    end
    ["garbage", "<#{SECOND}>; rel=\"next\", <#{SECOND}>; rel=\"next\""].each do |link|
      assert_failure { collect(FIRST => [ok([], headers: { "link" => link })]) }
    end
    result = collect(FIRST => [ok([], headers: { "link" => "<#{FIRST}>; rel=\"first\", <#{FIRST}>; rel=\"last\"" })])
    assert_empty result["entries"]
  end

  def test_synthetic_rex_structure_identity_date_platform_and_preview
    response = { "status" => 200, "headers" => { "etag" => '"rex"' }, "body" => SYNTHETIC_REX }
    result = collect({ REX["url"] => [response] }, project: REX)
    assert_equal %w[mac server], result["entries"].map { |entry| entry["platform"] }
    assert_equal [false, true], result["entries"].map { |entry| entry["prerelease"] }
    assert_equal "mac-1.0.1", result["entries"].first["external_id"]
    assert_equal "#{REX['url']}#mac-1.0.1", result["entries"].first["url"]
    assert_equal "2026-12-18T10:00:00.123000Z", result["entries"].first["published_at"]
    assert_includes result["entries"].first["body"], "Synthetic: a & b.\n"
    refute_includes result["entries"].first["body"], "Build 123"
    assert_equal [ArcanaCollect::Adapters::REX_NOTE], result["notes"]
    assert_equal result, collect({ REX["url"] => [unchanged(rex: true)] }, project: REX, cached_pages: result["pages"])
    %w[ios windows].each do |platform|
      label = platform == "ios" ? "iOS" : "Windows"
      html = SYNTHETIC_REX.gsub("mac-1.0.1", "#{platform}-1.0.1").sub("Rex for Mac 1.0.1", "Rex for #{label} 1.0.1")
      changed = collect({ REX["url"] => [response.merge("body" => html)] }, project: REX)
      assert_equal platform, changed["entries"].first["platform"]
    end
  end

  def test_rex_unsupported_structure_dates_identity_and_pagination_fail_not_empty
    htmls = ["<html><body>No releases</body></html>", SYNTHETIC_REX.sub('class="releases svelte-example"', 'class="posts"'),
             SYNTHETIC_REX.sub('class="when"', 'class="different"'), SYNTHETIC_REX.sub('href="#mac-1.0.1"', 'href="#other"'),
             SYNTHETIC_REX.sub("Rex for Mac 1.0.1", "Rex for Windows 1.0.1"),
             SYNTHETIC_REX.sub("2026-12-18T10:00:00.123Z", "not-a-date"), SYNTHETIC_REX.sub("</ol>", ""),
             SYNTHETIC_REX.sub('class="devlog-prose notes"', 'class="body"'),
             SYNTHETIC_REX + '<a href="?page=2">More</a>', SYNTHETIC_REX + '<link rel="next" href="/other">',
             SYNTHETIC_REX.sub("<ol class=", "<ol id=\"duplicate\" id=\"duplicate\" class="),
             '<ol class="releases"></ol>']
    htmls.each do |html|
      assert_failure { collect({ REX["url"] => [{ "status" => 200, "headers" => {}, "body" => html }] }, project: REX) }
    end
    assert_failure(/pagination/) do
      collect({ REX["url"] => [{ "status" => 200, "headers" => { "link" => "unexpected" }, "body" => SYNTHETIC_REX }] }, project: REX)
    end
  end

  def test_missing_rex_date_is_explicitly_undated_not_discarded
    html = SYNTHETIC_REX.sub('datetime="2026-12-18T10:00:00.123Z"', "")
    result = collect({ REX["url"] => [{ "status" => 200, "headers" => {}, "body" => html }] }, project: REX)
    assert_nil result["entries"].first["published_at"]
    assert_includes result["notes"], ArcanaCollect::Adapters::UNDATED_NOTE
  end

  def test_transport_approved_urls_only_no_credential_echo
    urls = ["http://api.github.com/repos/example/tool/releases?per_page=100&page=1",
            FIRST.sub("api.github.com", "evil.test"), FIRST.sub("api.github.com", "api.github.com.evil.test"),
            FIRST.sub("api.github.com", "user:SECRET@api.github.com"), FIRST.sub("api.github.com", "api.github.com:444"),
            FIRST + "#fragment", FIRST + "&extra=1", FIRST.sub("/releases?", "/issues?"),
            FIRST.sub("per_page=100&page=1", "page=1&per_page=100"), REX["url"] + "?page=2", REX["url"] + "?platform=mac"]
    client = transport([])
    urls.each do |url|
      error = assert_failure { client.get(url) }
      refute_includes error.message, "SECRET"
      refute_includes error.message, url
    end
    assert_empty @connections
  end

  def test_transport_normalizes_headers_enforces_ssl_timeouts_and_sends_token_only_to_github
    previous = ENV["GITHUB_TOKEN"]
    ENV["GITHUB_TOKEN"] = "synthetic-secret"
    client = transport([raw(200, { "ETag" => '"x"' }), raw(200)])
    result = client.get(FIRST, headers: { "If-None-Match" => '"old"' })
    client.get(REX["url"])
    assert_equal({ "status" => 200, "headers" => { "etag" => '"x"' }, "body" => "[]" }, result)
    assert_equal Encoding::UTF_8, result["body"].encoding
    assert_equal "Bearer synthetic-secret", @client.requests.first["Authorization"]
    assert_nil @client.requests.last["Authorization"]
    assert_equal '"old"', @client.requests.first["If-None-Match"]
    assert_equal "identity", @client.requests.first["Accept-Encoding"]
    assert_equal [["api.github.com", 443], ["www.superlogical.com", 443]], @connections
    assert_equal true, @client.use_ssl
    assert_equal 5, @client.open_timeout
    assert_equal 10, @client.read_timeout
    assert_equal 0, @client.max_retries
    refute_includes JSON.generate(result), "synthetic-secret"
  ensure
    previous.nil? ? ENV.delete("GITHUB_TOKEN") : ENV["GITHUB_TOKEN"] = previous
  end

  def test_transport_rejects_injected_auth_and_header_controls
    client = transport([])
    [{ "Authorization" => "Bearer SECRET" }, { "If-None-Match" => "bad\r\nAuthorization: SECRET" }].each do |headers|
      error = assert_failure { client.get(FIRST, headers: headers) }
      refute_includes error.message, "SECRET"
    end
    assert_empty @connections
  end

  def test_transport_retries_at_most_once_for_rate_limits_and_server_errors
    [[429, {}], [403, { "x-ratelimit-remaining" => "0" }], [500, {}], [503, {}]].each do |status, headers|
      client = transport([raw(status, headers.merge("retry-after" => "2")), raw])
      assert_equal 200, client.get(FIRST)["status"]
      assert_equal [2.0], @sleeps
      assert_equal 2, @client.requests.length
      client = transport([raw(status, headers), raw(status, headers), raw])
      assert_failure { client.get(FIRST) }
      assert_equal 2, @client.requests.length
    end
    [301, 302, 307, 308, 401, 403, 404].each do |status|
      client = transport([raw(status, { "location" => "https://evil.test/SECRET" }), raw])
      error = assert_failure { client.get(FIRST) }
      assert_equal 1, @client.requests.length
      refute_includes error.message, "SECRET"
      assert_empty @sleeps
    end
  end

  def test_transport_long_retry_after_and_retry_failures_are_not_success
    ["3", (Time.now + 3600).httpdate].each do |delay|
      client = transport([raw(429, { "retry-after" => delay }), raw])
      assert_failure(/\Arate limited; retry later\z/) { client.get(FIRST) }
      assert_equal 1, @client.requests.length
      assert_empty @sleeps
    end
    client = transport([raw(503), IOError.new("SECRET response body")])
    error = assert_failure { client.get(FIRST) }
    refute_includes error.message, "SECRET"
    client = transport([raw(429, { "retry-after" => "SECRET" })])
    error = assert_failure { client.get(FIRST) }
    refute_includes error.message, "SECRET"
  end

  def test_streaming_response_and_total_byte_caps_and_utf8
    client = transport([raw(200, {}, ["ab", "cd"])], max_response_bytes: 3)
    assert_failure(/byte limit/) { client.get(FIRST) }
    client = transport([raw(200, {}, ["abc"]), raw(200, {}, ["def"])], max_total_bytes: 5)
    assert_equal "abc", client.get(FIRST)["body"]
    assert_failure(/byte limit/) { client.get(SECOND) }
    client = transport([raw(503, {}, ["abc", "def"]), raw], max_response_bytes: 5)
    assert_failure(/byte limit/) { client.get(FIRST) }
    assert_equal 1, @client.requests.length
    client = transport([raw(200, {}, ["\xff".b])])
    assert_failure(/UTF-8/) { client.get(FIRST) }
    client = transport([raw(200, {}, ["\xc3".b, "\xa9".b])])
    assert_equal "\u00e9", client.get(FIRST)["body"]
  end

  def test_request_caps_include_retries_and_reset_per_source
    client = transport([raw(503), raw], max_requests: 1)
    assert_failure(/request limit/) { client.get(FIRST) }
    client.start_source!
    assert_equal 200, client.get(FIRST)["status"]
    assert_equal 2, @client.requests.length
    client = transport(Array.new(51) { raw })
    50.times { client.get(FIRST) }
    assert_failure(/request limit/) { client.get(FIRST) }
    assert_equal 50, @client.requests.length
  end

  def test_deadlines_and_timeouts_never_return_success_or_retry
    now = 0.0
    client = transport([raw(200) { now = 121 }], clock: -> { now })
    assert_failure(/deadline/) { client.get(FIRST) }
    now = 0.0
    client = transport([raw], clock: -> { now })
    now = 121
    assert_failure(/deadline/) { client.get(FIRST) }
    assert_empty @connections
    [Net::OpenTimeout.new("SECRET"), Net::ReadTimeout.new("SECRET"), IOError.new("SECRET")].each do |exception|
      client = transport([exception, raw])
      error = assert_failure { client.get(FIRST) }
      refute_includes error.message, "SECRET"
      assert_equal 1, @client.requests.length
      assert_empty @sleeps
    end
  end

  def test_deadline_includes_retry_wait_and_final_parsing
    now = 0.0
    client = transport([raw(429, { "retry-after" => "2" }) { now = 119 }], clock: -> { now })
    assert_failure(/deadline/) { client.get(FIRST) }
    assert_empty @sleeps
    fixture = FixtureTransport.new(FIRST => [ok([])])
    def fixture.check_deadline!
      raise ArcanaCollect::Error, "source deadline exceeded"
    end
    assert_failure(/deadline/) { ArcanaCollect::Adapters.new(transport: fixture).collect(GH, retain_from: CUTOFF) }
  end
end
