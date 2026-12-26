#!/usr/bin/env ruby
# frozen_string_literal: true

# Menší chyby enginu z prohlídky 22. 12. 2026 (třetí dávka) a místa, kde by chybu
# žádný test nezachytil. Bez DB a sítě: falešné je jen HTTP, Mastodon a evidence.
# Run: ruby test/test_engine_details.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'set'
require 'stringio'
require 'time'
require 'tmpdir'

unless defined?(PG)
  module PG
    CONNECTION_OK = 0
    CONNECTION_BAD = 1
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
    class ConnectionBad < Error; end
    class UniqueViolation < Error; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require_relative '../lib/orchestrator'
require_relative '../lib/adapters/bluesky_adapter'
require_relative '../lib/adapters/rss_adapter'
require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/formatters/universal_formatter'
require_relative '../lib/processors/url_processor'
require_relative '../lib/processors/content_processor'
require_relative '../lib/processors/content_filter'
require_relative '../lib/processors/edit_detector'
require_relative '../lib/processors/social_text_heuristics'
require_relative '../lib/publishers/mastodon_publisher'
require_relative '../lib/utils/mime_detector'

# Jinak by se logovalo do logs/ projektu
Logging.setup(name: 'test', dir: Dir.mktmpdir('zbnw_test_'))

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  \e[32m✓\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m✗\e[0m #{name}"
    puts "    Expected: #{expected.inspect}"
    puts "    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

# Chyba uvnitř (i chybějící metoda) je neúspěch téhle jedné kontroly
def check(name, expected)
  test(name, expected, begin
    quietly { yield }
  rescue StandardError => e
    "#{e.class}: #{e.message[0, 120]}"
  end)
end

def section(title)
  puts
  puts "--- #{title} ---"
end

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

# =============================================================================
section('RSS a Atom: co feed umí poslat')
# =============================================================================
FeedResponse = Struct.new(:code, :body, :message) do
  def [](_name) = nil
end

def rss_posts(body)
  HttpClient.define_singleton_method(:get_public) { |*_a, **_o| FeedResponse.new('200', body.dup, 'OK') }
  Adapters::RssAdapter.new(feed_url: 'http://feed.test/rss').fetch_posts
end

def rss(items, head: '<?xml version="1.0" encoding="UTF-8"?>')
  "#{head}<rss version=\"2.0\"><channel><title>T</title><link>http://a.cz</link><description>d</description>#{items}</channel></rss>"
end

atom = <<~XML
  <?xml version="1.0" encoding="utf-8"?>
  <feed xmlns="http://www.w3.org/2005/Atom"><title>T</title><id>f</id><updated>2026-12-22T10:00:00Z</updated>
  <entry><title>A</title><id>e1</id><updated>2026-12-22T10:00:00Z</updated>
  <link rel="replies" href="http://b.cz/feeds/1/comments"/><link rel="alternate" href="http://b.cz/clanek"/><summary>s</summary></entry></feed>
XML
check('Atom: odkaz na článek, ne na komentáře', 'http://b.cz/clanek') { rss_posts(atom).first.url }

czech = rss('<item><title>Žluťoučký kůň</title><guid>1</guid><link>http://a.cz/1</link></item>',
            head: '<?xml version="1.0" encoding="windows-1250"?>').encode('Windows-1250').b
check('feed ve windows-1250', 'Žluťoučký kůň') { rss_posts(czech).first.title }

long = "http://a.cz/#{'x' * 300}"
two = rss("<item><title>a</title><guid>#{long}1</guid></item><item><title>b</title><guid>#{long}2</guid></item>")
check('dlouhé GUID se vejde do evidence', true) { rss_posts(two).all? { |p| p.id.length <= 255 } }
check('dlouhá GUID se nespletou', 2) { rss_posts(two).map(&:id).uniq.size }
check('dlouhé GUID je pokaždé stejné', true) { rss_posts(two).map(&:id) == rss_posts(two).map(&:id) }

blank = rss('<item><title>a</title><guid></guid><link>http://a.cz/1</link></item><item><title>b</title><guid></guid><link>http://a.cz/2</link></item>')
check('prázdné GUID nahradí odkaz', %w[http://a.cz/1 http://a.cz/2]) { rss_posts(blank).map(&:id) }
check('položka bez GUID i odkazu se vynechá', ['http://a.cz/1']) do
  rss_posts(rss('<item><title>nic</title></item><item><title>a</title><link>http://a.cz/1</link></item>')).map(&:id)
end

undated = rss((1..3).map { |i| "<item><title>#{i}</title><guid>g#{i}</guid></item>" }.join)
check('bez data platí pořadí feedu: první je nejnovější', %w[g1 g2 g3]) { rss_posts(undated).sort_by(&:published_at).reverse.map(&:id) }
# D = s datem, N = bez data; pořadí feedu, dny zpátky
mixed = lambda do |*items|
  rss(items.map { |id, days| "<item><title>#{id}</title><guid>#{id}</guid>#{days && "<pubDate>#{(Time.now - days * 86_400).httpdate}</pubDate>"}</item>" }.join)
end
newest = ->(feed, count) { rss_posts(feed).sort_by(&:published_at).reverse.first(count).map(&:id) }
check('články s datem i bez data: rozhoduje pořadí feedu', %w[D1 N1 D2 N2]) { newest.call(mixed.call(['D1', 1], ['N1'], ['D2', 5], ['N2'], ['N3']), 4) }
check('nejnovější bez data je první', %w[N1 D1]) { newest.call(mixed.call(['N1'], ['D1', 1], ['N2']), 2) }
check('připnutý starý článek nahoře nové neschová', %w[D1 N1]) { newest.call(mixed.call(['PIN', 300], ['N1'], ['D1', 1], ['D2', 9]), 2).sort }
dublin = rss('<item><title>a</title><guid>1</guid><dc:date>2026-12-01T10:00:00Z</dc:date></item>')
         .sub('<rss ', '<rss xmlns:dc="http://purl.org/dc/elements/1.1/" ')
check('datum v dc:date', Time.utc(2026, 12, 1, 10)) { rss_posts(dublin).first.published_at.utc }
check('chybová stránka v XHTML je chyba zdroje', true) do
  rss_posts('<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><body><p>Error</p></body></html>')
  false
rescue RuntimeError => e
  e.message.start_with?('Not a feed')
end

# =============================================================================
section('Bluesky a YouTube: post zařazený do feedu se zpožděním')
# =============================================================================
class FeedState
  attr_reader :last_success, :published
  def initialize(last_success:, published: [], skipped: [])
    @last_success = last_success
    @published = published
    @skipped = skipped
  end

  def get_source_state(_id) = { last_success: @last_success, last_check: Time.now - 86_400 }
  def mark_check_success(_id, posts_published:) = @last_success = :moved
  def mark_check_incomplete(*, **) = nil
  def mark_check_error(_id, message) = raise(message)
  def log_fetch(*, **) = nil
  def published?(_id, post_id) = @published.include?(post_id)
  def skipped_recently?(_id, post_id) = @skipped.include?(post_id)
  attr_accessor :pending_start
  def pending_start(_id = nil) = @pending_start
  def mark_published(_id, post_id, **) = @published << post_id
end

FeedItem = Struct.new(:id, :published_at) do
  def url = id
end

def run_source(platform, state, items, feed_filters: true)
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  asked = []
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap do |a|
      a.define_singleton_method(:fetch_posts) do |since: nil|
        asked << since
        items.select { |i| !feed_filters || since.nil? || i.published_at > since }
      end
    end
  end
  processed = []
  runner.define_singleton_method(:process_post) do |_source, post|
    processed << post.id
    yield post if block_given?
    :published
  end
  config = Config::SourceConfig.new(id: "zb_#{platform}", platform: platform, source: { handle: 'zb' }, scheduling: {})
  quietly { runner.send(:process_source, config) }
  [processed, asked]
end

def with_block(*args, **options, &block) = run_source(*args, **options, &block)

now = Time.now
late = FeedItem.new('pozdni', now - 1500)
check('YouTube: video s datem před poslední kontrolou vyjde', ['pozdni']) { run_source('youtube', FeedState.new(last_success: now - 600), [late]).first }
check('Bluesky: totéž', ['pozdni']) { run_source('bluesky', FeedState.new(last_success: now - 600), [late]).first }
check('vydané se nevydá znovu', []) { run_source('youtube', FeedState.new(last_success: now - 600, published: ['pozdni']), [late]).first }
check('odfiltrované se znovu neposuzuje', []) { run_source('youtube', FeedState.new(last_success: now - 600, skipped: ['pozdni']), [late]).first }
check('týden staré video nevyjde', []) { run_source('youtube', FeedState.new(last_success: now - 600), [FeedItem.new('stare', now - 7 * 86_400)]).first }
check('RSS se podle času nefiltruje', [nil]) { run_source('rss', FeedState.new(last_success: now - 600), [late]).last }
check('nejstarší post jde první', %w[a b c]) do
  run_source('rss', FeedState.new(last_success: now - 600), [['c', 1], ['a', 3], ['b', 2]].map { |id, h| FeedItem.new(id, now - h * 3600) }).first
end

# Feed, který řadí cizí příspěvky podle lajků (CzechTop)
SELECTION = { window_hours: 12, min_likes: 40, max_per_author: 2, skip_labels: ['porn'], skip_handles: ['*.brid.gy'] }.freeze
def liked(name, likes, hours: 5, labels: [], author_labels: [], handle: 'autor.cz')
  { 'post' => { 'uri' => "at://did:plc:x/app.bsky.feed.post/#{name}", 'likeCount' => likes, 'indexedAt' => (Time.now - hours * 3600).iso8601,
                'labels' => labels.map { |l| { 'val' => l } }, 'author' => { 'handle' => handle, 'labels' => author_labels.map { |l| { 'val' => l } } },
                'record' => { 'text' => name } } }
end

def from_feed(items, selection: SELECTION, published: [], done: [])
  state = FeedState.new(last_success: Time.now - 600, published: done)
  state.define_singleton_method(:published_urls) { |_id, hours:| published }
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  original = runner.method(:create_adapter)
  runner.define_singleton_method(:create_adapter) do |source|
    original.call(source).tap do |a|
      a.define_singleton_method(:resolve_feed_uri_if_needed!) { @feed_uri = 'at://x' }
      a.define_singleton_method(:get_custom_feed) { |**_o| { 'feed' => items } }
    end
  end
  out = []
  runner.define_singleton_method(:process_post) { |_s, post| out << post.text; :published }
  data = { id: 'top', platform: 'bluesky', bluesky_source_type: 'feed', source: { feed_url: 'https://bsky.app/profile/a.cz/feed/top' }, scheduling: {} }
  runner.send(:process_source, Config::SourceConfig.new(selection ? data.merge(feed_selection: selection) : data))
  out
end
check('výběr z feedu: oblíbený příspěvek vyjde i po hodinách', ['oblibeny']) { from_feed([liked('oblibeny', 40), liked('malo', 39), liked('stary', 90, hours: 13)]) }
check('bez výběru platí dál jen poslední hodina', ['cerstvy']) { from_feed([liked('pozdni', 90), liked('cerstvy', 0, hours: 0.5)], selection: nil) }
check('vydaný se znovu nevydá', []) { from_feed([liked('a', 50)], done: ['at://did:plc:x/app.bsky.feed.post/a']) }
check('autor, který nechce být veřejný, se vynechá i bez nastavení', []) { from_feed([liked('a', 50, author_labels: ['!no-unauthenticated'])], selection: { min_likes: 1 }) }
check('vynechají se zadané štítky a účty', ['ok']) { from_feed([liked('a', 50, labels: ['porn']), liked('b', 50, handle: 'bot.zpravobot.news.ap.brid.gy'), liked('ok', 50)]) }
check('od autora jen dva nejoblíbenější, nejstarší první', %w[prvni treti]) { from_feed([liked('treti', 70, hours: 1), liked('druhy', 41, hours: 2), liked('prvni', 60, hours: 3)]) }
check('počítá se i to, co vyšlo dřív', ['jiny']) do
  from_feed([liked('a', 50), liked('jiny', 50, handle: 'jiny.cz')], published: Array.new(2) { |i| "https://bsky.app/profile/autor.cz/post/#{i}" })
end

# Volba „Nyní“ v průvodci a po obnovení zdroje
DatedItem = Struct.new(:id, :published_at, :raw) do
  def url = id
end
feed = [DatedItem.new('stary', now - 2400), DatedItem.new('bez data', now, { undated: true }), DatedItem.new('novy', now - 60)]
%w[rss youtube bluesky].each do |platform|
  { 'zadaný začátek' => now - 600, 'zdroj, který ještě nic nestahoval' => :never }.each do |name, start|
    check("#{platform}, #{name}: vyjde jen nové, staré je vyřízené", [['novy'], ['bez data', 'stary']]) do
      state = FeedState.new(last_success: now - 600)
      state.pending_start = start
      done, = run_source(platform, state, feed)
      [done, state.published.sort]
    end
  end
end
check('běžící RSS zdroj vydá i článek s datem před poslední kontrolou', ['stary']) { run_source('rss', FeedState.new(last_success: now - 600), feed.first(1)).first }
check('adaptér pozná položku bez data', [true, false]) { [undated, dublin].map { |f| rss_posts(f).first.raw[:undated] } }

$shutdown_requested = false
state = FeedState.new(last_success: before = now - 600)
items = [FeedItem.new('a', now - 300), FeedItem.new('b', now - 200)]
check('přerušený běh: zbytek zůstane na příště', [['a'], before]) do
  done, = with_block('bluesky', state, items) { $shutdown_requested = true }
  [done, state.last_success]
end
$shutdown_requested = false

# =============================================================================
section('Vlákna: navazuje se jen na skutečného rodiče')
# =============================================================================
class ThreadState
  def initialize(known) = @known = known
  def find_by_platform_uri(_source, uri) = @known[uri] && { mastodon_status_id: @known[uri] }
  def find_recent_thread_parent(_source) = 'posledni'
end

def parent_of(reply_to, known: {}, thread: true)
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, ThreadState.new(known))
  post = Struct.new(:reply_to, :is_thread_post, :author, :platform).new(reply_to, thread, nil, 'bluesky')
  quietly { runner.send(:resolve_thread_parent, Config::SourceConfig.new(id: 'zb_bluesky', platform: 'bluesky'), post) }
end

check('rodič vyšel', 'm1') { parent_of({ parent_uri: 'at://a' }, known: { 'at://a' => 'm1' }) }
check('rodič u nás nevyšel: žádný odhad', nil) { parent_of({ parent_uri: 'at://cizi' }) }
check('bez údaje o rodiči: poslední post zdroje', 'posledni') { parent_of(nil) }

# Rodič a paměť vlákna se opravdu předají dál
runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
runner.instance_variable_set(:@state_manager, ThreadState.new('at://a' => 'm1'))
runner.define_singleton_method(:verbose_log_post_input) { |*| nil }
given = nil
runner.define_singleton_method(:build_source_config_hash) { |_s| {} }
runner.define_singleton_method(:post_processor) do
  Object.new.tap do |pp|
    pp.define_singleton_method(:process) do |_post, _config, options|
      given = options[:in_reply_to_id]
      Processors::PostProcessor::Result.new(status: :published, mastodon_id: 'm2')
    end
  end
end
author = Author.new(username: 'zb', full_name: 'zb', url: '')
part = ->(reply) { Post.new(platform: 'bluesky', id: 'x', url: 'u', text: 't', published_at: now, author: author, is_thread_post: true, reply_to: reply) }
bsky = Config::SourceConfig.new(id: 'zb_bluesky', platform: 'bluesky')
check('in_reply_to_id dojde do publikace', 'm1') { runner.send(:process_post, bsky, part.call({ parent_uri: 'at://a' })); given }
check('další díl naváže na právě vydaný', 'm2') { runner.send(:process_post, bsky, part.call(nil)); given }

# =============================================================================
section('Úprava postu a média')
# =============================================================================
class StubMastodon
  attr_reader :edits, :posts
  attr_accessor :uploads, :missing_parent
  def initialize(uploads: true) = (@uploads, @edits, @posts = uploads, [], [])
  def upload_media_parallel(items, **) = @uploads ? items.map { |i| "id:#{File.basename(i[:url])}" } : []
  def upload_media_from_url(url, **) = @uploads ? "id:#{File.basename(url)}" : nil
  def upload_media(*, **) = 'blocker'
  def update_status(id, text, media_ids: nil) = (@edits << [text, media_ids]) && { 'id' => id }
  def get_status(_id) = { 'media_attachments' => [{ 'id' => 'puvodni' }] }

  def publish(text, media_ids: [], visibility: nil, in_reply_to_id: nil, idempotency_key: nil)
    @posts << { text: text, reply: in_reply_to_id, key: idempotency_key, media: media_ids }
    raise 'Record not found' if in_reply_to_id && missing_parent

    { 'id' => 'nove' }
  end
end

class EditState
  attr_reader :updated, :skips
  def initialize = (@updated, @skips = [], [])
  def mark_updated(mastodon_id, post_id, **) = @updated << [mastodon_id, post_id]
  def log_skip(_id, post_id:, reason:) = @skips << reason
  def published?(*) = false
  def find_recent_buffer_entries(*, **) = []
  def respond_to_missing?(*) = true
  def method_missing(*, **) = nil
end

class NullConfig
  def account_source_ids(id) = [id]
  def load_global_config = {}
end

def processor(publisher, state = EditState.new)
  Processors::PostProcessor.new(state_manager: state, config_loader: NullConfig.new)
                           .tap { |pp| pp.define_singleton_method(:get_publisher) { |_c| publisher } }
end

def tweet(text, media = [], has_video: false)
  Post.new(platform: 'twitter', id: '99', url: 'https://x.com/zb/status/99', text: text, published_at: Time.now,
           media: media, has_video: has_video, author: Author.new(username: 'zb', full_name: 'zb', url: ''))
end

CONFIG = { id: 'zb_twitter', platform: 'twitter', processing: { max_length: 2400 }, url: { replace_to: 'x.com' } }.freeze
EDIT = { mastodon_id: 'm1', original_post_id: '98' }.freeze

def edit(post, publisher, config: CONFIG, state: EditState.new)
  processor(publisher, state).send(:process_as_update, post, config, EDIT, {})
  publisher.edits.last
end

image = -> { Media.new(type: 'image', url: 'http://i.test/a.jpg', alt_text: '') }
video = -> { Media.new(type: 'video', url: 'http://v.test/a.mp4', alt_text: '') }
frame = -> { Media.new(type: 'video_thumbnail', url: 'http://i.test/t.jpg', alt_text: '') }
card  = -> { Media.new(type: 'link_card', url: 'http://c.test', thumbnail_url: 'http://i.test/card.jpg') }

check('úprava: obrázek se nahraje', ['id:a.jpg']) { edit(tweet('Text', [image.call]), StubMastodon.new).last }
check('úprava: nahrání selže → původní přílohy zůstanou', ['puvodni']) { edit(tweet('Text', [image.call]), StubMastodon.new(uploads: false)).last }
check('úprava: bez médií se přílohy odeberou', nil) { edit(tweet('Text'), StubMastodon.new).last }
check('úprava: obrázek z karty odkazu', ['id:card.jpg']) do
  edit(tweet('Text', [card.call]), StubMastodon.new, config: CONFIG.merge(processing: { max_length: 2400, ogp_fetch_link_card: true })).last
end
check('úprava: video, které neprošlo, má náhled a odkaz', ["Text\n🎬 https://x.com/zb/status/99", ['id:t.jpg']]) do
  only_frame = StubMastodon.new
  only_frame.define_singleton_method(:upload_media_parallel) { |*_a, **_o| [] }
  edit(tweet('Text', [video.call, frame.call], has_video: true), only_frame)
end
# Status s přílohami `kept`, nahraje se jen prvních `count` nových
partial = lambda do |count, kept, frame: true|
  StubMastodon.new.tap do |mastodon|
    mastodon.define_singleton_method(:upload_media_parallel) { |items, **_o| items.first(count).map { |i| "id:#{File.basename(i[:url])}" } }
    mastodon.define_singleton_method(:upload_media_from_url) { |*_a, **_o| nil } unless frame
    mastodon.define_singleton_method(:get_status) { |_id| { 'media_attachments' => kept.map { |id, type| { 'id' => id, 'type' => type } } } }
  end
end
photos = { 'p1' => 'image', 'p2' => 'image' }
check('úprava: se zmínkou zůstanou fotky, ne průhledný obrázek', %w[p1 p2]) { edit(tweet('Text https://bsky.app/profile/nekdo.cz', [image.call, image.call]), partial.call(0, photos)).last }
check('úprava: projde jen jedna fotka ze dvou → zůstanou původní', %w[p1 p2]) { edit(tweet('Text', [image.call, image.call]), partial.call(1, photos)).last }
check('úprava: nových je víc než původních → platí nové', ['id:a.jpg']) { edit(tweet('Text', [image.call, image.call]), partial.call(1, { 'p1' => 'image' })).last }
check('úprava: pět fotek, Mastodon bere čtyři → platí nové', 4) { edit(tweet('Text', Array.new(5) { image.call }), partial.call(4, Array.new(5) { |i| ["p#{i}", 'image'] })).last.size }
check('úprava: vydané video zůstane, odkaz netřeba', ['Text', ['v1']]) { edit(tweet('Text', [video.call, frame.call], has_video: true), partial.call(0, { 'v1' => 'video' })) }
check('úprava: neprojde video ani náhled → původní příloha a odkaz', ["Text\n🎬 https://x.com/zb/status/99", ['p1']]) do
  edit(tweet('Text', [video.call, frame.call], has_video: true), partial.call(0, { 'p1' => 'image' }, frame: false))
end
check('po úpravě se eviduje nové ID tweetu', [%w[m1 99]]) do
  state = EditState.new
  edit(tweet('Text'), StubMastodon.new, state: state)
  state.updated
end

empty_state = EditState.new
check('jen obrázek a nahrání selže: zkusí se znovu', :failed) { processor(StubMastodon.new(uploads: false), empty_state).process(tweet('', [image.call]), CONFIG).status }
check('a neoznačí se za vyřízený', []) { empty_state.skips }
check('opravdu prázdný post se přeskočí', [:skipped, 'empty_content']) do
  result = processor(StubMastodon.new).process(tweet(''), CONFIG)
  [result.status, result.skipped_reason]
end

orphan = StubMastodon.new
orphan.missing_parent = true
check('rodič vlákna zmizel: post vyjde samostatně', :published) { processor(orphan).process(tweet('Text'), CONFIG, in_reply_to_id: 'smazany').status }
check('druhý pokus nese stejný klíč proti duplicitě', ['zb_twitter:99', 'zb_twitter:99']) { orphan.posts.map { |p| p[:key] } }

blocked = ->(text) { StubMastodon.new.tap { |m| processor(m).process(tweet(text), CONFIG) }.posts.last[:media] }
check('netflix.com není profil na x.com', []) { blocked.call('Seriál https://www.netflix.com/title/1') }
check('odkaz na profil kartu dál blokuje', ['blocker']) { blocked.call('Píše https://x.com/nekdo') }
steps = Processors::MediaEnrichmentStep.new(nil, dry_run: true)
check('obrázek článku se hledá i na vox.com', 'https://www.vox.com/a') { steps.send(:extract_article_url_from_text, 'Text https://www.vox.com/a') }
check('na x.com ne', nil) { steps.send(:extract_article_url_from_text, 'Text https://x.com/a/status/1') }
{
  'uvozovka za odkazem na konci citace' => ['„Píše WSJ https://on.wsj.com/4glKA6a“', 'https://on.wsj.com/4glKA6a'],
  'uvozovka i tečka' => ['„Viz https://a.cz/clanek/“.', 'https://a.cz/clanek/'],
  'dotaz v adrese zůstane' => ['„Viz https://a.cz/p?card=4“', 'https://a.cz/p?card=4'],
  'adresa bez uvozovky beze změny' => ['Viz https://a.cz/clanek/ dál', 'https://a.cz/clanek/']
}.each { |name, (text, url)| check(name, url) { steps.send(:extract_article_url_from_text, text) } }
require 'publishers/bluesky_publisher'
check('odkaz na Bluesky končí před uvozovkou', ['https://a.cz/x', 'https://a.cz/x'.bytesize]) do
  facet = Publishers::BlueskyPublisher.allocate.send(:build_facets, '„Žije https://a.cz/x“').first
  [facet['features'].first['uri'], facet['index']['byteEnd'] - facet['index']['byteStart']]
end
check('závorka otevřená v adrese v odkazu zůstane', 'https://cs.wikipedia.org/wiki/Praha_(jachta)') do
  Publishers::BlueskyPublisher.allocate.send(:build_facets, '(https://cs.wikipedia.org/wiki/Praha_(jachta))').first['features'].first['uri']
end

class FlakyPublisher < Publishers::MastodonPublisher
  def initialize = super(instance_url: 'http://m.test', access_token: 'x')
  def sleep(*) = nil
  def upload_media(*, **) = 'nahrano'
end
downloads = 0
HttpClient.define_singleton_method(:download) do |_url, **_options|
  raise SocketError, 'getaddrinfo' if (downloads += 1) < 3

  Struct.new(:body).new("\xFF\xD8\xFF".b)
end
check('krátký výpadek DNS obrázek nesebere', 'nahrano') { FlakyPublisher.new.upload_media_from_url('http://i.test/a.jpg') }
HttpClient.define_singleton_method(:download) { |_url, **_options| raise SocketError, 'getaddrinfo' }
check('dlouhý výpadek skončí chybou', 'SocketError: getaddrinfo') { FlakyPublisher.new.upload_media_from_url('http://i.test/a.jpg') }

# =============================================================================
section('Média: rozpoznání')
# =============================================================================
ftyp = ->(brand) { "\x00\x00\x00\x20ftyp#{brand}\x00\x00".b }
check('AVIF, HEIC a MP4 se poznají', %w[image/avif image/heic video/mp4]) { %w[avif heic isom].map { |b| Utils::MimeDetector.from_bytes(ftyp.call(b)) } }

bluesky = Adapters::BlueskyAdapter.allocate
embed = { '$type' => 'app.bsky.embed.video#view', 'playlist' => 'http://v.test/p.m3u8', 'thumbnail' => 'http://i.test/t.jpg' }
check('video z Bluesky má náhled', %w[video video_thumbnail]) { bluesky.send(:extract_media, embed).map(&:type) }

x = Adapters::TwitterAdapter.new(handle: 'zb', nitter_instance: 'http://nitter.test')
page = ->(own) { %(<div class="before-tweet"><div class="timeline-item"><video poster="/pic/a.jpg"></video></div></div><div id="m" class="main-tweet"><div class="tweet-content">Text</div>#{own}</div><div id="r"></div>) }
check('video předchozího dílu vlákna není naše', false) { x.send(:detect_video_from_html, page.call('')) }
check('vlastní video ano', true) { x.send(:detect_video_from_html, page.call('<div class="attachment video-container"></div>')) }

check('tweet začínající zmínkou není odpověď', false) { x.detect_reply_with_thread('@bkboleslav vítá novou výpomoc')[:is_reply] }
check('odpověď značí Nitter', [true, true]) { x.detect_reply_with_thread('R to @zb: pokračování').values_at(:is_reply, :is_thread_post) }

# =============================================================================
section('Evidence v databázi')
# =============================================================================
class SqlLog
  attr_reader :sql
  def initialize(*rows) = (@rows, @sql = rows, [])
  def conn = self
  def schema = 'zpravobot_test'
  def exec_params(sql, _params)
    @sql << sql
    rows = @rows
    Object.new.tap do |r|
      r.define_singleton_method(:ntuples) { rows.size }
      r.define_singleton_method(:each) { |&b| rows.each(&b) }
      r.define_singleton_method(:[]) { |i| rows[i] }
    end
  end
end

top_bit = 0xF0F0_0000_1234_5678
check('otisk videa s nejvyšším bitem se pozná', { post_id: 'v1', distance: 2 }) do
  db = SqlLog.new({ 'post_id' => 'v1', 'phash_int' => (top_bit - (1 << 64)).to_s })
  State::MediaFingerprintRepository.new(db).find_similar_phash('s', top_bit ^ 0b11, hours: 48)
end
check('vydaný post se pozná', [true, false]) { [SqlLog.new({}), SqlLog.new].map { |db| State::PublishedPostsRepository.new(db).published?('s', '1') } }
check('odhad rodiče jen z posledních 24 hodin', true) do
  db = SqlLog.new({ 'mastodon_status_id' => 'm' })
  State::PublishedPostsRepository.new(db).find_recent_thread_parent('s')
  db.sql.last.include?("INTERVAL '24 hours'")
end
check('zadaný začátek zdroje platí do prvního stažení', [:never, Time.utc(2026, 12, 22, 20), nil]) do
  [SqlLog.new, SqlLog.new({ 'start_from' => '2026-12-22T20:00:00Z' }), SqlLog.new({ 'start_from' => nil })].map { |db| State::ActivityLogger.new(db).pending_start('s') }
end
check('chyba zdroje neposune last_success', false) do
  db = SqlLog.new
  State::SourceStateRepository.new(db).mark_check_error('s', 'chyba')
  db.sql.last.include?('last_success')
end

class DeadConnection
  attr_reader :closed
  def finished? = false
  def status = PG::CONNECTION_BAD
  def finish = @closed = true
end
check('spadlé spojení se zahodí a naváže nové', :nove) do
  database = State::DatabaseConnection.allocate
  database.instance_variable_set(:@conn, dead = DeadConnection.new)
  database.instance_variable_set(:@last_ping, Time.now)
  database.define_singleton_method(:connect) { @conn = Object.new.tap { |c| c.define_singleton_method(:finished?) { false } } && :nove }
  database.ensure_connection
  dead.closed ? database.instance_variable_get(:@conn) : 'neuzavřené'
end

cleaned = []
runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
runner.instance_variable_set(:@state_manager, Object.new.tap { |s| s.define_singleton_method(:cleanup_edit_buffer) { |**_o| cleaned << 1; 5 } })
check('evidence úprav se uklízí', [1]) { runner.send(:cleanup_edit_buffer); cleaned }

# Šablonové posty se liší víc než úprava překlepu
class BufferState
  def initialize(text) = @text = text
  def find_by_text_hash(*, **) = nil
  def find_recent_buffer_entries(*, **) = [{ post_id: '1', text_normalized: @text, mastodon_id: 'm1', source_id: 's' }]
  def respond_to_missing?(*) = true
  def method_missing(*, **) = nil
end
def edit_action(old, new)
  buffer = BufferState.new(nil)
  normalized = Processors::EditDetector.new(buffer).send(:normalize_for_comparison, old)
  Processors::EditDetector.new(BufferState.new(normalized)).check_for_edit('s', '2', 'zb', new)[:action]
end
goal = 'Gól! Novák zvyšuje náskok domácích ve druhé třetině na dva góly'
check('oprava překlepu je úprava', :update_existing) { edit_action(goal, goal.sub('náskok', 'vedení')) }
check('jiný post podle téže šablony ne', :publish_new) { edit_action(goal, 'Gól! Dvořák zvyšuje náskok hostů ve druhé minutě na tři góly') }

# =============================================================================
section('Článek přesunutý na jinou subdoménu')
# =============================================================================
def known_as?(stored, asked)
  conn = Object.new
  conn.define_singleton_method(:exec_params) do |sql, params|
    rows = sql.include?('right(post_id') ? stored.select { |id| id.end_with?(params[2]) } : stored & [params[1]]
    rows = rows.map { |id| { 'post_id' => id } }
    rows.define_singleton_method(:ntuples) { size }
    rows
  end
  State::PublishedPostsRepository.new(Struct.new(:conn, :schema).new(conn, 'x')).published?('s', asked)
end
postoj = ['https://www.postoj.sk/205040/clanok']
check('tentýž článek na jiné subdoméně už vyšel', true) { known_as?(postoj, 'https://podpora.postoj.sk/205040/clanok') }
check('jiné číslo je jiný článek', false) { known_as?(postoj, 'https://podpora.postoj.sk/205041/clanok') }
check('delší cesta se stejným koncem je jiný článek', false) { known_as?(['https://www.postoj.sk/sk/205040/clanok'], 'https://podpora.postoj.sk/205040/clanok') }
check('stejná cesta na jiném webu je jiný článek', false) { known_as?(postoj, 'https://www.dennikn.sk/205040/clanok') }
check('krátká doména není společná koncovka', true) { known_as?(['https://www.e15.cz/byznys/205040'], 'https://zpravy.e15.cz/byznys/205040') }
check('ministerstva na gov.cz jsou různé weby', false) { known_as?(['https://mvcr.gov.cz/clanek/205040'], 'https://mzv.gov.cz/clanek/205040') }
check('weby pod společnou koncovkou se nepletou', false) { known_as?(['https://one.co.uk/news/205040'], 'https://two.co.uk/news/205040') }
check('obecná cesta článek neurčuje', false) { known_as?(['https://a.blog.cz/?p=12345'], 'https://b.blog.cz/?p=12345') }
check('ID, které není adresa, se nehledá', false) { known_as?(['at://did/1/205040'], '205040') }

# =============================================================================
section('Adresy v textu')
# =============================================================================
urls = Processors::UrlProcessor.new
{
  'závorka a čárka za adresou zůstanou' => ['Více (https://a.cz/x?utm_source=y), pak konec.', 'Více (https://a.cz/x), pak konec.'],
  'závorka patřící k adrese' => ['https://cs.wikipedia.org/wiki/Praha_(mesto)?a=1 je tu', 'https://cs.wikipedia.org/wiki/Praha_(mesto) je tu'],
  'mezera před nalepenou adresou' => ['Konec věty.https://a.cz/x dál', 'Konec věty. https://a.cz/x dál'],
  'adresa uvnitř adresy zůstane' => ['https://web.archive.org/web/2026/https://a.cz/x dál', 'https://web.archive.org/web/2026/https://a.cz/x dál'],
  'dvě různá videa' => ["První: https://youtube.com/watch?v=AAA\nDruhé:\nhttps://youtube.com/watch?v=BBB", "První: https://youtube.com/watch?v=AAA\nDruhé:\nhttps://youtube.com/watch?v=BBB"],
  'totéž video podruhé zmizí' => ["Video https://youtube.com/watch?v=AAA\nhttps://youtube.com/watch?v=AAA&si=x", 'Video https://youtube.com/watch?v=AAA'],
  'text za zopakovanou adresou zůstane' => ["Přihlášky https://a.cz/x\n\nhttps://a.cz/x\n\nKonec přihlášek v pátek", "Přihlášky https://a.cz/x\n\nhttps://a.cz/x\n\nKonec přihlášek v pátek"]
}.each { |name, (input, output)| check(name, output) { urls.process_content(input) } }
with_global = Struct.new(:load_global_config).new({ url: { no_trim_domains: ['bit.ly'] } })
keeping = Processors::UrlProcessingStep.new(with_global).send(:get_url_processor, extra_no_trim: ['lezec.cz'])
{
  'http://www.lezec.cz/clanek.php?key=20737&utm_source=rss&utm_medium=link' => 'http://www.lezec.cz/clanek.php?key=20737',
  'http://www.lezec.cz/clanek.php?utm_source=rss&key=20737#diskuse' => 'http://www.lezec.cz/clanek.php?key=20737#diskuse',
  'http://www.lezec.cz/clanek.php?utm_source=rss' => 'http://www.lezec.cz/clanek.php',
  'http://www.lezec.cz/clanek.php?key=20737&strana=2' => 'http://www.lezec.cz/clanek.php?key=20737&strana=2',
  'https://bit.ly/abc123?utm_source=x' => 'https://bit.ly/abc123?utm_source=x'
}.each { |url, clean| check("dotaz v adrese #{url}", "Text #{clean} dál") { keeping.process_content("Text #{url} dál") } }
check('e-mail se nemění na adresu', 'info@mail.facebook.com') { urls.apply_domain_fixes('info@mail.facebook.com', ['facebook.com']) }
check('jiná doména se stejným koncem', 'moje-youtube.com') { urls.apply_domain_fixes('moje-youtube.com', ['youtube.com']) }

formatter = Formatters::UniversalFormatter.new
check('popis odkazuje na jiné video: vlastní odkaz se přidá', false) do
  formatter.send(:url_already_in_content?, 'Minule: https://www.youtube.com/watch?v=STARE', 'https://www.youtube.com/watch?v=NOVE')
end
check('vlastní odkaz v textu se neopakuje', true) do
  formatter.send(:url_already_in_content?, 'Tady https://youtube.com/watch?v=NOVE&t=5', 'https://www.youtube.com/watch?v=NOVE')
end
check('ani když za ním stojí uvozovka', true) do
  formatter.send(:url_already_in_content?, '„Tady https://a.cz/clanek“', 'https://a.cz/clanek')
end
check('dva posty na Facebooku', false) do
  formatter.send(:url_already_in_content?, 'https://facebook.com/permalink.php?story_fbid=1&id=7', 'https://facebook.com/permalink.php?story_fbid=2&id=7')
end

# =============================================================================
section('Krácení, filtry a odrážky')
# =============================================================================
base = "#{'Slovo ' * 30}vyšla nová verze 2"
trimmed = Processors::ContentProcessor.new(max_length: base.length + 2).process("#{base}.0 s mnoha novinkami a opravami")
check('„verze 2.0“ useknutá za tečkou není věta', true) { trimmed.end_with?('…') }
shortened = ->(text, max = 200) { processor(StubMastodon.new).trim_text(text, { id: 'zb_rss', platform: 'rss', processing: { max_length: max } }) }
# Celý post i s krokem, který z adresy odebere sledovací parametry
def composed(url, text: 'Vláda dnes schválila rozpočet na příští rok. ' * 30, no_trim: [])
  config = { id: 'zb_rss', platform: 'rss', processing: { max_length: 500 }, url: { no_trim_domains: no_trim } }
  steps = processor(StubMastodon.new)
  steps.instance_variable_get(:@url_step).call(steps.trim_text("#{text.strip}\n\n#{url}", config), config)
end
clean = composed('https://a.cz/clanek')
check('zkrácený post s odkazem se drží limitu', true) { clean.length.between?(420, 500) && clean.end_with?("\n\nhttps://a.cz/clanek") }
check('sledovací parametry neubírají z textu', clean) { composed("https://a.cz/clanek?utm_source=rss&utm_campaign=#{'x' * 150}") }
check('sledování za křížkem neubírá z textu', clean) { composed("https://a.cz/clanek#utm_source=rss&utm_campaign=#{'x' * 150}") }
check('dotaz, který určuje stránku, zůstane a počítá se', true) do
  post = composed('https://a.cz/clanek.php?key=20737&utm_source=rss', no_trim: ['a.cz'])
  post.length <= 500 && post.end_with?("\n\nhttps://a.cz/clanek.php?key=20737")
end
{ 440 => 'text se skoro nevešel', 497 => 'zbyly tři tečky', 800 => 'rozpočet pod nulou' }.each do |length, before|
  url = "https://a.cz/#{'x' * (length - 13)}"
  check("adresa o #{length} znacích nechá textu kolem 200 znaků (dřív #{before})", [true, true]) do
    post = composed(url)
    [post.delete_suffix("\n\n#{url}").length.between?(120, 225), post.end_with?(url)]
  end
end
check('krátký text s dlouhou adresou zůstane celý', "Krátký text.\n\nhttps://a.cz/#{'x' * 540}") { composed("https://a.cz/#{'x' * 540}", text: 'Krátký text.') }
sentence = "#{'Slovo ' * 29}konec."
check('text s odkazem uříznutý za větou je bez výpustky', "#{sentence}\n\nhttps://a.cz/x") { shortened.call("#{sentence} Další věta se už nevejde.\n\nhttps://a.cz/x") }
check('uprostřed věty výpustka zůstane', true) { shortened.call("#{'Slovo ' * 60}\n\nhttps://a.cz/x").end_with?("Slovo…\n\nhttps://a.cz/x") }
check('bez odkazu výpustka řekne, že text pokračuje', "#{sentence} …") { shortened.call("#{sentence} Další věta se už nevejde.") }
{
  'https://www.idnes.cz/x.A261223_isva#utm_source=rss&utm_medium=feed' => 'https://www.idnes.cz/x.A261223_isva',
  'https://www.idnes.cz/x.A261223_isva#utm_source=rss%26utm_medium=feed' => 'https://www.idnes.cz/x.A261223_isva',
  'https://www.seznamzpravy.cz/clanek/1#dop_ab_variant=0%26dop_source=x' => 'https://www.seznamzpravy.cz/clanek/1',
  'https://www.znesnaze21.cz/sbirka/a#o-sbirce' => 'https://www.znesnaze21.cz/sbirka/a#o-sbirce',
  'https://www.cnb.cz/#/cs/home' => 'https://www.cnb.cz/#/cs/home'
}.each { |url, clean| check("adresa #{url[0, 60]}", "Text #{clean} dál") { urls.process_content("Text #{url} dál") } }

warnings = []
Logging.singleton_class.send(:alias_method, :original_warn, :warn)
Logging.define_singleton_method(:warn) { |message| warnings << message }
2.times { Processors::ContentFilter.new(banned_phrases: [{ type: 'regex', pattern: 'reklama(' }]).banned?('reklama') }
check('chybný výraz ve filtru se ohlásí, a jednou', 1) { warnings.count { |w| w.include?('reklama(') } }
Logging.singleton_class.send(:alias_method, :warn, :original_warn)

lists = Object.new.extend(Processors::SocialTextHeuristics)
hours = 'Otevřeno máme Po - Pá 8 - 16 hodin.'
check('otevírací doba není seznam', hours) { lists.send(:restore_list_breaks, hours) }
check('seznam ano', "Program:\n- ráno\n- večer") { lists.send(:restore_list_breaks, 'Program: - ráno - večer') }

# Odkaz v hlavičce autora: bez obrázku by Mastodon pod postem ukázal kartu jeho profilu
require_relative '../lib/processors/post_processor'
card_blocker = Processors::PostProcessor.allocate
test('hlavička se jménem na bsky.social dostane proužek', true, card_blocker.send(:contains_mention?, "Jana (https://jana.bsky.social) 🦋:\n\nAhoj"))
test('hlavička s adresou profilu taky', true, card_blocker.send(:contains_mention?, "Jana (https://bsky.app/profile/jana.cz) 🦋:\n\nAhoj"))
test('jiný odkaz ne', false, card_blocker.send(:contains_mention?, 'Čtěte https://jana.bsky.social.example.cz/clanek a https://netflix.com/x'))

# Post vyšel, ale databáze ho nezapsala: nesmí se tvářit jako hotový
class BrokenConnection
  attr_reader :calls, :rows

  def initialize(*errors, changed: 1)
    @errors = errors
    @changed = changed
    @calls = 0
    @rows = []
  end

  def conn = self

  def exec_params(_sql, params)
    @calls += 1
    error = @errors.shift
    raise error if error

    @rows << params
    Struct.new(:cmd_tuples).new(@changed)
  end
end

record = lambda do |*errors|
  db = BrokenConnection.new(*errors)
  repository = State::PublishedPostsRepository.new(db)
  %i[log_error log_warn].each { |name| repository.define_singleton_method(name) { |*| nil } }
  [repository.mark_published('s', 'p', mastodon_status_id: '1'), db.calls]
end
lost = PG::ConnectionBad.new('lost')
test('zápis projde napoprvé', [true, 1], record.call)
test('ztracené spojení: zápis se zopakuje', [true, 2], record.call(lost))
test('selže i podruhé: přizná to', [false, 2], record.call(lost, lost))
repository_with = lambda do |db|
  State::PublishedPostsRepository.new(db).tap do |r|
    %i[log_error log_warn].each { |name| r.define_singleton_method(name) { |*| nil } }
  end
end
db = BrokenConnection.new(PG::UniqueViolation.new('uq'))
test('status patří jinému postu: zapíše se bez něj', [true, [['s', 'p', 'u', nil, nil]]],
     [repository_with.call(db).mark_published('s', 'p', post_url: 'u', mastodon_status_id: '1'), db.rows])
db = BrokenConnection.new(PG::UniqueViolation.new('uq'), PG::UniqueViolation.new('uq'))
test('ani bez něj: přizná to', false, repository_with.call(db).mark_published('s', 'p', mastodon_status_id: '1'))
test('úprava: řádek změněn', true, repository_with.call(BrokenConnection.new).mark_updated('1', 'p'))
test('úprava: záznam chybí', :missing, repository_with.call(BrokenConnection.new(changed: 0)).mark_updated('1', 'p'))
test('úprava: post už záznam má', true,
     repository_with.call(BrokenConnection.new(PG::UniqueViolation.new('uq'))).mark_updated('1', 'p'))

class ForgetfulState
  attr_reader :recorded, :extended

  def initialize(*answers)
    @answers = answers
    @recorded = []
    @extended = []
  end

  def published?(*) = false
  def mark_published(_id, post_id, mastodon_status_id: nil, **) = answer([post_id, mastodon_status_id])
  def mark_updated(mastodon_id, post_id, **) = answer([post_id, mastodon_id])
  def extend_edit_window(*args) = @extended << args
  def method_missing(*, **) = nil
  def respond_to_missing?(*) = true

  private

  def answer(row)
    ok = @answers.shift
    @recorded << row unless [false, :missing].include?(ok)
    ok
  end
end

# Stejně jako Mastodon: týž klíč dostane týž post
published = {}
crashing_run = lambda do |state|
  processor = Processors::PostProcessor.new(state_manager: state, config_loader: nil)
  processor.define_singleton_method(:publish_post) do |_text, post, config, **|
    key = "#{config[:id]}:#{post.id}"
    { success: true, mastodon_id: published[key] ||= "m#{published.size + 1}" }
  end
  %i[log_error log_warn log_info].each { |name| processor.define_singleton_method(name) { |*| nil } }
  post = Post.new(platform: 'rss', id: 'g1', url: 'https://example.com/1', text: 'Text', published_at: Time.now,
                  author: Author.new(username: 'a', full_name: 'A'))
  processor.process(post, { id: 's', platform: 'rss', target: { mastodon_account: 'a' }, filtering: {}, formatting: {}, processing: {} })
end
state = ForgetfulState.new(false, true)
first = crashing_run.call(state)
test('nezapsaný post se hlásí jako nedokončený', [:failed, 'm1'], [first.status, first.mastodon_id])
second = crashing_run.call(state)
test('další běh ho dokončí a nevydá podruhé', [:published, 'm1', 1, [%w[g1 m1]]],
     [second.status, second.mastodon_id, published.size, state.recorded])

update = lambda do |*answers|
  state = ForgetfulState.new(*answers)
  pp = processor(Object.new, state)
  pp.define_singleton_method(:update_mastodon_status) { |*| { success: true } }
  %i[log_error log_warn log_info].each { |name| pp.define_singleton_method(name) { |*| nil } }
  result = pp.send(:process_as_update, tweet('Upravený text'), CONFIG, EDIT, {})
  [result.status, result.mastodon_id, state.extended, state.recorded.last]
end
test('nezapsaná úprava se zkusí znovu', [:failed, 'm1', [%w[98 m1]], nil], update.call(false))
test('zapsaná úprava je hotová', [:published, 'm1', [], %w[99 m1]], update.call(true))
test('úprava bez záznamu ho založí', [:published, 'm1', [], %w[99 m1]], update.call(:missing, true))
test('ani založit nejde: zkusí se znovu', [:failed, 'm1', [%w[98 m1]], nil], update.call(:missing, false))

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
