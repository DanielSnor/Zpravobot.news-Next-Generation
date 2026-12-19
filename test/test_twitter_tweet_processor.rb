#!/usr/bin/env ruby
# frozen_string_literal: true

# Test: TwitterTweetProcessor — Unified Twitter Pipeline (TASK-10)
# ================================================================
# Testuje Tier určení, Nitter fetch + retry, Syndication fallback,
# Tier 3 fallback_post a threading (základní i pokročilé).
# Bez HTTP a DB — všechny závislosti jsou mockované.
#
# Run: ruby test/test_twitter_tweet_processor.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'stringio'

# ============================================================
# Mocks — definovány před načtením reálných souborů,
# aby nebyl načten PG/DB kód.
# ============================================================

module State
  class StateManager
    def find_recent_thread_parent(_source_id); nil; end
    def mark_published(**opts); nil; end
    def published?(_source_id, _post_id); false; end
    def log_publish(**opts); nil; end
    def log_skip(**opts); nil; end
    def add_to_edit_buffer(**opts); nil; end
    def find_by_text_hash(*args); nil; end
    def find_recent_buffer_entries(*args); []; end
    def update_edit_buffer_mastodon_id(*args); nil; end
    def mark_edit_superseded(*args); nil; end
    def cleanup_edit_buffer(**opts); 0; end
  end
end

module Config
  class ConfigLoader
    def load_global_config
      { mastodon: { instance: 'https://test.social' }, url: { no_trim_domains: [] } }
    end

    def account_source_ids(source_id) = [source_id]

    def mastodon_credentials(_account_id)
      { token: 'test_token' }
    end
  end
end

# MastodonPublisher stub (načítán PostProcessorem)
module Publishers
  class MastodonPublisher
    MAX_MEDIA_COUNT = 4 unless defined?(MAX_MEDIA_COUNT)

    def initialize(instance_url:, access_token:); end

    def publish(text, media_ids: [], visibility: 'public', in_reply_to_id: nil)
      { 'id' => "masto_#{rand(99_999)}" }
    end

    def upload_media_from_url(url, description: nil)
      "media_#{rand(999)}"
    end

    def upload_media_parallel(items)
      items.map { "media_#{rand(999)}" }
    end
  end
end

# ============================================================
# Načtení reálného kódu
# ============================================================
require_relative '../lib/processors/twitter_tweet_processor'
require_relative '../lib/models/post'
require_relative '../lib/models/author'
require_relative '../lib/models/media'

# Zrychlení retry smyček (RETRY_DELAYS je frozen — musíme použít remove_const)
original_verbose = $VERBOSE
$VERBOSE = nil
Processors::TwitterTweetProcessor.send(:remove_const, :RETRY_DELAYS)
Processors::TwitterTweetProcessor.const_set(:RETRY_DELAYS, [0, 0, 0].freeze)
$VERBOSE = original_verbose

# ============================================================
# Test Framework
# ============================================================

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  \e[32m\u2713\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m\u2717\e[0m #{name}"
    puts "    Expected: #{expected.inspect}"
    puts "    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

def section(title)
  puts
  puts "--- #{title} ---"
end

def quiet
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

# ============================================================
# Mock PostResult a PostProcessor
# ============================================================

class PostResultMock
  attr_reader :mastodon_id

  def initialize(status, mastodon_id)
    @status = status
    @mastodon_id = mastodon_id
  end

  def published?;    @status == :published;    end
  def skipped?;      @status == :skipped;      end
  def failed?;       @status == :failed;       end
  def rate_limited?; @status == :rate_limited; end
end

class TrackingPostProcessor
  attr_reader :last_post, :last_in_reply_to, :call_count

  SENTINEL = :not_called

  def initialize(status: :published, mastodon_id: 'masto_test_123')
    @result = PostResultMock.new(status, mastodon_id)
    @last_post = nil
    @last_in_reply_to = SENTINEL
    @call_count = 0
  end

  def process(post, _source_config, extra_options = {})
    @last_post = post
    @last_in_reply_to = extra_options[:in_reply_to_id]
    @call_count += 1
    @result
  end
end

# ============================================================
# Helpers
# ============================================================

def make_processor(post_processor:)
  Processors::TwitterTweetProcessor.new(
    state_manager: State::StateManager.new,
    config_loader: Config::ConfigLoader.new,
    nitter_instance: 'http://nitter.test:8080',
    post_processor: post_processor
  )
end

def source_config(overrides = {})
  base = {
    id: 'test_source',
    platform: 'twitter',
    source: { handle: 'testuser', nitter_instance: nil },
    nitter_processing: { enabled: true },
    thread_handling: { enabled: false },
    target: {
      mastodon_account: 'betabot',
      mastodon_instance: 'https://test.social',
      visibility: 'public'
    },
    filtering: {},
    formatting: { max_length: 500 },
    url: {}
  }
  base.merge(overrides)
end

def make_post(id: '123456789', text: 'Test tweet', is_thread_post: false)
  Post.new(
    id: id,
    platform: 'twitter',
    url: "https://x.com/testuser/status/#{id}",
    text: text,
    author: Author.new(
      username: 'testuser',
      display_name: 'Test User',
      url: 'https://x.com/testuser'
    ),
    published_at: Time.now,
    media: [],
    is_reply: false,
    is_repost: false,
    is_quote: false,
    is_thread_post: is_thread_post
  )
end

# Stubuje fetch metody na instanci procesoru (bez HTTP)
def stub_fetches(processor, nitter_result:, syndication_result: nil)
  processor.define_singleton_method(:fetch_from_nitter_with_retry) do |_post_id, _username, _config, **_opts|
    nitter_result
  end
  processor.define_singleton_method(:fetch_from_syndication) do |_post_id, _username, _config, _fallback|
    syndication_result
  end
end

# ============================================================
# 1. Tier determination — nitter_processing enabled/disabled
# ============================================================

section "1. Tier determination"

# nitter_processing: enabled → Nitter fetch zavolán, vrátí post
pp1 = TrackingPostProcessor.new
proc1 = make_processor(post_processor: pp1)
nitter_post = make_post
stub_fetches(proc1, nitter_result: nitter_post)

result1 = quiet { proc1.process(post_id: '111', username: 'testuser', source_config: source_config) }
test "nitter enabled: returns :published", :published, result1
test "nitter enabled: PostProcessor dostane Nitter post", nitter_post, pp1.last_post

# nitter_processing: disabled → Syndication nil → fallback_post použit (Tier 3)
pp2 = TrackingPostProcessor.new
proc2 = make_processor(post_processor: pp2)
fallback = make_post(id: '222', text: 'IFTTT fallback')
cfg_no_nitter = source_config(nitter_processing: { enabled: false })
stub_fetches(proc2, nitter_result: nil, syndication_result: nil)

result2 = quiet { proc2.process(post_id: '222', username: 'testuser', source_config: cfg_no_nitter, fallback_post: fallback) }
test "nitter disabled, Syndication nil: returns :published (fallback_post)", :published, result2
test "nitter disabled, Syndication nil: PostProcessor dostane fallback_post", fallback, pp2.last_post

# nitter_processing: disabled, Syndication OK → Syndication post použit (Tier 1.5)
syndication_no_nitter = make_post(id: '222b', text: 'Syndication Tier 1.5')
pp2b = TrackingPostProcessor.new
proc2b = make_processor(post_processor: pp2b)
stub_fetches(proc2b, nitter_result: nil, syndication_result: syndication_no_nitter)

result2b = quiet { proc2b.process(post_id: '222b', username: 'testuser', source_config: cfg_no_nitter, fallback_post: fallback) }
test "nitter disabled, Syndication OK: returns :published (Tier 1.5)", :published, result2b
test "nitter disabled, Syndication OK: PostProcessor dostane Syndication post", syndication_no_nitter, pp2b.last_post

# nitter_processing: disabled, bez fallback_post, Syndication nil → :skipped
pp3 = TrackingPostProcessor.new
proc3 = make_processor(post_processor: pp3)
stub_fetches(proc3, nitter_result: nil, syndication_result: nil)
result3 = quiet { proc3.process(post_id: '333', username: 'testuser', source_config: cfg_no_nitter) }
test "nitter disabled, no fallback_post: returns :skipped", :skipped, result3
test "nitter disabled, no fallback_post: PostProcessor nevolán", 0, pp3.call_count

# ============================================================
# 2. Syndication fallback (Nitter fail → Syndication OK)
# ============================================================

section "2. Syndication fallback"

syndication_post = make_post(id: '444', text: 'Syndication post')

pp4 = TrackingPostProcessor.new
proc4 = make_processor(post_processor: pp4)
stub_fetches(proc4, nitter_result: nil, syndication_result: syndication_post)

result4 = quiet { proc4.process(post_id: '444', username: 'testuser', source_config: source_config) }
test "syndication fallback: Nitter nil → Syndication použit", :published, result4
test "syndication fallback: PostProcessor dostane Syndication post", syndication_post, pp4.last_post

# Syndication taky nil → fallback_post (Tier 3)
fallback_tier3 = make_post(id: '555', text: 'Tier 3 IFTTT')
pp5 = TrackingPostProcessor.new
proc5 = make_processor(post_processor: pp5)
stub_fetches(proc5, nitter_result: nil, syndication_result: nil)

result5 = quiet { proc5.process(post_id: '555', username: 'testuser', source_config: source_config, fallback_post: fallback_tier3) }
test "Tier 3: Nitter + Syndication nil → fallback_post použit", :published, result5
test "Tier 3: PostProcessor dostane fallback_post", fallback_tier3, pp5.last_post

# Všechny selhaly, bez fallback_post → :skipped
pp6 = TrackingPostProcessor.new
proc6 = make_processor(post_processor: pp6)
stub_fetches(proc6, nitter_result: nil, syndication_result: nil)

result6 = quiet { proc6.process(post_id: '666', username: 'testuser', source_config: source_config) }
test "all fail, no fallback_post: returns :skipped", :skipped, result6
test "all fail, no fallback_post: PostProcessor nevolán", 0, pp6.call_count

# ============================================================
# 3. Nitter retry behavior
# ============================================================

section "3. Nitter retry"

# Nitter vrátí nil 2×, potom post → úspěch (RETRY_ATTEMPTS = 3)
retry_call_count = 0
retry_post = make_post(id: '777', text: 'Retry success')

pp7 = TrackingPostProcessor.new
proc7 = make_processor(post_processor: pp7)
mock_adapter = Object.new
mock_adapter.define_singleton_method(:fetch_single_post) do |_id, **_opts|
  retry_call_count += 1
  retry_call_count < 3 ? nil : retry_post
end
proc7.define_singleton_method(:get_twitter_adapter) { |_u, _c| mock_adapter }
proc7.define_singleton_method(:fetch_from_syndication) { |_id, _u, _c, _fb| nil }

result7 = quiet { proc7.process(post_id: '777', username: 'testuser', source_config: source_config) }
test "retry: úspěch na 3. pokus", :published, result7
test "retry: adaptér volán 3× (RETRY_ATTEMPTS)", 3, retry_call_count
test "retry: vrácen správný post", retry_post, pp7.last_post

# Nitter vyhazuje výjimku → necrashuje, přejde na Syndication
pp8 = TrackingPostProcessor.new
proc8 = make_processor(post_processor: pp8)
error_adapter = Object.new
error_adapter.define_singleton_method(:fetch_single_post) { |_, **_opts| raise StandardError, 'Nitter down' }
proc8.define_singleton_method(:get_twitter_adapter) { |_u, _c| error_adapter }
syndication_recovery = make_post(id: '888', text: 'Syndication recovery')
proc8.define_singleton_method(:fetch_from_syndication) { |_id, _u, _c, _fb| syndication_recovery }

result8 = quiet { proc8.process(post_id: '888', username: 'testuser', source_config: source_config) }
test "retry: Nitter raises → přechod na Syndication", :published, result8
test "retry: Syndication recovery post použit", syndication_recovery, pp8.last_post

# ============================================================
# 4. PostProcessor result propagation
# ============================================================

section "4. PostProcessor result propagation"

pp_skip = TrackingPostProcessor.new(status: :skipped)
proc_skip = make_processor(post_processor: pp_skip)
stub_fetches(proc_skip, nitter_result: make_post)

result_skip = quiet { proc_skip.process(post_id: '901', username: 'testuser', source_config: source_config) }
test "PostProcessor :skipped propaguje", :skipped, result_skip

pp_fail = TrackingPostProcessor.new(status: :failed)
proc_fail = make_processor(post_processor: pp_fail)
stub_fetches(proc_fail, nitter_result: make_post)

result_fail = quiet { proc_fail.process(post_id: '902', username: 'testuser', source_config: source_config) }
test "PostProcessor :failed propaguje", :failed, result_fail

# ============================================================
# 5. Základní threading (thread_handling: enabled: false)
# ============================================================

section "5. Základní threading (ThreadingSupport)"

# Non-thread post → in_reply_to_id nil
regular_post = make_post(id: '501', is_thread_post: false)
pp_basic1 = TrackingPostProcessor.new
proc_basic1 = make_processor(post_processor: pp_basic1)
stub_fetches(proc_basic1, nitter_result: regular_post)

quiet { proc_basic1.process(post_id: '501', username: 'testuser', source_config: source_config) }
test "basic threading: non-thread post → in_reply_to nil", nil, pp_basic1.last_in_reply_to

# Thread post, cache prázdná → in_reply_to nil (začátek vlákna)
thread_post_obj = make_post(id: '502', is_thread_post: true)
pp_basic2 = TrackingPostProcessor.new
proc_basic2 = make_processor(post_processor: pp_basic2)
stub_fetches(proc_basic2, nitter_result: thread_post_obj)

quiet { proc_basic2.process(post_id: '502', username: 'testuser', source_config: source_config) }
test "basic threading: thread_post, prázdná cache → in_reply_to nil", nil, pp_basic2.last_in_reply_to

# Thread post, parent v cache → in_reply_to z cache
thread_post_cached = make_post(id: '503', is_thread_post: true)
pp_basic3 = TrackingPostProcessor.new(mastodon_id: 'masto_cached_503')
proc_basic3 = make_processor(post_processor: pp_basic3)
stub_fetches(proc_basic3, nitter_result: thread_post_cached)
# Naseed thread_cache: tuple key [source_id, author_handle] → mastodon_id
proc_basic3.instance_variable_get(:@thread_cache)[['test_source', 'testuser']] = 'masto_parent_456'

quiet { proc_basic3.process(post_id: '503', username: 'testuser', source_config: source_config) }
test "basic threading: thread_post, parent v cache → in_reply_to z cache", 'masto_parent_456', pp_basic3.last_in_reply_to

# ============================================================
# 6. Pokročilé threading (thread_handling: enabled: true)
# ============================================================

section "6. Pokročilé threading (TwitterThreadProcessor)"

cfg_advanced = source_config(thread_handling: { enabled: true })
advanced_post = make_post(id: '601')
pp_adv = TrackingPostProcessor.new

proc_adv = make_processor(post_processor: pp_adv)
stub_fetches(proc_adv, nitter_result: advanced_post)

mock_thread_proc = Object.new
mock_thread_proc.define_singleton_method(:process) do |_source_id, _post_id, _username|
  { in_reply_to_id: 'masto_thread_parent', is_thread: true, chain_length: 2 }
end
proc_adv.define_singleton_method(:get_thread_processor) { |_| mock_thread_proc }

quiet { proc_adv.process(post_id: '601', username: 'testuser', source_config: cfg_advanced) }
test "advanced threading: in_reply_to_id z TwitterThreadProcessor", 'masto_thread_parent', pp_adv.last_in_reply_to

# Pokročilé threading: Nitter fail + fallback_post → in_reply_to_id zachován
fallback_adv = make_post(id: '602')
pp_adv2 = TrackingPostProcessor.new
proc_adv2 = make_processor(post_processor: pp_adv2)
stub_fetches(proc_adv2, nitter_result: nil, syndication_result: nil)
mock_thread_proc2 = Object.new
mock_thread_proc2.define_singleton_method(:process) do |_s, _p, _u|
  { in_reply_to_id: 'masto_thread_fallback', is_thread: true }
end
proc_adv2.define_singleton_method(:get_thread_processor) { |_| mock_thread_proc2 }

result_adv2 = quiet { proc_adv2.process(post_id: '602', username: 'testuser', source_config: cfg_advanced, fallback_post: fallback_adv) }
test "advanced threading: Nitter fail + fallback_post → published", :published, result_adv2
test "advanced threading: Nitter fail + fallback_post zachovává in_reply_to_id", 'masto_thread_fallback', pp_adv2.last_in_reply_to

# ============================================================
# 7. Error handling
# ============================================================

section "7. Error handling"

pp_err = TrackingPostProcessor.new
proc_err = make_processor(post_processor: pp_err)
proc_err.define_singleton_method(:fetch_from_nitter_with_retry) { |_, _, _| raise StandardError, 'Unexpected crash' }
proc_err.define_singleton_method(:fetch_from_syndication) { |_, _, _, _| raise StandardError, 'Also crashed' }

result_err = quiet { proc_err.process(post_id: '999', username: 'testuser', source_config: source_config) }
test "StandardError v fetch cascade: returns :failed", :failed, result_err

# ============================================================
# 8. Tier 2 video enrichment (enrich_video_from_syndication)
# ============================================================

section "8. Tier 2 video enrichment"

# Kritický regrese test:
# post.media je attr_reader (Array) — enrich musí použít replace, ne přiřazení.
# Pokud by byl použit `post.media = [...]`, vyvolá NoMethodError (zachycen rescuem)
# a post.media by zůstal beze změny (thumbnail místo mp4).

require_relative '../lib/services/syndication_media_fetcher'

# Nitter post s video_thumbnail (standardní případ — Nitter proxy video nezpřístupňuje)
video_nitter_post = Post.new(
  id: 'vid_001',
  platform: 'twitter',
  url: 'https://x.com/testuser/status/vid_001',
  text: 'Video tweet',
  author: Author.new(username: 'testuser', display_name: 'Test User', url: 'https://x.com/testuser'),
  published_at: Time.now,
  media: [Media.new(type: 'video_thumbnail', url: 'https://pbs.twimg.com/thumb.jpg', alt_text: '🎬 Video')],
  has_video: true
)

pp_vid = TrackingPostProcessor.new
proc_vid = make_processor(post_processor: pp_vid)

# Stub nitter = video_nitter_post, syndication = nil (enrichment se testuje zvlášť)
stub_fetches(proc_vid, nitter_result: video_nitter_post, syndication_result: nil)

# Stub enrich_video_from_syndication: volá SyndicationMediaFetcher přímo
# → nahradíme celou metodu abychom ji otestovali přímo
enrichment_called = false
proc_vid.define_singleton_method(:enrich_video_from_syndication) do |post, post_id, source_cfg|
  enrichment_called = true
  # Simuluj úspěšný Syndication fetch + replace (klíčová oprava)
  post.media.replace([Media.new(type: 'video', url: 'https://video.twimg.com/best.mp4', alt_text: 'Video tweet')])
end

quiet { proc_vid.process(post_id: 'vid_001', username: 'testuser', source_config: source_config) }

test "Tier 2 enrichment: enrich_video_from_syndication voláno", true, enrichment_called
test "Tier 2 enrichment: post.media nahrazeno mp4 (replace funguje)", 'https://video.twimg.com/best.mp4', pp_vid.last_post&.media&.first&.url
test "Tier 2 enrichment: media type je 'video'", 'video', pp_vid.last_post&.media&.first&.type

# Ověř přímo že post.media.replace funguje na Post (attr_reader)
raw_post = Post.new(
  id: 'r1', platform: 'twitter', url: 'https://x.com/u/status/r1',
  text: 'test', author: Author.new(username: 'u', display_name: 'U', url: 'https://x.com/u'),
  published_at: Time.now, media: [Media.new(type: 'video_thumbnail', url: 'https://thumb.jpg', alt_text: '')]
)
new_media = Media.new(type: 'video', url: 'https://video.twimg.com/mp4', alt_text: 'alt')
raw_post.media.replace([new_media])
test "Post.media.replace: funguje (attr_reader je mutable Array)", new_media, raw_post.media.first

# Ověř že post.media= by vyvolalo NoMethodError (dokumentace toho proč replace)
no_method_raised = false
begin
  raw_post.send(:media=, [])
rescue NoMethodError
  no_method_raised = true
end
test "Post.media= vyvolá NoMethodError (proto replace)", true, no_method_raised

# ============================================================
# 9. Thumbnail-only video: URL na originál
# ============================================================
#
# Příčina č. 1: Syndication vrátí jen video_thumbnail (žádné video_url).
# Thumbnail se nahraje jako type:'image' → media_ids není prázdný →
# fallback blok (media_ids.empty? && has_real_video) se nespustí.
# Formatter pro Tier 1.5/2 URL nepřidá. Fix: nový blok v publish_post
# kontroluje raw[:video_thumbnail_only] a URL přidá vždy.

section "9. Thumbnail-only video: URL na originál"

# --- Unit: build_syndication_post nastaví video_thumbnail_only správně ---

syndi_thumb_only = {
  success: true, username: 'videouser', display_name: 'Video User',
  created_at: '2025-01-01T12:00:00Z',
  text: 'Check this video!', photos: [],
  video_url: nil, video_url_variants: [],
  video_thumbnail: 'https://pbs.twimg.com/ext_tw_video_thumb/123/pu/img/thumb.jpg',
  poll_data: nil, card_image: nil
}
syndi_with_video = syndi_thumb_only.merge(
  video_url: 'https://video.twimg.com/tweet_video/abc.mp4',
  video_url_variants: ['https://video.twimg.com/tweet_video/abc.mp4']
)

cfg_thumb = source_config(url: { replace_to: 'x.com' })
build_proc9 = make_processor(post_processor: TrackingPostProcessor.new)

post_thumb_only = build_proc9.send(:build_syndication_post, 'thumbonly_001', 'videouser', cfg_thumb, syndi_thumb_only, nil)
post_with_video = build_proc9.send(:build_syndication_post, 'vidurl_002',   'videouser', cfg_thumb, syndi_with_video, nil)

test "build_syndication_post: thumbnail-only → raw[:video_thumbnail_only] true",
     true,  post_thumb_only.raw[:video_thumbnail_only]
test "build_syndication_post: video_url present → raw[:video_thumbnail_only] false",
     false, post_with_video.raw[:video_thumbnail_only]
test "build_syndication_post: thumbnail-only → media type 'image'",
     'image', post_thumb_only.media.first&.type
test "build_syndication_post: video_url → media type 'video'",
     'video', post_with_video.media.first&.type

# --- Integration: publish_post přidá URL do textu při thumbnail-only ---
#
# Volá publish_post přímo (bez full pipeline) přes send,
# aby se obešlo formátování a testoval se pouze URL-append.

class CapturingPublisher
  attr_reader :last_text, :last_media_ids
  MAX_MEDIA_COUNT = 4

  def initialize; @last_text = nil; @last_media_ids = nil; end

  def upload_media_parallel(items, **_opts)
    items.map { |_| "mid_#{rand(999)}" }
  end

  def upload_media_from_url(url, description: nil); 'mid_thumb'; end

  def publish(text, media_ids: [], visibility: 'public', in_reply_to_id: nil)
    @last_text      = text
    @last_media_ids = media_ids
    { 'id' => 'masto_thumb_test' }
  end
end

cap_pub = CapturingPublisher.new
pp_direct = Processors::PostProcessor.new(
  state_manager: State::StateManager.new,
  config_loader: Config::ConfigLoader.new
)
pp_direct.define_singleton_method(:get_publisher) { |_cfg| cap_pub }
pp_direct.define_singleton_method(:upload_dummy_transparent_image) { |_pub| nil }

# Formatted text without tweet URL (as Tier 1.5/2 formatter would produce)
thumb_formatted_text = "Check this video!"

quiet { pp_direct.send(:publish_post, thumb_formatted_text, post_thumb_only, cfg_thumb) }

test "thumbnail-only publish: text obsahuje tweet URL (x.com)",
     true, cap_pub.last_text&.include?('x.com/videouser/status/thumbonly_001')
test "thumbnail-only publish: text obsahuje prefix 🎬",
     true, cap_pub.last_text&.include?('🎬')
test "thumbnail-only publish: thumbnail nahrán jako médium",
     true, cap_pub.last_media_ids&.any?

# --- URL se nepřidá znovu když už ji formatter vložil (video_url_added guard) ---

post_url_already = build_proc9.send(:build_syndication_post, 'urldup_003', 'videouser', cfg_thumb, syndi_thumb_only, nil)
post_url_already.raw[:video_url_added] = true

cap_pub2 = CapturingPublisher.new
pp_dup = Processors::PostProcessor.new(
  state_manager: State::StateManager.new,
  config_loader: Config::ConfigLoader.new
)
pp_dup.define_singleton_method(:get_publisher) { |_cfg| cap_pub2 }
pp_dup.define_singleton_method(:upload_dummy_transparent_image) { |_pub| nil }

already_text = "Check this video!\n🎬 https://x.com/videouser/status/urldup_003"

quiet { pp_dup.send(:publish_post, already_text, post_url_already, cfg_thumb) }

url_count = cap_pub2.last_text.to_s.scan(%r{x\.com/videouser/status/urldup_003}).size
test "thumbnail-only: URL se nepřidá znovu pokud video_url_added true",
     1, url_count

# ============================================================
# 10. Video shown only as a still image: link to the original
# ============================================================
#
# Syndication does not answer (HTTP 403) → fallback_post or the Nitter post keeps
# just the preview frame, which uploads fine as a picture.

section "10. Still image instead of video: URL na originál"

def publish_still(media, has_video:, text: 'Watch this', cfg: nil, raw: {})
  cap = CapturingPublisher.new
  pp_ = Processors::PostProcessor.new(state_manager: State::StateManager.new,
                                      config_loader: Config::ConfigLoader.new)
  pp_.define_singleton_method(:get_publisher) { |_cfg| cap }
  pp_.define_singleton_method(:upload_dummy_transparent_image) { |_pub| nil }
  post = Post.new(
    id: 'still_1', platform: 'twitter', url: 'https://x.com/u/status/still_1', text: text,
    author: Author.new(username: 'u', display_name: 'U', url: 'https://x.com/u'),
    published_at: Time.now, media: media, has_video: has_video, raw: raw
  )
  quiet { pp_.send(:publish_post, text, post, cfg || source_config(url: { replace_to: 'x.com' })) }
  cap.last_text
end

frame = Media.new(type: 'image', url: 'https://pbs.twimg.com/amplify_video_thumb/1/img/a.jpg', alt_text: '')
thumb = Media.new(type: 'video_thumbnail', url: 'https://pbs.twimg.com/ext_tw_video_thumb/1/img/a.jpg', alt_text: '')
mp4   = Media.new(type: 'video', url: 'https://video.twimg.com/a.mp4', alt_text: '')
link  = "Watch this\n🎬 https://x.com/u/status/still_1"

test "has_video + still image: link added", link, publish_still([frame], has_video: true)
test "video_thumbnail media only: link added", link, publish_still([thumb], has_video: false)
test "real video uploaded: no link", 'Watch this', publish_still([mp4], has_video: true)
test "plain picture: no link", 'Watch this', publish_still([frame], has_video: false)
test "link already in text: not repeated", link, publish_still([frame], has_video: true, text: link)

long_text = 'slovo ' * 82
short_cfg = source_config(url: { replace_to: 'x.com' }, truncation: { max_length: 500 })
fitted = publish_still([frame], has_video: true, text: long_text.strip, cfg: short_cfg)
test "500-char bot: post still fits", true, fitted.length <= 500
test "500-char bot: link survives the trim", true, fitted.end_with?("\n🎬 https://x.com/u/status/still_1")

# ============================================================
# 11. Video from Nitter: too large → preview frame and link
# ============================================================

section "11. Video z Nitteru, které neprojde nahráním"

class RejectingVideoPublisher < CapturingPublisher
  attr_reader :thumbnails, :offered
  def upload_media_parallel(items, **_opts)
    @offered = items.map { |i| i[:url] }
    items.any? { |i| i[:url].include?('.mp4') } ? [] : super
  end

  def upload_media_from_url(url, description: nil)
    (@thumbnails ||= []) << url
    'mid_thumb'
  end
end

def publish_video(text:, media:)
  pub = RejectingVideoPublisher.new
  pp_ = Processors::PostProcessor.new(state_manager: State::StateManager.new,
                                      config_loader: Config::ConfigLoader.new)
  pp_.define_singleton_method(:get_publisher) { |_cfg| pub }
  pp_.define_singleton_method(:upload_dummy_transparent_image) { |_pub| nil }
  post = Post.new(
    id: 'big_1', platform: 'twitter', url: 'https://x.com/u/status/big_1', text: text,
    author: Author.new(username: 'u', display_name: 'U', url: 'https://x.com/u'),
    published_at: Time.now, media: media, has_video: true, raw: { source: 'nitter_html' }
  )
  result = quiet { pp_.send(:publish_post, text, post, source_config(url: { replace_to: 'x.com' })) }
  [pub, result]
end

big    = Media.new(type: 'video', url: 'https://video.twimg.com/big.mp4', alt_text: '')
second = Media.new(type: 'video', url: 'https://video.twimg.com/second.mp4', alt_text: '')
poster = Media.new(type: 'video_thumbnail', url: 'https://nitter.test/pic/amplify_video_thumb%2F1.jpg', alt_text: '')

pub, = publish_video(text: 'Big one', media: [poster, big, second])
test "too large: preview frame uploaded", [poster.url], pub.thumbnails
test "too large: post has the frame", ['mid_thumb'], pub.last_media_ids
test "too large: link added", "Big one\n🎬 https://x.com/u/status/big_1", pub.last_text
test "two videos: only the first is offered", [big.url], pub.offered

pub, result = publish_video(text: '', media: [big, poster])
test "video-only tweet: published, not skipped", true, result[:success]
test "video-only tweet: link in the text", true, pub.last_text.to_s.include?('https://x.com/u/status/big_1')

# ============================================================
# Summary
# ============================================================

puts
puts "=" * 60
if $failed == 0
  puts "\e[32m\u2705 All #{$passed} tests passed!\e[0m"
else
  puts "\e[31m\u274c #{$failed} failed, #{$passed} passed\e[0m"
end
puts "=" * 60

exit($failed > 0 ? 1 : 0)
