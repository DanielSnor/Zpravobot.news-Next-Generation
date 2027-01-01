#!/usr/bin/env ruby
# frozen_string_literal: true

# Posty a texty, které engine ztrácel nebo kazil (prohlídka 22. 12. 2026).
# Každý oddíl popisuje, co se dělo; bez DB a sítě.
# Run: ruby test/test_lost_posts.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'set'
require 'stringio'
require 'time'

unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require_relative '../lib/orchestrator'
require_relative '../lib/adapters/bluesky_adapter'
require_relative '../lib/formatters/rss_formatter'
require_relative '../lib/processors/url_processor'
require_relative '../lib/processors/content_processor'
require_relative '../lib/processors/edit_detector'
require_relative '../lib/processors/twitter_thread_processor'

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

# Stav zdroje v paměti; last_success se hýbe jako v SQL
class MemoryState
  attr_reader :last_success, :seen, :published

  def initialize(last_success: nil, seen: [], failing: [], published: [])
    @last_success = last_success
    @seen = Set.new(seen)
    @failing = failing
    @published = Set.new(published)
  end

  attr_writer :pending_start
  def pending_start(_id) = @pending_start
  def get_source_state(_id) = @last_success && { last_success: @last_success, last_check: Time.now - 86_400 }
  def mark_check_success(_id, posts_published:) = @last_success = Time.now
  def mark_check_incomplete(_id, posts_published: 0, error: nil) = nil
  def mark_check_error(_id, message) = raise(message)
  def mark_published(_id, post_id, **) = @published << post_id
  def log_fetch(*, **) = @pending_start = nil
  def log_publish_failure(*, **) = nil
  def publish_failing_for(_id, post_id) = @failing.include?(post_id) ? 60.0 : nil
  def published?(_id, post_id) = @published.include?(post_id)
  def skipped_recently?(_id, _post_id) = false
  def twitter_seen_any?(_id) = @seen.any?
  def twitter_seen_ids(_id, ids) = Set.new(ids.map(&:to_s)) & @seen
  def touch_twitter_seen(_id, ids) = @seen.merge(ids.map(&:to_s))
end

FeedPost = Struct.new(:id, :published_at, :external, :is_repost) do
  def url = nil
  def raw = nil
  def external_reply? = external
end

def runner_with(state, posts, published)
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap do |adapter|
      adapter.define_singleton_method(:fetch_posts) { |since: nil| posts.select { |p| since.nil? || p.published_at > since } }
      adapter.define_singleton_method(:fetch_timeline) { |**_opts, &block| posts.tap { |page| block&.call(page) } }
    end
  end
  publish = lambda do |post|
    next :skipped if state.published.include?(post.id)

    state.published << post.id
    published << post.id
    :published
  end
  runner.define_singleton_method(:process_post) { |_source, post| publish.call(post) }
  runner.define_singleton_method(:process_twitter_post) { |_source, post| publish.call(post) }
  runner
end

def source(platform, scheduling = {})
  Config::SourceConfig.new(id: "zb_#{platform}", platform: platform, source: { handle: 'zb' }, scheduling: scheduling)
end

# =============================================================================
section('Klidové okno (skip_hours): video vydané uvnitř nesmí zmizet')
# =============================================================================
video = FeedPost.new('nocni', Time.now - 3600)
state = MemoryState.new(last_success: Time.now - 3 * 3600)
published = []
runner = runner_with(state, [video], published)
quietly { runner.send(:process_source, source('youtube', { skip_hours: (0..23).to_a, max_posts_per_run: 3 })) }
test('v okně se nic nevydá', [], published)
quietly { runner.send(:process_source, source('youtube', { max_posts_per_run: 3 })) }
test('po okně video vyjde', ['nocni'], published)

# =============================================================================
section('Víc nových postů, než je limit běhu: zbytek vyjde příště')
# =============================================================================
videos = (1..5).map { |i| FeedPost.new("v#{i}", Time.now - 3600 + i) }
state = MemoryState.new(last_success: Time.now - 2 * 3600)
published = []
runner = runner_with(state, videos.reverse, published)
quietly { runner.send(:process_source, source('youtube', { max_posts_per_run: 3 })) }
test('první běh: tři nejstarší', %w[v1 v2 v3], published)
quietly { runner.send(:process_source, source('youtube', { max_posts_per_run: 3 })) }
test('druhý běh: zbytek', %w[v1 v2 v3 v4 v5], published)
test('pak je zdroj úspěšně zkontrolovaný', true, state.last_success > Time.now - 60)

published = []
state = MemoryState.new
runner = runner_with(state, videos.reverse, published)
quietly { runner.send(:process_source, source('youtube', { max_posts_per_run: 3 })) }
test('nový zdroj bez stavu: nic nevyjde, všechno je vyřízené', [[], %w[v1 v2 v3 v4 v5]], [published, state.published.sort])

published = []
runner = runner_with(MemoryState.new(last_success: Time.now - 2 * 3600), videos, published)
publish = runner.method(:process_post)
runner.define_singleton_method(:process_post) { |src, post| %w[v1 v2 v3].include?(post.id) ? :failed : publish.call(src, post) }
quietly { runner.send(:process_source, source('youtube', { max_posts_per_run: 3 })) }
test('posty, které Mastodon nebere, neblokují ostatní', %w[v4 v5], published)

# =============================================================================
section('RSS: víc nových článků, než je limit běhu')
# =============================================================================
articles = (1..8).map { |i| FeedPost.new("n#{i}", Time.now - 9000 + i * 60) }
week_old = FeedPost.new('týden starý', Time.now - 7 * 86_400)
state = MemoryState.new(last_success: Time.now - 3600, published: ['n2'])
published = []
runner = runner_with(state, [week_old, *articles], published)
run_rss = -> { quietly { runner.send(:process_source, source('rss', { max_posts_per_run: 3 })) } }
run_rss.call
test('nejdřív vyjdou nejstarší nevydané', %w[n1 n3 n4], published)
3.times { run_rss.call }
test('ostatní v dalších bězích, každý jednou, týden starý ne', %w[n1 n3 n4 n5 n6 n7 n8], published)

# =============================================================================
section('RSS bez dat: nové číslo časopisu se vydá postupně celé')
# =============================================================================
# Adaptér dává položkám bez data čas podle pořadí ve feedu, první je nejnovější
undated_feed = lambda do |*ids|
  ids.each_with_index.map { |id, i| FeedPost.new(id, Time.now - i / 1000.0).tap { |p| p.define_singleton_method(:raw) { { undated: true } } } }
end
run_undated = lambda do |ids, done:, runs: 1, extra: []|
  out = []
  runner = runner_with(MemoryState.new(last_success: Time.now - 3600, published: done), undated_feed.(*ids) + extra, out)
  runs.times { quietly { runner.send(:process_source, source('rss', { max_posts_per_run: 2 })) } }
  out
end
issue = %w[c7 c6 c5 c4 c3 c2 c1]
test('první běh: dva nejstarší z nových', %w[c1 c2], run_undated.(issue, done: []))
test('další běhy: zbytek, každý jednou', %w[c1 c2 c3 c4 c5 c6 c7], run_undated.(issue, done: [], runs: 6))
test('nové nad vydaným: vyjdou všechny nové', %w[c3 c4 c5 c6 c7], run_undated.(issue, done: %w[c1 c2], runs: 6))
test('nevydané pod už vydaným jsou staré, nevyjdou', %w[c6 c7], run_undated.(issue, done: %w[c5], runs: 6))
test('vydané připnuté nahoře: dál se berou jen nejnovější', %w[c6], run_undated.(issue, done: %w[c7], runs: 6))
test('starý článek s datem nevyjde ani vedle nových bez data', issue.reverse,
     run_undated.(issue, done: [], runs: 6, extra: [FeedPost.new('starý s datem', Time.now - 7 * 86_400)]))

# =============================================================================
section('resume: zvolený čas platí i pro stahování')
# =============================================================================
require 'tmpdir'
require_relative '../lib/source_wizard/source_manager'
Dir.mktmpdir do |dir|
  FileUtils.mkdir_p(File.join(dir, 'sources'))
  File.write(File.join(dir, 'sources', 'zb.yml'), "id: zb\nenabled: false\n")
  sql = nil
  conn = Object.new
  conn.define_singleton_method(:exec_params) { |query, _params| sql = "#{sql}#{query}" }
  conn.define_singleton_method(:exec) { |_sql| nil }
  manager = SourceManager.new(config_dir: dir, db_schema: 'zpravobot_test')
  manager.define_singleton_method(:ask_init_time) { Time.now }
  manager.define_singleton_method(:with_db) { |&block| block.call(conn) }
  quietly { manager.resume('zb') }
  test('last_success se nastaví také', true, sql.to_s.match?(/last_success\s*=\s*\$2/))
end

# =============================================================================
section('X: starý tweet na konci stránky není nový')
# =============================================================================
def poll(ids, seen:, failing: [])
  published = []
  state = MemoryState.new(seen: seen, failing: failing)
  runner = runner_with(state, ids.map { |id| FeedPost.new(id, Time.now) }, published)
  quietly { runner.send(:process_twitter_polling, source('twitter')) }
  [published, state]
end

published, state = poll(%w[90 80 70 12 11 10], seen: %w[90 80 70])
test('po smazání tweetu staré tweety nevyjdou', [], published)
test('označí se jako viděné', true, %w[12 11 10].all? { |id| state.seen.include?(id) })
test('nové tweety vyjdou dál', %w[91 92], poll(%w[92 91 80 70 10], seen: %w[80 70]).first)
test('nový tweet mezi známými vyjde', %w[85], poll(%w[90 85 80], seen: %w[90 80]).first)
test('známý jen připnutý nahoře: ostatní jsou nové', %w[91 92], poll(%w[5 92 91], seen: %w[5]).first)
test('tweet, který Mastodon nevzal, se zkouší dál', %w[60], poll(%w[90 80 60], seen: %w[90 80], failing: %w[60]).first)

# =============================================================================
section('X: známý tweet nahoře nezahodí nové pod sebou')
# =============================================================================
def snowflake(time) = (((time.to_f * 1000).to_i - 1_288_834_974_657) << 22).to_s
def ago(hours) = snowflake(Time.now - hours * 3600)

# Skutečné stránkování: další stránka se čte, dokud blok neřekne dost
def poll_pages(*pages, seen:, reposts: [], last_success: Time.now - 3000)
  published = []
  state = MemoryState.new(seen: seen, last_success: last_success)
  pages = pages.map { |ids| ids.map { |id| FeedPost.new(id, Time.now, false, reposts.include?(id)) } }
  runner = runner_with(state, [], published)
  adapter = Object.new
  adapter.define_singleton_method(:fetch_timeline) do |max_pages: 3, &enough|
    pages.first(max_pages).each_with_object([]) { |page, all| all.concat(page); break all if enough&.call(page) }
  end
  runner.define_singleton_method(:create_adapter) { |_source| adapter }
  quietly { runner.send(:process_twitter_polling, source('twitter')) }
  published
end

fresh = [0.2, 0.4, 0.6, 0.8].map { |hours| ago(hours) }
known_old = ago(200)
known = ago(2)
long_ago = [ago(3000), ago(3001)]
test('vlastní retweet staršího tweetu', fresh.reverse, poll_pages([fresh[0], known_old, *fresh[1..]], seen: [known_old], reposts: [known_old]))
test('nové pokračují na druhé stránce', fresh.reverse,
     poll_pages([fresh[0], known_old, fresh[1]], [*fresh[2..], known], seen: [known_old, known], reposts: [known_old]))
test('nový retweet starého cizího tweetu mezi čerstvými', [fresh[1], long_ago[0], fresh[0]],
     poll_pages([long_ago[1], known_old, fresh[0], long_ago[0], fresh[1]], seen: [long_ago[1], known_old], reposts: [long_ago[0]]))
test('staré tweety pod čerstvými se dál nevydají', fresh.first(2).reverse,
     poll_pages([fresh[0], known_old, fresh[1], *long_ago], seen: [known_old]))
two_days, four_days = [47, 100].map { |hours| ago(hours) } # jednou: o milisekundu později by to bylo jiné id
test('po dvoudenním výpadku vyjdou i dva dny staré', [two_days], poll_pages([known_old, four_days, two_days], seen: [known_old, four_days], last_success: Time.now - 48 * 3600))

section('X: obnovený zdroj nevydá tweety z doby pauzy')
resumed = lambda do |*pages, reposts: [], runs: 1|
  published = []
  state = MemoryState.new(seen: [known_old], last_success: Time.now - 3600)
  state.pending_start = Time.now - 3600
  posts = pages.flatten.map { |id| FeedPost.new(id, Time.now, false, reposts.include?(id)) }
  runner = runner_with(state, posts, published)
  runs.times { quietly { runner.send(:process_twitter_polling, source('twitter')) } }
  published
end
paused = [ago(3), ago(30)]
test('vyjde jen to, co přibylo po obnovení', [fresh[0]], resumed.call([fresh[0], *paused, known_old], runs: 2))
test('když nic nepřibylo, nevyjde nic', [], resumed.call([*paused, known_old], runs: 2))
test('nový retweet nad novým tweetem vyjde, z doby pauzy ne', [fresh[0], long_ago[0]],
     resumed.call([long_ago[0], fresh[0], paused[0], long_ago[1], known_old], reposts: long_ago, runs: 2))

# =============================================================================
section('X: rekonstrukce vlákna nevydává staré tweety')
# =============================================================================

chain_state = Object.new
def chain_state.find_by_post_id(_source, _id) = nil
threads = Processors::TwitterThreadProcessor.new(state_manager: chain_state, twitter_adapter: nil, publish_post: nil,
                                                 nitter_instance: 'https://nitter.example.com')
chain_published = []
threads.define_singleton_method(:publish_chain_tweet) { |_s, _h, id, _r| chain_published << id; "m#{id}" }
old_id = snowflake(Time.now - 174 * 86_400)
new_id = snowflake(Time.now - 600)
parent = quietly { threads.send(:reconstruct_chain, 'zb_twitter', 'zb', [old_id, new_id].map { |id| { id: id, username: 'zb', text_preview: '' } }) }
test('půl roku starý díl se nevydá, čerstvý ano', [new_id], chain_published)
test('navazuje se na čerstvý díl', "m#{new_id}", parent)

# =============================================================================
section('Odkazy: & zůstává &')
# =============================================================================
urls = Processors::UrlProcessor.new
fb = 'https://m.facebook.com/permalink.php?id=1000&story_fbid=pfbid02'
test('odkaz na Facebook', fb, urls.process_url(fb))
test('odkaz na YouTube v textu', 'Video https://www.youtube.com/watch?v=abc&t=120', urls.process_content('Video https://www.youtube.com/watch?v=abc&t=120'))

# =============================================================================
section('Text za odkazem nesmí zmizet')
# =============================================================================
text = "Program najdete na https://divadlo.cz\nPředprodej běží na https://listky.cz/premiera a začíná v pátek"
test('řádek končí krátkou doménou', text, urls.process_content(text))
text = "Kurzy https://www.cnb.cz/cs\nVíce na https://example.cz/clanek dnes večer"
test('řádek končí krátkou cestou', text, urls.process_content(text))
test('useknutá adresa na konci se dál maže', 'Více na', urls.process_content('Více na https://instagram.c'))

long = 'Dlouhá věta o tom, co se dnes stalo ve sněmovně. ' * 60
trimmed = Processors::ContentProcessor.new(max_length: 2160).process("Program https://web.cz/clanek a další informace\n#{long}")
test('zkrácení nezahodí text za první adresou', true, trimmed.length > 1800)
trimmed = Processors::ContentProcessor.new(max_length: 60, strategy: :word).process('Všechno podstatné najdete na adrese https://web.cz/clanek podrobnosti přineseme')
test('po zkrácení za adresou adresa zůstane', true, urls.process_content(trimmed).include?('https://web.cz/clanek'))
test('krácení dodrží limit', true, trimmed.length <= 60)

# =============================================================================
section('Slovo před třemi tečkami není useknutá adresa')
# =============================================================================
test('čas', 'Začínáme ve 20.15… Přijďte!', urls.process_content('Začínáme ve 20.15... Přijďte!'))
test('chybějící mezera', 'Konec.Začátek… tak', urls.process_content('Konec.Začátek... tak'))
test('zmínka', 'Díky @CT24zive@twitter.com… moc', urls.process_content('Díky @CT24zive@twitter.com... moc'))
test('useknutá adresa bez https se dál maže', 'Více: …', urls.process_content('Více: www.noviny.sk/115-clan...'))
test('useknutá adresa s cestou se dál maže', 'Více: …', urls.process_content('Více: noviny.sk/115-clan...'))

# =============================================================================
section('RSS a Facebook: text před řádkem s adresou')
# =============================================================================
def rss(text, title: nil, type: 'rss')
  post = Post.new(platform: 'rss', id: '1', url: 'https://web.cz/post/1', title: title, text: text, published_at: Time.now,
                  author: Author.new(username: 'web', full_name: 'Web'))
  Formatters::RssFormatter.new(rss_source_type: type).format(post)
end

out = rss("DUEL 17. KOLA\nSovy prohloubily krizi Opavy\nhttps://nbl.basketball\nChristmas 22 bodů", type: 'facebook')
test('nic z textu nezmizí', true, ['DUEL 17. KOLA', 'Sovy prohloubily', 'https://nbl.basketball', 'Christmas 22'].all? { |part| out.include?(part) })
test('adresa na začátku se dál přesune na konec', "Komentář\n\nhttps://web.cz/a", rss('https://web.cz/a Komentář').split("https://web.cz/post").first.rstrip)

section('RSS: článek bez perexu má titulek')
test('titulek místo holého odkazu', true, rss('', title: 'Světový dluh překonal maximum').start_with?('Světový dluh překonal maximum'))
test('s perexem zůstává jen perex', false, rss('Perex článku.', title: 'Titulek').include?('Titulek'))
test('vyrobený titulek „… Posted“ se nevypíše', false, rss('', title: 'Headliner Posted').include?('Posted'))
test('Facebook bez textu zůstává bez titulku', false, rss('', title: 'Headliner', type: 'facebook').include?('Headliner'))

# =============================================================================
section('Úprava, nebo další post podle šablony')
# =============================================================================
class EditState
  def initialize = @entries = []
  def add_to_edit_buffer(**entry) = @entries << entry
  def find_by_text_hash(_user, hash, source_ids:) = @entries.find { |e| e[:text_hash] == hash }
  def find_recent_buffer_entries(_user, source_ids:, within_seconds:) = @entries
end

def edit_action(first, second)
  detector = Processors::EditDetector.new(EditState.new)
  detector.add_to_buffer('zb', '100', 'zb', first, mastodon_id: 'M1')
  detector.check_for_edit('zb', '101', 'zb', second)[:action]
end

test('jiný žebříček s jiným odkazem je nový post', :publish_new,
     edit_action('Moje top 5 roku 2026: Seriály. https://topetka.cz/p/AAA', 'Moje top 5 roku 2026: Alba. https://topetka.cz/p/BBB'))
sentence = 'Ministr navrhuje vyšší trestněprávní ochranu zdravotníků, záchranářů, hasičů, členů horské služby a plavčíků'
test('opravený překlep i odkaz je pořád úprava', :update_existing,
     edit_action("#{sentence} dnes https://web.cz/a", "#{sentence} dnez https://web.cz/b"))
test('opravený text se stejným odkazem je úprava', :update_existing,
     edit_action('Moje top 5 roku 2026: Seriály. https://topetka.cz/p/AAA', 'Moje top 5 roku 2026: Seriaály. https://topetka.cz/p/AAA'))

# =============================================================================
section('Bluesky: reposty a citace s obrázkem')
# =============================================================================
AUTHOR = { 'did' => 'did:plc:a', 'handle' => 'zb.test', 'displayName' => 'Zb' }.freeze
def bsky_item(rkey, indexed_at, embed: nil, record_embed: nil, reposted_at: nil)
  item = { 'post' => { 'uri' => "at://did:plc:a/app.bsky.feed.post/#{rkey}", 'cid' => rkey, 'author' => AUTHOR,
                       'record' => { 'text' => rkey, 'embed' => record_embed }, 'embed' => embed, 'indexedAt' => indexed_at.iso8601 } }
  item['reason'] = { '$type' => 'app.bsky.feed.defs#reasonRepost', 'by' => { 'handle' => 'bot.test' }, 'indexedAt' => reposted_at.iso8601 } if reposted_at
  item
end

def bsky(items, since)
  adapter = Adapters::BlueskyAdapter.new(handle: 'bot.test')
  quietly { adapter.send(:process_feed_response, { 'feed' => items }, since) }
end

now = Time.now
since = now - 600
test('čerstvý repost staršího postu projde', 1, bsky([bsky_item('a', now - 86_400, reposted_at: now - 60)], since).length)
test('starý repost už ne', 0, bsky([bsky_item('a', now - 86_400, reposted_at: now - 3600)], since).length)
test('starý vlastní post ne', 0, bsky([bsky_item('a', now - 86_400)], since).length)

quoted = { 'uri' => 'at://did:plc:b/app.bsky.feed.post/q1', 'author' => { 'handle' => 'citovany.test' }, 'value' => { 'text' => 'původní' } }
embed = { '$type' => 'app.bsky.embed.recordWithMedia#view', 'record' => { 'record' => quoted },
          'media' => { '$type' => 'app.bsky.embed.images#view', 'images' => [{ 'fullsize' => 'https://cdn.test/1.jpg' }] } }
post = bsky([bsky_item('c', now, embed: embed, record_embed: { '$type' => 'app.bsky.embed.recordWithMedia' })], since).first
test('citace s obrázkem zná autora', 'citovany.test', post.quoted_post && post.quoted_post[:author].username)

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
