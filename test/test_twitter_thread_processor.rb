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
MockPub = Struct.new(:x)

proc = Processors::TwitterThreadProcessor.new(
  state_manager: MockSM.new,
  twitter_adapter: MockTA.new,
  publisher: MockPub.new,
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

class RecordingPublisher
  attr_reader :published
  def initialize = @published = []
  def publish(text, media_ids: [], in_reply_to_id: nil, idempotency_key: nil)
    @published << text
    { 'id' => "m#{@published.length}" }
  end
end

class ChainStateManager
  attr_reader :marked
  def initialize = @marked = []
  def find_by_post_id(_source_id, _post_id) = nil
  def mark_published(source_id, post_id, **) = @marked << post_id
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
  kwargs = { state_manager: sm, twitter_adapter: ChainAdapter.new, publisher: pub,
             nitter_instance: 'https://nitter.example.com' }
  kwargs[:dry_run] = dry_run unless dry_run.nil?
  [Processors::TwitterThreadProcessor.new(**kwargs), pub, sm]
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
require_relative '../lib/processors/twitter_tweet_processor'
ttp = Processors::TwitterTweetProcessor.new(state_manager: ChainStateManager.new, config_loader: nil,
                                             nitter_instance: 'https://nitter.example.com', dry_run: true)
ttp.define_singleton_method(:build_publisher) { |_cfg| RecordingPublisher.new }
built = ttp.send(:build_thread_processor, { source: { handle: 'alice' } })
test("thread processor zdědí dry_run", true, built.instance_variable_get(:@dry_run))

# =============================================================================
# Délka doplňovaného tweetu vlákna
# Chybějící tweet vlákna jde do Mastodonu mimo PostProcessor, takže ho nic
# nezkrátilo. 8.12.2026 mastodonczech.cz (limit 500) odmítl 552znakový tweet
# ČT24 živě bota telekafkycky (truncation.max_length: 500) a vlákno přišlo
# o jeden díl. Limit se bere ze zdroje stejně jako u běžných postů —
# zpravobot.news má 2500, tam se 552 znaků zkracovat nesmí.
# =============================================================================
section("format_chain_tweet drží limit zdroje")

long_text = ('Vláda dnes projednala návrh rozpočtu na příští rok, schodek má činit zhruba ' \
             'tři sta miliard korun. Opozice kritizuje výdaje na dopravu i obranu. ') * 4
long_text = long_text.strip
chain_post = lambda do |text, id = '777'|
  Post.new(platform: 'twitter', id: id, url: "https://x.com/ct24zive/status/#{id}",
           text: text, published_at: Time.now,
           author: Author.new(username: 'ct24zive', full_name: 'ČT24', url: 'https://x.com/ct24zive'))
end

def limited_processor(max_length, adapter: ChainAdapter.new, publisher: RecordingPublisher.new)
  Processors::TwitterThreadProcessor.new(state_manager: ChainStateManager.new, twitter_adapter: adapter,
                                         publisher: publisher, nitter_instance: 'https://nitter.example.com',
                                         max_length: max_length)
end

fmt = limited_processor(500)
expected_url = "https://#{fmt.url_domain}/ct24zive/status/777"

test("fixture: text je delší než 500", true, long_text.length > 500)
long_out = fmt.send(:format_chain_tweet, chain_post.call(long_text))
test("dlouhý tweet: výsledek má nejvýš 500 znaků", true, long_out.length <= 500)
test("dlouhý tweet: končí odkazem na tweet", true, long_out.end_with?(expected_url))
test("dlouhý tweet: začátek textu zůstal", true, long_out.start_with?('Vláda dnes projednala'))

# Bez vět se zkracuje po slovech těsně k limitu → odkaz se musí odečíst z rozpočtu
words_text = ('zpráva ' * 100).strip
words_out = fmt.send(:format_chain_tweet, chain_post.call(words_text))
test("text bez vět: výsledek má nejvýš 500 znaků", true, words_out.length <= 500)
test("text bez vět: končí odkazem na tweet", true, words_out.end_with?(expected_url))

short_out = fmt.send(:format_chain_tweet, chain_post.call('Krátký tweet.'))
test("krátký tweet: beze změny + odkaz", "Krátký tweet.\n\n#{expected_url}", short_out)

with_url = "#{long_text}\n\n#{expected_url}"
with_url_out = fmt.send(:format_chain_tweet, chain_post.call(with_url))
test("dlouhý tweet s odkazem v textu: nejvýš 500 znaků", true, with_url_out.length <= 500)
test("dlouhý tweet s odkazem v textu: odkaz zůstal", true, with_url_out.include?(expected_url))

class LongChainAdapter
  def initialize(text) = @text = text
  def fetch_single_post(tweet_id)
    Post.new(platform: 'twitter', id: tweet_id, url: "https://x.com/ct24zive/status/#{tweet_id}",
             text: @text, published_at: Time.now,
             author: Author.new(username: 'ct24zive', full_name: 'ČT24', url: 'https://x.com/ct24zive'))
  end
end
long_pub = RecordingPublisher.new
long_proc = limited_processor(500, adapter: LongChainAdapter.new(long_text), publisher: long_pub)
long_proc.send(:reconstruct_chain, 'ct24zive_twitter', 'ct24zive', [{ id: '777', username: 'ct24zive', text_preview: 'x' }])
test("reconstruct_chain: publikuje se tweet do 500 znaků", [true],
     long_pub.published.map { |t| t.length <= 500 })

section("zpravobot.news (2500): 552 znaků se nezkracuje")
big = limited_processor(2160)
big_out = big.send(:format_chain_tweet, chain_post.call(long_text))
test("limit 2160: text celý + odkaz", "#{long_text}\n\n#{expected_url}", big_out)
nolimit_out = chain_processor(dry_run: nil).first.send(:format_chain_tweet, chain_post.call(long_text))
test("bez limitu: text celý + odkaz", "#{long_text}\n\n#{expected_url}", nolimit_out)

section("limit vlákna = limit běžných postů zdroje")
require_relative '../lib/processors/post_processor'
cml = ->(cfg) { Processors::PostProcessor.content_max_length(cfg) }
test("truncation.max_length 500 (jiná instance) → 500", 500,
     cml.call({ truncation: { max_length: 500 }, processing: { max_length: 2400 } }))
test("twitter platforma processing.max_length 2400 → 2160", 2160, cml.call({ processing: { max_length: 2400 } }))
test("nic nenastaveno → 500", 500, cml.call({}))

limit_ttp = Processors::TwitterTweetProcessor.new(state_manager: ChainStateManager.new, config_loader: nil,
                                                   nitter_instance: 'https://nitter.example.com')
limit_ttp.define_singleton_method(:build_publisher) { |_cfg| RecordingPublisher.new }
built500 = limit_ttp.send(:build_thread_processor,
                          { source: { handle: 'ct24zive' }, truncation: { max_length: 500 },
                            processing: { max_length: 2400 } })
test("build_thread_processor: zdroj na instanci s 500 → 500", 500, built500.instance_variable_get(:@max_length))
built2160 = limit_ttp.send(:build_thread_processor,
                           { source: { handle: 'alice' }, processing: { max_length: 2400 } })
test("build_thread_processor: zpravobot.news zdroj → 2160", 2160, built2160.instance_variable_get(:@max_length))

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

class ReplyRecordingPublisher < RecordingPublisher
  attr_reader :replies
  def publish(text, media_ids: [], in_reply_to_id: nil, idempotency_key: nil)
    (@replies ||= []) << in_reply_to_id
    super
  end
end

drozd_cfg = { id: 'drozd_mzvcr_twitter', source: { handle: 'mzvcr' },
              filtering: { required_keywords: [{ type: 'regex', pattern: '\\A[^\\p{L}\\p{N}]*DROZD\\b', flags: '' }] } }

drozd_chain = lambda do |texts|
  pub = ReplyRecordingPublisher.new
  ttp = Processors::TwitterTweetProcessor.new(state_manager: ChainStateManager.new, config_loader: nil,
                                              nitter_instance: 'https://nitter.example.com')
  ttp.define_singleton_method(:build_publisher) { |_cfg| pub }
  tp = ttp.send(:build_thread_processor, drozd_cfg)
  tp.instance_variable_set(:@twitter_adapter, TextChainAdapter.new(texts))
  tp.define_singleton_method(:sleep) { |_s| nil }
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
