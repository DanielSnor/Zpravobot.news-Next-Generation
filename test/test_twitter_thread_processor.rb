#!/usr/bin/env ruby
# frozen_string_literal: true

# Test Processors::TwitterThreadProcessor — HTML parsing (Phase 10.5)
# Tests has_thread_chain? and extract_thread_chain (no HTTP/DB)
# Run: ruby test/test_twitter_thread_processor.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/processors/twitter_thread_processor'

puts "=" * 60
puts "TwitterThreadProcessor Tests (offline)"
puts "=" * 60
puts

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

# =============================================================================
# Create a minimal processor instance (mocks for deps we don't use)
# =============================================================================
MockSM = Struct.new(:x)
MockTA = Struct.new(:x)

proc = Processors::TwitterThreadProcessor.new(
  state_manager: MockSM.new,
  twitter_adapter: MockTA.new,
  publish_post: nil,
  nitter_instance: 'https://nitter.example.com'
)

# =============================================================================
# Constants
# =============================================================================
section("Constants")

test("MAX_CHAIN_DEPTH is 10", 10, Processors::TwitterThreadProcessor::MAX_CHAIN_DEPTH)
test("RETRY_ATTEMPTS is 3", 3, Processors::TwitterThreadProcessor::RETRY_ATTEMPTS)

# =============================================================================
# has_thread_chain?
# =============================================================================
section("has_thread_chain?")

test("nil returns false", false, proc.has_thread_chain?(nil))
test("empty string returns false", false, proc.has_thread_chain?(''))
test("HTML without before-tweet returns false", false, proc.has_thread_chain?('<div>hello</div>'))

thread_html = <<~HTML
  <div class="before-tweet thread-line">
    <div class="timeline-item " data-username="alice">
      <a class="tweet-link" href="/alice/status/123#m"></a>
      <div class="tweet-content media-body" dir="auto">First tweet</div>
    </div>
  </div>
  <div id="m" class="main-tweet">Main tweet</div>
HTML
test("HTML with before-tweet + timeline-item returns true", true, proc.has_thread_chain?(thread_html))

no_timeline_html = <<~HTML
  <div class="before-tweet thread-line">
    <div>no timeline-item class</div>
  </div>
  <div class="main-tweet">Main</div>
HTML
test("before-tweet without timeline-item returns false", false, proc.has_thread_chain?(no_timeline_html))

# =============================================================================
# extract_thread_chain
# =============================================================================
section("extract_thread_chain")

# Single tweet in chain
single_chain_html = <<~HTML
  <div class="before-tweet thread-line">
    <div class="timeline-item " data-username="Alice">
      <a class="tweet-link" href="/Alice/status/111#m"></a>
      <div class="tweet-content media-body" dir="auto">Hello world</div>
    </div>
  </div>
  <div id="m" class="main-tweet">Main tweet here</div>
HTML

chain = proc.extract_thread_chain(single_chain_html)
test("extracts 1 tweet from single chain", 1, chain.length)
test("extracts tweet ID", '111', chain[0][:id])
test("extracts username (downcased)", 'alice', chain[0][:username])
test("extracts text preview", true, chain[0][:text_preview].include?('Hello world'))

# Empty before-tweet -> empty array
empty_before_html = <<~HTML
  <div class="before-tweet thread-line">
  </div>
  <div id="m" class="main-tweet">Main</div>
HTML
test("empty before-tweet returns empty array", [], proc.extract_thread_chain(empty_before_html))

# Multiple tweets in chain -> correct order (oldest first)
multi_chain_html = <<~HTML
  <div class="before-tweet thread-line">
    <div class="timeline-item " data-username="bob">
      <a class="tweet-link" href="/bob/status/100#m"></a>
      <div class="tweet-content media-body" dir="auto">First tweet</div>
    </div>
    <div class="timeline-item " data-username="bob">
      <a class="tweet-link" href="/bob/status/200#m"></a>
      <div class="tweet-content media-body" dir="auto">Second tweet</div>
    </div>
    <div class="timeline-item " data-username="bob">
      <a class="tweet-link" href="/bob/status/300#m"></a>
      <div class="tweet-content media-body" dir="auto">Third tweet</div>
    </div>
  </div>
  <div id="m" class="main-tweet">Main</div>
HTML

multi = proc.extract_thread_chain(multi_chain_html)
test("extracts 3 tweets from multi chain", 3, multi.length)
test("first tweet ID is 100 (oldest first)", '100', multi[0][:id])
test("last tweet ID is 300", '300', multi[2][:id])

# Chain longer than MAX_CHAIN_DEPTH -> trimmed to last 10
items = (1..15).map do |i|
  <<~ITEM
    <div class="timeline-item " data-username="carol">
      <a class="tweet-link" href="/carol/status/#{i}#m"></a>
      <div class="tweet-content media-body" dir="auto">Tweet #{i}</div>
    </div>
  ITEM
end

long_html = <<~HTML
  <div class="before-tweet thread-line">
    #{items.join}
  </div>
  <div id="m" class="main-tweet">Main</div>
HTML

long_chain = proc.extract_thread_chain(long_html)
test("chain trimmed to MAX_CHAIN_DEPTH (10)", 10, long_chain.length)
test("keeps most recent (last) tweets", '15', long_chain.last[:id])
test("oldest kept is #6", '6', long_chain.first[:id])

# UTF-8 characters in text
utf8_html = <<~HTML
  <div class="before-tweet thread-line">
    <div class="timeline-item " data-username="dan">
      <a class="tweet-link" href="/dan/status/999#m"></a>
      <div class="tweet-content media-body" dir="auto">Příliš žluťoučký 🇨🇿</div>
    </div>
  </div>
  <div id="m" class="main-tweet">Main</div>
HTML

utf8_chain = proc.extract_thread_chain(utf8_html)
test("UTF-8 chars in text are preserved", true, utf8_chain[0][:text_preview].include?('Příliš'))

# HTML tags in tweet content are stripped
html_in_content = <<~HTML
  <div class="before-tweet thread-line">
    <div class="timeline-item " data-username="eve">
      <a class="tweet-link" href="/eve/status/555#m"></a>
      <div class="tweet-content media-body" dir="auto">Hello <b>bold</b> and <a href="#">link</a></div>
    </div>
  </div>
  <div id="m" class="main-tweet">Main</div>
HTML

html_chain = proc.extract_thread_chain(html_in_content)
test("HTML tags stripped from content", false, html_chain[0][:text_preview].include?('<b>'))
test("text content preserved after stripping", true, html_chain[0][:text_preview].include?('bold'))

# No before-tweet section at all -> empty
test("no before-tweet section returns empty", [], proc.extract_thread_chain('<div class="main-tweet">Main</div>'))

# =============================================================================
# Standalone tweet (no thread)
# =============================================================================
section("Standalone tweet")

standalone_html = <<~HTML
  <div class="main-thread">
    <div id="m" class="main-tweet">
      <div class="tweet-content">Just a regular tweet</div>
    </div>
  </div>
HTML

test("standalone tweet has no thread chain", false, proc.has_thread_chain?(standalone_html))

# =============================================================================
# sanitize_encoding (private, test via send)
# =============================================================================
section("sanitize_encoding")

test("nil returns empty string", '', proc.send(:sanitize_encoding, nil))
test("valid UTF-8 passes through", 'Hello', proc.send(:sanitize_encoding, 'Hello'))
test("Czech chars pass through", 'Příliš žluťoučký', proc.send(:sanitize_encoding, 'Příliš žluťoučký'))

# Simulate ASCII-8BIT string (like Nitter response)
binary_str = "Hello \x80\xFF world".dup.force_encoding('ASCII-8BIT')
sanitized = proc.send(:sanitize_encoding, binary_str)
test("binary string sanitized to UTF-8", Encoding::UTF_8, sanitized.encoding)
test("invalid bytes replaced with ?", true, sanitized.include?('?'))
test("valid ASCII part preserved", true, sanitized.include?('Hello'))

# =============================================================================
# reconstruct_chain + dry_run
# Testovací prostředí míří na tytéž Mastodon účty jako produkce a v jeho
# schématu nic publikované není → bez dry_run by --dry-run doplnil vlákno naostro.
# =============================================================================
section("reconstruct_chain respektuje dry_run")

require_relative '../lib/models/post'
require_relative '../lib/models/author'
require_relative '../lib/processors/twitter_tweet_processor'

# Díly vlákna jdou skutečným PostProcessorem, falešný je jen Mastodon a evidence
class RecordingPublisher
  attr_reader :published, :replies, :visibilities
  def initialize = (@published, @replies, @visibilities = [], [], [])
  def publish(text, media_ids: [], visibility: nil, in_reply_to_id: nil, idempotency_key: nil)
    @published << text
    @replies << in_reply_to_id
    @visibilities << visibility
    { 'id' => "m#{@published.length}" }
  end
  def upload_media(*, **) = nil
end

class ChainStateManager
  attr_reader :marked
  def initialize = @marked = []
  def published?(_source_id, _post_id) = false
  def find_by_post_id(_source_id, _post_id) = nil
  def mark_published(_source_id, post_id, **) = @marked << post_id
  def find_recent_buffer_entries(*, **) = []
  def respond_to_missing?(*) = true
  def method_missing(*, **) = nil
end

class ChainConfigLoader
  def account_source_ids(id) = [id]
  def load_global_config = {}
end

def tweet_processor(publisher, state: ChainStateManager.new, **options)
  posts = Processors::PostProcessor.new(state_manager: state, config_loader: ChainConfigLoader.new)
  posts.define_singleton_method(:get_publisher) { |_cfg| publisher }
  Processors::TwitterTweetProcessor.new(state_manager: state, config_loader: ChainConfigLoader.new, post_processor: posts,
                                        nitter_instance: 'https://nitter.example.com', **options)
end

def thread_processor(tweets, config, adapter)
  threads = tweets.send(:build_thread_processor, { platform: 'twitter' }.merge(config))
  threads.instance_variable_set(:@twitter_adapter, adapter)
  threads.define_singleton_method(:sleep) { |_s| nil }
  threads
end

class ChainAdapter
  def fetch_single_post(tweet_id)
    Post.new(platform: 'twitter', id: tweet_id, url: "https://x.com/alice/status/#{tweet_id}",
             text: "tweet #{tweet_id}", published_at: Time.now,
             author: Author.new(username: 'alice', full_name: 'alice', url: 'https://x.com/alice'))
  end
end

def chain_processor(dry_run:)
  pub = RecordingPublisher.new
  sm = ChainStateManager.new
  tweets = tweet_processor(pub, state: sm, **(dry_run.nil? ? {} : { dry_run: dry_run }))
  [thread_processor(tweets, { id: 'alice_twitter', source: { handle: 'alice' } }, ChainAdapter.new), pub, sm]
end

chain = [{ id: '111', username: 'alice', text_preview: 'prvni' }]

begin
  dry, dry_pub, dry_sm = chain_processor(dry_run: true)
  dry_result = dry.send(:reconstruct_chain, 'alice_twitter', 'alice', chain)
  test("dry_run: nic se nepublikuje", [], dry_pub.published)
  test("dry_run: nic se neeviduje jako publikované", [], dry_sm.marked)
  test("dry_run: bez in_reply_to", nil, dry_result)
rescue ArgumentError => e
  test("dry_run: konstruktor přijímá dry_run", 'ok', e.message)
end

live, live_pub, live_sm = chain_processor(dry_run: nil)
live_result = live.send(:reconstruct_chain, 'alice_twitter', 'alice', chain)
test("bez dry_run: chybějící tweet vlákna se publikuje", 1, live_pub.published.length)
test("bez dry_run: eviduje se", ['111'], live_sm.marked)
test("bez dry_run: vrací Mastodon ID", 'm1', live_result)

section("TwitterTweetProcessor předá dry_run do vláken")
ttp = Processors::TwitterTweetProcessor.new(state_manager: ChainStateManager.new, config_loader: nil,
                                             nitter_instance: 'https://nitter.example.com', dry_run: true)
built = ttp.send(:build_thread_processor, { source: { handle: 'alice' } })
test("thread processor zdědí dry_run", true, built.instance_variable_get(:@dry_run))

# =============================================================================
# Doplněný díl vlákna je post jako každý jiný
# Do 22. 12. 2026 šel do Mastodonu mimo PostProcessor: vždy veřejně, s odkazem na
# konci, bez ořezu sledovacích parametrů a s vlastním krácením. Přitom takhle
# vychází přes tisíc postů měsíčně.
# =============================================================================
section("doplněný díl vlákna je post jako každý jiný")

long_text = ('Vláda dnes projednala návrh rozpočtu na příští rok, schodek má činit zhruba ' \
             'tři sta miliard korun. Opozice kritizuje výdaje na dopravu i obranu. ') * 4
long_text = long_text.strip

class FixedAdapter
  def initialize(text) = @text = text
  def fetch_single_post(tweet_id)
    Post.new(platform: 'twitter', id: tweet_id, url: "https://x.com/ct24zive/status/#{tweet_id}",
             text: @text, published_at: Time.now,
             author: Author.new(username: 'ct24zive', full_name: 'ČT24', url: 'https://x.com/ct24zive'))
  end
end

part = lambda do |text, config = {}|
  pub = RecordingPublisher.new
  cfg = { id: 'ct24zive_twitter', source: { handle: 'ct24zive' }, processing: { max_length: 2400 } }.merge(config)
  thread_processor(tweet_processor(pub), cfg, FixedAdapter.new(text))
    .send(:reconstruct_chain, cfg[:id], 'ct24zive', [{ id: '777', username: 'ct24zive', text_preview: 'x' }])
  pub
end

test("fixture: text je delší než 500", true, long_text.length > 500)
test("zpravobot.news: text celý a bez přidaného odkazu", [long_text], part.call(long_text).published)
short = part.call(long_text, truncation: { max_length: 500 }).published.first
test("instance s limitem 500: vejde se", true, short.length.between?(200, 500))
test("viditelnost zdroje", ['unlisted'], part.call('Text', target: { visibility: 'unlisted' }).visibilities)
test("sledovací parametry zmizí", ['Více https://ct24.cz/a'], part.call('Více https://ct24.cz/a?utm_source=x&utm_medium=y').published)

limited = tweet_processor(RecordingPublisher.new)
limited.send(:post_processor).define_singleton_method(:process) { |*| raise Zpravobot::AccountRateLimitedError }
threads = thread_processor(limited, { id: 'a_twitter', source: { handle: 'alice' } }, ChainAdapter.new)
raised = begin
  threads.send(:reconstruct_chain, 'a_twitter', 'alice', chain)
rescue Zpravobot::AccountRateLimitedError
  :odlozeno
end
test("limit Mastodonu: tweet se odloží, nevyjde bez předchozích dílů", :odlozeno, raised)

older = tweet_processor(RecordingPublisher.new)
older.send(:post_processor).define_singleton_method(:process) do |*|
  Processors::PostProcessor::Result.new(status: :skipped, skipped_reason: 'older_version', mastodon_id: 'm9')
end
threads = thread_processor(older, { id: 'a_twitter', source: { handle: 'alice' } }, ChainAdapter.new)
test("původní verze upraveného tweetu nevyjde znovu a drží vlákno", 'm9', threads.send(:reconstruct_chain, 'a_twitter', 'alice', chain))

section("limit vlákna = limit běžných postů zdroje")
require_relative '../lib/processors/post_processor'
cml = ->(cfg) { Processors::PostProcessor.content_max_length(cfg) }
test("truncation.max_length 500 (jiná instance) → 500", 500,
     cml.call({ truncation: { max_length: 500 }, processing: { max_length: 2400 } }))
test("twitter platforma processing.max_length 2400 → 2160", 2160, cml.call({ processing: { max_length: 2400 } }))
test("nic nenastaveno → 500", 500, cml.call({}))


# =============================================================================
# Doplňovaný tweet vlákna musí projít filtrem zdroje
# Od 8.12.2026 dostává @drozd přes Nitter polling každý tweet @mzvcr. Pokračování
# libovolného vlákna MZV („Celý projev si můžete přečíst zde“) spustilo doplnění
# vlákna a jeho úvod (projev ministra) šel na @drozd dřív, než se zeptal filtr.
# =============================================================================
section("doplňovaný tweet vlákna prochází filtrem zdroje")

class TextChainAdapter
  def initialize(texts) = @texts = texts
  def fetch_single_post(tweet_id)
    Post.new(platform: 'twitter', id: tweet_id, url: "https://x.com/mzvcr/status/#{tweet_id}",
             text: @texts.fetch(tweet_id), published_at: Time.now,
             author: Author.new(username: 'mzvcr', full_name: 'MZV', url: 'https://x.com/mzvcr'))
  end
end

drozd_cfg = { id: 'drozd_mzvcr_twitter', source: { handle: 'mzvcr' },
              filtering: { required_keywords: [{ type: 'regex', pattern: '\\A[^\\p{L}\\p{N}]*DROZD\\b', flags: '' }] } }

drozd_chain = lambda do |texts|
  pub = RecordingPublisher.new
  tp = thread_processor(tweet_processor(pub), drozd_cfg, TextChainAdapter.new(texts))
  chain = texts.keys.map { |id| { id: id, username: 'mzvcr', text_preview: texts[id][0, 50] } }
  [tp.send(:reconstruct_chain, 'drozd_mzvcr_twitter', 'mzvcr', chain), pub]
end

projev = { '111' => 'Šéf české diplomacie dnes na Valném shromáždění OSN zdůraznil…',
           '222' => 'Projev ministra najdete na webu MZV.' }
res, pub = drozd_chain.call(projev)
test("cizí vlákno: na @drozd nic nevyjde", [], pub.published)
test("cizí vlákno: pokračování nemá rodiče", nil, res)

recko = { '111' => 'DROZD: Řecko MZV upozorňuje návštěvníky na celodenní stávku.',
          '222' => 'V Athénách bude zřejmě omezen provoz městské hromadné dopravy.' }
res, pub = drozd_chain.call(recko)
test("vlákno DROZD: úvod i pokračování vyjdou", 2, pub.published.length)
test("vlákno DROZD: pokračování odpovídá na úvod", [nil, 'm1'], pub.replies)
test("vlákno DROZD: rodičem dalšího dílu je poslední díl", 'm2', res)

smiseny = { '111' => 'Ministr Macinka jednal v Ammánu o repatriacích.',
            '222' => 'DROZD: Jordánsko Další repatriační let odlétá zítra.',
            '333' => 'Zájem nahlaste na nouzovou linku.' }
res, pub = drozd_chain.call(smiseny)
test("smíšené vlákno: vyjde jen DROZD a jeho pokračování", 2, pub.published.length)
test("smíšené vlákno: DROZD začíná samostatně", [nil, 'm1'], pub.replies)

section("TwitterTweetProcessor: dědění filtru jen u ověřeného rodiče")

class CapturingPostProcessor
  attr_reader :options
  Res = Struct.new(:status) do
    def published? = false
    def rate_limited? = false
    def skipped? = true
  end
  def process(_post, _cfg, options = {})
    @options = options
    Res.new(:skipped)
  end
end

verified_run = lambda do |thread_result, cache_parent: nil|
  pp = CapturingPostProcessor.new
  ttp = Processors::TwitterTweetProcessor.new(state_manager: ChainStateManager.new, config_loader: nil,
                                              nitter_instance: 'https://nitter.example.com', post_processor: pp)
  stub_tp = Object.new
  stub_tp.define_singleton_method(:process) { |*_a| thread_result }
  ttp.define_singleton_method(:get_thread_processor) { |_cfg| stub_tp }
  post = TextChainAdapter.new({ '9' => 'Zájem nahlaste na nouzovou linku.' }).fetch_single_post('9')
  ttp.define_singleton_method(:fetch_from_nitter_with_retry) { |*_a, **_k| post }
  ttp.define_singleton_method(:thread_cache_lookup) { |*_a| cache_parent }
  ttp.process(post_id: '9', username: 'mzvcr', source_config: drozd_cfg.merge(thread_handling: { enabled: true }))
  pp.options || {}
end

opts = verified_run.call({ in_reply_to_id: 'm5', is_thread: true, html: nil })
test("rodič z řetězce vlákna: dědí", [ 'm5', true ], [opts[:in_reply_to_id], opts[:thread_parent_published]])
opts = verified_run.call({ in_reply_to_id: nil, is_thread: false, html: nil, nitter_failed: true }, cache_parent: 'm7')
test("rodič odhadnutý z cache: nedědí", [ 'm7', false ], [opts[:in_reply_to_id], opts[:thread_parent_published]])
opts = verified_run.call({ in_reply_to_id: nil, is_thread: false, html: nil })
test("bez rodiče: nedědí", [ nil, false ], [opts[:in_reply_to_id], opts[:thread_parent_published]])

# =============================================================================
# Summary
# =============================================================================
puts
puts "=" * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts "=" * 60

exit($failed == 0 ? 0 : 1)
