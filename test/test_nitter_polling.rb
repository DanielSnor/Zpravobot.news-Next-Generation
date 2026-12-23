#!/usr/bin/env ruby
# frozen_string_literal: true

# Nitter polling — náhrada IFTTT webhooků (offline, bez DB a sítě)
#
# Hlídá:
# - TwitterAdapter#fetch_timeline: /with_replies/rss, stránkování přes min-id, chyby
# - Orchestrator#process_twitter_polling: seed při přepnutí, evidence viděných
#   místo filtru podle času (retweet nese datum původního tweetu), cizí odpovědi
#   mimo zpracování, od nejstaršího bez zahazování, rate limit nic neztratí
# - interval podle priority (platforms/twitter.yml) a tolerance taktu cronu
#
# Run: ruby test/test_nitter_polling.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'set'
require 'time'
require 'stringio'

# Stub 'pg' gem — DB se tu nepoužívá
unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require_relative '../lib/config/config_loader'
require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/orchestrator'

puts '=' * 60
puts 'Nitter Polling Tests'
puts '=' * 60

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

# =============================================================================
# Pomůcky: syntetický Nitter RSS + podstrčený HttpClient
# =============================================================================

HANDLE = 'zbtest'
NITTER = 'http://nitter.test'
NOW = Time.utc(2026, 12, 8, 9, 0, 0)

FakeResponse = Struct.new(:code, :body, :hdrs) do
  def [](key) = (hdrs || {})[key.to_s.downcase]
  def message = "status #{code}"
end

# item: { id:, kind: :own|:self_reply|:external_reply|:retweet, at: Time, by: 'jiny' }
def rss_item(item)
  id = item[:id].to_s
  at = item[:at] || NOW
  title, creator = case item[:kind]
                   when :self_reply     then ["R to @#{HANDLE}: pokracovani #{id}", HANDLE]
                   when :external_reply then ["R to @#{item[:to] || 'nekdojiny'}: odpoved #{id}", HANDLE]
                   when :retweet        then ["RT by @#{HANDLE}: puvodni #{id}", item[:by] || 'nekdojiny']
                   else                      ["vlastni tweet #{id}", HANDLE]
                   end
  <<~XML
    <item>
      <title>#{title}</title>
      <dc:creator>@#{creator}</dc:creator>
      <description><![CDATA[<p>#{title.sub(/^(R to @\w+|RT by @\w+): /, '')}</p>]]></description>
      <pubDate>#{at.httpdate}</pubDate>
      <guid>#{item[:guid_url] ? "#{NITTER}/#{creator}/status/#{id}#m" : id}</guid>
      <link>#{NITTER}/#{creator}/status/#{id}#m</link>
    </item>
  XML
end

def rss(items)
  <<~XML
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
    <title>#{HANDLE}</title>
    #{items.map { |i| rss_item(i) }.join}
    </channel></rss>
  XML
end

# pages: { nil => [items, next_cursor], 'c1' => [items, next_cursor], ... }
# Vrací seznam vyžádaných URL
def with_nitter(pages, status: {})
  requested = []
  Adapters::TwitterAdapter.clear_response_cache # každý případ má svůj Nitter
  original = HttpClient.method(:get)
  HttpClient.define_singleton_method(:get) do |url, **_opts|
    requested << url
    cursor = url[/[?&]cursor=([^&]+)/, 1]
    cursor = URI.decode_www_form_component(cursor) if cursor
    code = status.fetch(cursor, 200)
    items, next_cursor = pages.fetch(cursor, [[], nil])
    FakeResponse.new(code.to_s, rss(items), next_cursor ? { 'min-id' => next_cursor } : {})
  end
  yield requested
ensure
  HttpClient.define_singleton_method(:get, original)
end

def quietly
  old_out = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old_out
end

def adapter
  Adapters::TwitterAdapter.new(handle: HANDLE, nitter_instance: NITTER)
end

# =============================================================================
# 2. TwitterAdapter#fetch_timeline
# =============================================================================
section('TwitterAdapter#fetch_timeline')

with_nitter({ nil => [[{ id: 11 }, { id: 10 }], 'c1'], 'c1' => [[{ id: 9 }], nil] }) do |req|
  posts = nil
  quietly { posts = adapter.fetch_timeline }
  test('bez bloku jen první stránka', %w[11 10], posts.map(&:id))
  test('adresa je /with_replies/rss', "#{NITTER}/#{HANDLE}/with_replies/rss", req.first)
  test('jediný požadavek', 1, req.length)
end

# Nitter u starších tweetů dává do <guid> celou URL (8.12.2026: @vystrahy, staré RT
# u @janmolacek) — do twitter_seen_tweets.tweet_id (VARCHAR 32) smí jen číslo
with_nitter({ nil => [[{ id: 2130281723984277854 }, { id: 1314944284915912705, guid_url: true }], nil] }) do |_req|
  posts = nil
  quietly { posts = adapter.fetch_timeline }
  test('guid jako URL → ID je číslo tweetu', %w[2130281723984277854 1314944284915912705], posts.map(&:id))
end

with_nitter({ nil => [[{ id: 11 }], 'a/b+c='], 'a/b+c=' => [[{ id: 10 }], 'c2'], 'c2' => [[{ id: 9 }], 'c3'] }) do |req|
  posts = nil
  quietly { posts = adapter.fetch_timeline(max_pages: 3) { |_page| false } }
  test('stránkuje přes min-id až do max_pages', %w[11 10 9], posts.map(&:id))
  test('kurzor je v URL zakódovaný', true, req[1].end_with?('?cursor=a%2Fb%2Bc%3D'))
  test('nestáhne čtvrtou stránku', 3, req.length)
end

with_nitter({ nil => [[{ id: 11 }], 'c1'], 'c1' => [[{ id: 10 }], nil] }) do |req|
  quietly { adapter.fetch_timeline { |_page| true } }
  test('blok vrátí true → další stránka se nestahuje', 1, req.length)
end

with_nitter({ nil => [[{ id: 11 }], nil] }, status: { nil => 503 }) do
  raised = begin
    quietly { adapter.fetch_timeline }
    nil
  rescue Adapters::TwitterAdapter::FeedError => e
    e
  end
  test('HTTP chyba první stránky → FeedError', true, raised.is_a?(Adapters::TwitterAdapter::FeedError))
end

with_nitter({ nil => [[{ id: 11 }], 'c1'], 'c1' => [[{ id: 10 }], nil] }, status: { 'c1' => 429 }) do
  posts = nil
  quietly { posts = adapter.fetch_timeline { |_page| false } }
  test('chyba druhé stránky → vrátí, co má', %w[11], posts.map(&:id))
end

old = NOW - (2 * 365 * 86_400)
with_nitter({ nil => [[{ id: 5, kind: :retweet, at: old, by: 'jiny' },
                       { id: 4, kind: :external_reply },
                       { id: 3, kind: :self_reply }], nil] }) do
  posts = nil
  quietly { posts = adapter.fetch_timeline }
  rt, ext, slf = posts
  test('retweet: ID původního tweetu', '5', rt.id)
  test('retweet: datum původního tweetu (proto nejde filtrovat časem)', old.to_i, rt.published_at.to_i)
  test('retweet není odpověď', false, rt.external_reply?)
  test('odpověď cizímu = external_reply?', true, ext.external_reply?)
  test('odpověď sobě není external_reply?', false, slf.external_reply?)
end

# =============================================================================
# 3. Orchestrator#process_twitter_polling
# =============================================================================
section('Orchestrator#process_twitter_polling')

class FakeState
  attr_reader :seen, :checks, :incomplete, :failures

  def initialize(seen = [], failing_for: {})
    @seen = Set.new(seen.map(&:to_s))
    @checks = []
    @incomplete = []
    @failures = []
    @failing_for = failing_for
  end

  def publish_failing_for(_sid, post_id) = @failing_for[post_id]
  def log_publish_failure(_sid, post_id:) = @failures << post_id
  def mark_check_incomplete(_sid, posts_published: 0, error: nil) = @incomplete << [posts_published, error]
  def pending_start(_id) = nil
  def get_source_state(_sid) = nil

  def twitter_seen_any?(_sid) = !@seen.empty?
  def twitter_seen_ids(_sid, ids) = Set.new(ids.map(&:to_s).select { |i| @seen.include?(i) })

  def touch_twitter_seen(_sid, ids)
    ids.each { |i| @seen << i.to_s }
    ids.size
  end

  def log_fetch(*, **); end
  def mark_check_success(_sid, posts_published:) = @checks << posts_published
end

POLL_SOURCE = Config::SourceConfig.new(id: 'zbtest_twitter', platform: 'twitter', source: { handle: HANDLE })

# @return [Hash] { processed: [ids v pořadí zpracování], state: FakeState, requests: [...] }
def poll(pages, seen: [], results: {}, failing_for: {})
  state = FakeState.new(seen, failing_for: failing_for)
  processed = []
  requests = nil
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  runner.define_singleton_method(:create_adapter) { |_source| adapter }
  runner.define_singleton_method(:process_twitter_post) do |_source, post|
    processed << post.id
    results.fetch(post.id, :published)
  end
  with_nitter(pages) do |req|
    quietly { runner.send(:process_twitter_polling, POLL_SOURCE) }
    requests = req
  end
  { processed: processed, state: state, requests: requests }
end

# 3a. První běh zdroje: jen seed, nic nevyjde
r = poll({ nil => [[{ id: 300 }, { id: 200, kind: :retweet }, { id: 100 }], nil] })
test('seed: nic se nezpracuje', [], r[:processed])
test('seed: vše z první stránky je viděné', true, %w[300 200 100].all? { |i| r[:state].seen.include?(i) })
test('seed: běh je úspěšný s 0 posty', [0], r[:state].checks)

# 3b. Běžný běh: připnutý nahoře, nové mezi, známý dole
feed = [
  { id: 100, at: NOW - (400 * 86_400) },           # připnutý, starý
  { id: 305 },                                     # nejnovější vlastní
  { id: 304, kind: :external_reply },              # odpověď cizímu
  { id: 303, kind: :retweet, at: NOW - (700 * 86_400) }, # retweet starého tweetu
  { id: 302, kind: :self_reply },                  # vlákno
  { id: 301 },
  { id: 200 }                                      # už známý
]
r = poll({ nil => [feed, 'c1'] }, seen: %w[100 200])
test('zpracuje od nejstaršího, bez cizí odpovědi', %w[301 302 303 305], r[:processed])
test('retweet starého tweetu projde (filtr času by ho zahodil)', true, r[:processed].include?('303'))
test('cizí odpověď je označená jako viděná', true, r[:state].seen.include?('304'))
test('zpracované jsou označené jako viděné', true, %w[301 302 303 305].all? { |i| r[:state].seen.include?(i) })
test('nejstarší položka je známá → druhá stránka se nestahuje', 1, r[:requests].length)
test('počet publikovaných do source_state', [4], r[:state].checks)

# 3c. Víc než 10 nových přes dvě stránky — nic se nezahodí, připnutý nezastaví stránkování
page1 = [{ id: 100, at: NOW - (400 * 86_400) }] + (420).downto(401).map { |i| { id: i } }
page2 = (400).downto(396).map { |i| { id: i } } + [{ id: 150 }]
r = poll({ nil => [page1, 'c1'], 'c1' => [page2, 'c2'], 'c2' => [[{ id: 50 }], nil] }, seen: %w[100 150])
expected = (396..420).map(&:to_s)
test('25 nových přes dvě stránky — všechny, od nejstaršího', expected, r[:processed])
test('připnutý známý tweet nahoře nezastaví stránkování', 2, r[:requests].length)

# 3d. Rate limit Mastodonu: zbytek zůstane neviděný → přijde příště
feed = [{ id: 503 }, { id: 502 }, { id: 501 }, { id: 200 }]
r = poll({ nil => [feed, nil] }, seen: %w[200], results: { '502' => :rate_limited })
test('po rate limitu se dál nezpracovává', %w[501 502], r[:processed])
test('úspěšný před limitem je viděný', true, r[:state].seen.include?('501'))
test('rate-limitovaný a další zůstanou neviděné', [false, false], [r[:state].seen.include?('502'), r[:state].seen.include?('503')])

# 3e. Strop na běh jen odkládá
feed = (660).downto(601).map { |i| { id: i } } + [{ id: 200 }]
r = poll({ nil => [feed, nil] }, seen: %w[200])
test("strop #{Orchestrator::Runner::TWITTER_MAX_NEW_PER_RUN} — zpracuje nejstarší", (601..650).map(&:to_s), r[:processed])
test('zbytek nad stropem zůstane neviděný', false, r[:state].seen.include?('651'))

# 3f. Mastodon post nevzal (timeout, chyba) → tweet nesmí zmizet
feed = [{ id: 703 }, { id: 702 }, { id: 701 }, { id: 200 }]
r = poll({ nil => [feed, nil] }, seen: %w[200], results: { '702' => :failed })
test('selhání nezastaví ostatní tweety', %w[701 702 703], r[:processed])
test('neúspěšný tweet zůstane neviděný → zkusí se příště', false, r[:state].seen.include?('702'))
test('selhání se zapíše', %w[702], r[:state].failures)
test('kontrola zdroje není úspěšná', [[], [[2, '1 posts not published']]], [r[:state].checks, r[:state].incomplete])

r = poll({ nil => [feed, nil] }, seen: %w[200], results: { '702' => :failed }, failing_for: { '702' => 11 * 3600.0 })
test('po 11 h se ještě zkouší', false, r[:state].seen.include?('702'))
r = poll({ nil => [feed, nil] }, seen: %w[200], results: { '702' => :failed }, failing_for: { '702' => 13 * 3600.0 })
test('po 13 h se vzdá, aby se nevracel donekonečna', true, r[:state].seen.include?('702'))
test('po vzdání je zdroj zase v pořádku', [2], r[:state].checks)

# =============================================================================
# 4. Ostatní platformy: Bluesky bere jen posty novější než last_success
# =============================================================================
section('Orchestrator#process_source: neúspěšná publikace')

def check_source(results)
  state = FakeState.new
  state.define_singleton_method(:get_source_state) { |_sid| { last_success: NOW - 86_400, last_check: NOW - 86_400 } }
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  posts = results.keys.map { |id| Struct.new(:id, :url, :published_at).new(id, nil, NOW) }
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap { |a| a.define_singleton_method(:fetch_posts) { |since: nil| posts } }
  end
  runner.define_singleton_method(:process_post) { |_source, post| results[post.id] }
  source = Config::SourceConfig.new(id: 'zb_bluesky', platform: 'bluesky', source: { handle: 'zb.test' })
  quietly { runner.send(:process_source, source) }
  state
end

test('vše vyšlo → úspěch', [[1], []], check_source('a' => :published).then { |s| [s.checks, s.incomplete] })
test('selhání → last_success se neposune', [[], [[1, '1 posts not published']]],
     check_source('a' => :published, 'b' => :failed).then { |s| [s.checks, s.incomplete] })
test('rate limit → last_success se neposune, ale není to chyba', [[], [[1, nil]]],
     check_source('a' => :published, 'b' => :rate_limited).then { |s| [s.checks, s.incomplete] })

# =============================================================================
# 5. Interval podle priority (scheduling.priority_intervals platformy)
# =============================================================================
section('ConfigLoader: scheduling.priority_intervals')

require 'tmpdir'
require 'fileutils'

Dir.mktmpdir('zbnw-intervals') do |dir|
  FileUtils.mkdir_p(File.join(dir, 'platforms'))
  FileUtils.mkdir_p(File.join(dir, 'sources'))
  # global.yml má interval vždy — právě proto ho po sloučení nejde odlišit od zdroje
  File.write(File.join(dir, 'global.yml'), "scheduling:\n  priority: normal\n  interval_minutes: 10\n")
  FileUtils.cp(Dir[File.expand_path('../config/platforms/*.yml', __dir__)], File.join(dir, 'platforms'))

  {
    'tw_high'    => "platform: twitter\nenabled: true\nscheduling:\n  priority: high\n",
    'tw_normal'  => "platform: twitter\nenabled: true\nscheduling:\n  priority: normal\n",
    'tw_low'     => "platform: twitter\nenabled: true\nscheduling:\n  priority: low\n",
    'tw_default' => "platform: twitter\nenabled: true\n",
    'tw_own'     => "platform: twitter\nenabled: true\nscheduling:\n  priority: low\n  interval_minutes: 10\n",
    'rss_high'   => "platform: rss\nenabled: true\nscheduling:\n  priority: high\n",
    'rss_normal' => "platform: rss\nenabled: true\n",
    'rss_low'    => "platform: rss\nenabled: true\nscheduling:\n  priority: low\n",
    'rss_own'    => "platform: rss\nenabled: true\nscheduling:\n  priority: low\n  interval_minutes: 5\n",
    'web_facebook'  => "platform: rss\nenabled: true\nscheduling:\n  priority: normal\n",
    'web_instagram' => "platform: rss\nenabled: true\nscheduling:\n  priority: low\n",
    'web_label'     => "platform: rss\nrss_source_type: threads\nenabled: true\nscheduling:\n  priority: high\n",
    'yt_low'     => "platform: youtube\nenabled: true\nscheduling:\n  priority: low\n",
    'bs_low'     => "platform: bluesky\nenabled: true\nscheduling:\n  priority: low\n"
  }.each { |id, yml| File.write(File.join(dir, 'sources', "#{id}.yml"), "id: #{id}\n#{yml}") }

  loader = Config::ConfigLoader.new(dir)
  interval = ->(id) { Config::SourceConfig.new(loader.load_source(id)).interval_minutes }

  test('twitter high → 10 min', 10, interval.call('tw_high'))
  test('twitter normal → 20 min', 20, interval.call('tw_normal'))
  test('twitter low → 50 min', 50, interval.call('tw_low'))
  test('twitter bez priority → normal 20 min', 20, interval.call('tw_default'))
  test('vlastní interval zdroje má přednost před tabulkou', 10, interval.call('tw_own'))
  test('rss high, normal, low → 10, 20, 50 min', [10, 20, 50], %w[rss_high rss_normal rss_low].map(&interval))
  test('vlastní interval má přednost i u rss', 5, interval.call('rss_own'))
  test('Facebook, Instagram a Threads přes RSS drží svých 60 min', [60, 60, 60], %w[web_facebook web_instagram web_label].map(&interval))
  test('platforma bez tabulky → beze změny', [30, 10], %w[yt_low bs_low].map(&interval))
  test('cache platformy se nepřepsala (normal po high/low)', 20,
       Config::SourceConfig.new(Config::ConfigLoader.new(dir).tap { |l| l.load_source('tw_high') }.load_source('tw_normal')).interval_minutes)
end

# =============================================================================
# 6. Orchestrator#source_due? — tolerance taktu cronu
# =============================================================================
section('Orchestrator#source_due?: tolerance')

due_runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
ten_min = Config::SourceConfig.new(id: 'x', platform: 'rss', scheduling: { interval_minutes: 10 })
due = ->(ago) { due_runner.send(:source_due?, ten_min, { last_check: Time.now - ago }) }

test('595 s z 600 → zdroj je na řadě (cron jede o pár sekund dřív)', true, due.call(595))
test('600 s → na řadě', true, due.call(600))
test('500 s z 600 → ještě ne', false, due.call(500))
test('bez last_check → na řadě', true, due_runner.send(:source_due?, ten_min, { last_check: nil }))

# =============================================================================
puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60

exit($failed.zero? ? 0 : 1)
