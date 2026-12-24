#!/usr/bin/env ruby
# frozen_string_literal: true

# Údržbot: přechodné problémy, hlídání zdrojů, příkazy správce a návrhy
# Offline, databáze i Mastodon jsou nahrazené.
# Run: ruby test/test_udrzbot_actions.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
begin
  require 'pg'
rescue LoadError
  module PG
    class Error < StandardError; end
    class UndefinedColumn < Error; end
    module TextEncoder
      class Array
        def encode(list) = "{#{list.join(',')}}"
      end
    end
  end
  $LOADED_FEATURES << 'pg.rb'
  module Kernel
    alias_method :require_without_pg, :require
    def require(name) = name == 'pg' ? false : require_without_pg(name)
  end
end
require 'json'
require 'tmpdir'
require 'fileutils'
require 'stringio'
require 'time'
require 'health/alert_dispatcher'
LOADED_WITH_WATCH = $LOADED_FEATURES.grep(%r{/lib/adapters/})
require 'health/missed_posts'
require 'monitoring/command_listener'
require 'monitoring/source_actions'
require 'monitoring/post_lookup'

$passed = 0
$failed = 0

def check(name, expected)
  actual = begin
    yield
  rescue StandardError => e
    "#{e.class}: #{e.message} (#{e.backtrace.first})"
  end
  if expected == actual
    puts "  \e[32m✓\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m✗\e[0m #{name}\n    Expected: #{expected.inspect}\n    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

def section(title) = puts("\n--- #{title} ---")

def quietly
  out = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = out
end

TMP = Dir.mktmpdir('udrzbot')
at_exit { FileUtils.rm_rf(TMP) }
def dir(name) = File.join(TMP, name).tap { |d| FileUtils.mkdir_p(d) }

def problem(name, transient: false, level: :warning, message: 'x')
  CheckResult.new(name: name, level: level, message: message, transient: transient)
end
OK = CheckResult.new(name: 'Mastodon API', level: :ok, message: 'OK')

# Posune zapsaný stav do minulosti, jako by od posledního běhu uplynul čas
def age(path, minutes)
  text = File.read(path).gsub(/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d/) { |t| (Time.parse(t) - minutes * 60).iso8601 }
  File.write(path, text)
end

# =============================================================================
section('Přechodné problémy')
# =============================================================================
state = File.join(dir('stav'), 'alert_state.json')
step = lambda do |results, after: 0|
  age(state, after) if after.positive?
  manager = AlertStateManager.new(state)
  analysis = manager.analyze(results)
  manager.update_state(results, analysis)
  analysis
end
noisy = problem('Log Errors', transient: true)

check('chyby v logu se hned nehlásí', false) { step.([noisy])[:should_alert] }
check('ani po hodině', false) { step.([noisy], after: 60)[:should_alert] }
check('po dvou hodinách ano, i s dobou trvání', ['Log Errors', 125]) { step.([noisy], after: 65)[:persisting].first.values_at(:name, :duration_minutes) }
check('za půl hodiny se neopakují', false) { step.([noisy], after: 35)[:should_alert] }
check('konec ohlášeného problému se ohlásí', ['Log Errors']) { step.([OK]); step.([OK], after: 11)[:resolved].map { |p| p[:name] } }

FileUtils.rm_f(state)
check('co odezní samo, neohlásí začátek ani konec', [false, false, false]) do
  [step.([noisy]), step.([OK], after: 40), step.([OK], after: 11)].map { |a| a[:should_alert] }
end
check('ale zapíše se do souhrnu', [{ name: 'Log Errors', count: 1, longest_minutes: 41 }]) { AlertStateManager.new(state).quiet_episodes }
check('po dni ze souhrnu zmizí', []) { age(state, 24 * 60); AlertStateManager.new(state).quiet_episodes }

FileUtils.rm_f(state)
check('ze zátěže plný disk: hlásí se hned', ['Server']) do
  step.([problem('Server', transient: true)])
  step.([problem('Server', level: :critical, message: 'Disk: 97%')], after: 5)[:new].map { |p| p[:name] }
end
FileUtils.rm_f(state)
check('skutečná porucha se hlásí hned', true) { step.([problem('Mastodon API', level: :critical)])[:should_alert] }
check('stav ze starší verze se načte', false) do
  File.write(state, JSON.generate('problems' => { 'Log Errors' => { 'first_seen_at' => Time.now.iso8601, 'last_alert_at' => Time.now.iso8601, 'level' => 'warning' } }))
  step.([noisy])[:should_alert]
end

# =============================================================================
section('Hlídání zdrojů')
# =============================================================================
class FakeConn
  attr_reader :closed

  def initialize(&answer) = @answer = answer
  def exec_params(sql, params = []) = @answer.call(sql, params)
  def exec(*) = nil
  def close = @closed = true
end
no_idle = Object.new.tap { |l| l.define_singleton_method(:load_source) { |id| { monitoring: { ok_if_idle: id == 'klidny_rss' } } } }

burst_conn = FakeConn.new do |sql, params|
  if sql.include?('HAVING')
    [['bezne_rss', 10], ['nove_rss', 7], ['vlna_rss', 10]].map { |id, n| { 'source_id' => id, 'posts' => n.to_s } }
  else
    [{ 'usual' => { 'bezne_rss' => '10', 'vlna_rss' => '1' }[params.first] }]
  end
end
check('vlna se měří proti zvyku zdroje', [['nove_rss', 7, nil], ['vlna_rss', 10, 1]]) do
  SourceWatch.new({}, conn: burst_conn).bursts.map { |b| b.values_at(:source_id, :count, :usual) }
end
silent_conn = FakeConn.new do |_sql, _params|
  %w[klidny_rss tichy_rss].map { |id| { 'source_id' => id, 'last_post' => 'T', 'quiet' => (8.2 * 86_400).to_s, 'longest' => (2.4 * 86_400).to_s } }
end
check('ticho: zdroj s ok_if_idle se vynechá', ['tichy_rss: 8 dní nic (nejdelší pauza dosud 2,4 dne)']) do
  SourceWatch.new({}, conn: silent_conn, config_loader: no_idle).silent.map { |s| SourceWatch.describe_silent(s) }
end

# =============================================================================
section('Mlčí autor, nebo to nevydáváme my?')
# =============================================================================
HOUR = 3600
LAST = Time.now - 100 * HOUR
def offered(id, hours_ago, platform: 'twitter', **rest)
  Post.new(platform: platform, id: id, url: "https://example.com/#{id}", text: "text #{id}",
           published_at: Time.now - hours_ago * HOUR, author: Author.new(username: 'zb'), **rest)
end
missed = lambda do |posts, platform: 'twitter', filtering: {}, known: []|
  loader = Object.new.tap { |l| l.define_singleton_method(:load_source) { |id| { id: id, platform: platform, filtering: filtering } } }
  query = ->(_sql, _params) { known.map { |id| { 'post_id' => id } } }
  quietly { MissedPosts.new(query, config_loader: loader, fetch: ->(_) { posts.respond_to?(:call) ? posts.call : posts }).count('zb', LAST.utc.to_s) }
end

check('běžná kontrola stahování zdrojů nenačítá', []) { LOADED_WITH_WATCH }
check('starší než poslední vydaný se nepočítají', 0) { missed.([offered('1', 101), offered('2', 200)]) }
check('novější, který nevyšel, se počítá', 2) { missed.([offered('1', 50), offered('2', 60), offered('3', 200)]) }
check('vydaný nebo přeskočený se nepočítá', 1) { missed.([offered('1', 50), offered('2', 60)], known: ['2']) }
check('čerstvý ještě čeká na svůj běh', 0) { missed.([offered('1', 1)]) }
check('odpověď cizímu účtu na X se nevydává', 0) { missed.([offered('1', 50, is_reply: true, reply_to_handle: 'jiny')]) }
check('co neprojde filtrem, nechybí', 1) do
  missed.([offered('1', 50, is_repost: true), offered('2', 50)], platform: 'bluesky', filtering: { skip_retweets: true })
end
check('RSS bez data nejde porovnat', 0) { missed.([offered('1', 50, platform: 'rss', raw: { undated: true })], platform: 'rss') }
check('nedostupný zdroj není totéž co mlčící', nil) { missed.(-> { raise 'HTTP 429' }) }

# =============================================================================
section('Co odejde a komu')
# =============================================================================
class FakeWatch
  attr_accessor :bursts, :failing, :silent, :offers

  def initialize = (@bursts, @failing, @silent, @offers = [], [], [], {})
  def missed(source) = @offers.fetch(source[:source_id], 0)
  def close = nil
end
ADMIN = 'spravce@example.com'
def dispatcher(name, watch, admins: [ADMIN], delivered: true)
  config = { health_log_dir: dir(name), alert_visibility: 'private', command_listener: { action_accounts: admins }, database: { schema: 'x' } }
  monitor = HealthMonitor.allocate
  monitor.instance_variable_set(:@config, config)
  posts = []
  monitor.define_singleton_method(:post_to_mastodon) { |text, visibility:| posts << [visibility, text]; delivered }
  [AlertDispatcher.new(config, monitor, watch: watch), posts]
end

watch = FakeWatch.new
watch.bursts = [{ source_id: 'vlna_rss', count: 10, usual: 1 }]
check('vlna: správci odejde soukromý návrh', ['direct', true, true]) do
  bot, posts = dispatcher('vlna', watch)
  quietly { bot.alert([OK]) }
  [posts[0][0], posts[0][1].start_with?("@#{ADMIN} "), posts[0][1].include?('1) vlna_rss: vydal 10 postů za čtvrt hodiny (obvykle nejvýš 1)')]
end
check('tentýž návrh se neopakuje', 0) { bot, posts = dispatcher('vlna', watch); quietly { bot.alert([OK]) }; posts.size }
check('neodeslaný návrh se nezapamatuje', [{}, 1]) do
  bot, = dispatcher('neodeslano', watch, delivered: false)
  quietly { bot.alert([OK]) }
  before = Monitoring::Proposals.new(dir('neodeslano')).open
  bot, posts = dispatcher('neodeslano', watch)
  quietly { bot.alert([OK]) }
  [before, posts.size]
end
check('bez správce se návrhy neposílají', 0) { bot, posts = dispatcher('bez', watch, admins: nil); quietly { bot.alert([OK]) }; posts.size }
check('neodeslané upozornění odejde příště', [1, 1]) do
  Array.new(2) { |i| bot, posts = dispatcher('alert', FakeWatch.new, delivered: i == 1); quietly { bot.alert([problem('Webhook Server', level: :critical)]) }; posts.size }
end

quiet = FakeWatch.new
quiet.silent = [{ source_id: 'tichy_rss', days: 8.0, usual_days: 2.4, last_post: 'T1' }]
morning = lambda do |results = [OK]|
  bot, posts = dispatcher('rano', quiet)
  quietly { bot.heartbeat(results) }
  posts[0][1]
end
check('ráno: ticho autora se jen započítá, a to jednou', [[true, false], [false, false], true]) do
  first = morning.call
  second = morning.call
  [first, second].map { |t| [t.include?('na zdroji není co vydat: 1'), t.include?('tichy_rss')] } << second.include?('Ztichlých celkem: 1')
end
check('nové ticho téhož zdroje se započítá znovu', true) { quiet.silent[0][:last_post] = 'T2'; morning.call.include?('není co vydat: 1') }
check('co autor vydal a nám nevyšlo, se vypíše, i když ticho už bylo ohlášené', [true, false]) do
  quiet.offers['tichy_rss'] = 3
  Array.new(2) { morning.call.include?('tichy_rss: 8 dní nic, nevydaných příspěvků: 3') }
end
check('neověřený zdroj se vypíše a zítra zkusí znovu', [true, true, true]) do
  quiet.silent[0][:last_post] = 'T3'
  quiet.offers['tichy_rss'] = nil
  two = Array.new(2) { morning.call.include?("nepodařilo ověřit:\n   • tichy_rss: 8 dní nic") }
  quiet.offers['tichy_rss'] = 0
  two << morning.call.include?('není co vydat: 1')
end
check('stav uložený starší verzí se načte', [false, true]) do
  File.write(File.join(dir('rano'), 'silence_state.json'), JSON.generate('tichy_rss' => 'T3'))
  before = morning.call.include?('není co vydat')
  quiet.offers['tichy_rss'] = 1
  [before, morning.call.include?('nevydaných příspěvků: 1')]
end
quiet.silent = []
check('bez ztichlých zdrojů se o tichu nepíše', false) { morning.call.match?(/tich/i) }
quiet.silent = [{ source_id: 'tichy_rss', days: 8.0, usual_days: 2.4, last_post: 'T1' }]
check('souhrn přijde i při problému a řekne to', [true, false]) do
  text = morning.call([OK, problem('Server', message: 'Disk: 92%')])
  [text.include?('Server: Disk: 92%'), text.include?('běží normálně')]
end

# =============================================================================
section('Návrhy')
# =============================================================================
store = Monitoring::Proposals.new(dir('navrhy'))
offer = ->(source, now = Time.now) { store.offer([{ key: source, action: 'pause', source_id: source, reason: 'r', valid_for: 3600, quiet_for: 7200 }], now) { true } }
check('návrh jde provést jen jednou', ['a_rss', nil]) { offer.('a_rss'); [store.take(1)&.fetch('source_id'), store.take(1)] }
check('číslo se po vyřízení nepoužije znovu', [2]) { offer.('b_rss'); store.open.keys }
check('prošlý návrh neplatí', nil) { store.take(2, Time.now + 3601) }

# =============================================================================
section('Příkazy správce')
# =============================================================================
root = dir('config')
FileUtils.mkdir_p(File.join(root, 'sources'))
def write_source(root, id, account, enabled: true)
  File.write(File.join(root, 'sources', "#{id}.yml"), "id: #{id}\nenabled: #{enabled}\ntarget:\n  mastodon_account: #{account}\n")
end
write_source(root, 'adent_twitter', 'adent')
write_source(root, 'dva_twitter', 'dvojity')
write_source(root, 'dva_rss', 'dvojity')
File.write(File.join(root, 'mastodon_accounts.yml'), "trojity:\n  token: x\n")
profile = lambda do |id, on, enabled: true|
  write_source(root, id, 'trojity', enabled: enabled)
  File.write(File.join(root, 'sources', "#{id}.yml"), "platform: rss\nprofile_sync:\n  enabled: #{on}\n", mode: 'a')
end
%w[tri_instagram tri_rss tri_twitter tri_youtube].each { |id| profile.(id, false) }

config = { health_log_dir: dir('prikazy'), database: { schema: 'zpravobot_test' }, command_listener: { action_accounts: [ADMIN], response_visibility: 'direct' } }
manager = SourceManager.new(config_dir: root, db_schema: 'zpravobot_test')
database = true
manager.define_singleton_method(:with_db) { |&_block| database }
manager.define_singleton_method(:db_available?) { true }
actions = Monitoring::SourceActions.new(config, config_dir: root, manager: manager)
offers = Monitoring::Proposals.new(config[:health_log_dir])
run = ->(command, args = '', account: ADMIN, **opts) { quietly { Monitoring::CommandHandlers.new(config, actions: actions, proposals: offers).dispatch(command, args, account: account, **opts) } }
yaml = ->(id) { File.read(File.join(root, 'sources', "#{id}.yml")) }

check('cizí účet ani údržbot sám nic nezmění', [true, true, true]) do
  ['jiny@example.com', 'udrzbot', nil].map { |who| run.('pozastav', 'adent_twitter', account: who).include?('smí jen správce') && yaml.('adent_twitter').include?('enabled: true') }
end
check('nanečisto se nic nezmění', true) { run.('pozastav', 'adent_twitter', dry_run: true).start_with?('[nanečisto]') && yaml.('adent_twitter').include?('enabled: true') }
check('pozastav podle jména bota, s důvodem', [true, true, true]) do
  reply = run.('pozastav', "@ adent zamčený\nenabled: true \\1 účet")
  [reply.include?('adent_twitter pozastaven'), yaml.('adent_twitter').include?('enabled: false'), yaml.('adent_twitter').include?('# paused_reason: zamčený enabled: true 1 účet')]
end
check('podruhé jen řekne, že už stojí', 'adent_twitter už je pozastavený.') { run.('pozastav', 'adent_twitter') }
check('pozastavený zdroj nejde spustit', true) { run.('spusť', 'adent').include?('nejdřív: obnov adent_twitter') }
check('obnov se na nic neptá a zapne ho', [true, true]) { [run.('obnov', 'adent').include?('obnoven'), yaml.('adent_twitter').include?('enabled: true')] }
check('obnov bez databáze nic nezapne a řekne to', [true, true]) do
  run.('pozastav', 'adent')
  database = nil
  reply = run.('obnov', 'adent')
  database = true
  [reply.include?('nepodařilo obnovit'), yaml.('adent_twitter').include?('enabled: false')].tap { run.('obnov', 'adent') }
end
check('bot s víc zdroji: nic se neudělá, vypíší se', [true, true]) do
  [run.('pozastav', 'dvojity').include?('pozastav dva_rss'), %w[dva_rss dva_twitter].all? { |id| yaml.(id).include?('enabled: true') }]
end
synced = []
actions.define_singleton_method(:run_sync) { |id| synced << id; ["Synced:  1\n", 0] }
check('sync bota s víc zdroji vezme ten, ze kterého se bere profil', [true, ['tri_instagram']]) do
  profile.('tri_instagram', true)
  profile.('tri_rss', false)
  profile.('tri_twitter', true, enabled: false)
  [run.('sync', '@ trojity@zpravobot.news').include?('Profil tri_instagram je zkontrolovaný'), synced]
end
check('sync: když se profil bere z víc zdrojů, vypíše jen ty', [true, false, 1]) do
  profile.('tri_youtube', true)
  reply = run.('sync', 'trojity')
  [reply.include?("sync tri_instagram\n  sync tri_youtube"), reply.include?('tri_rss'), synced.size]
end
check('sync: bot, který profil nepřebírá', [true, 1]) do
  %w[tri_instagram tri_youtube].each { |id| profile.(id, false) }
  [run.('sync', 'trojity').include?('nemá zdroj, ze kterého by se bral profil'), synced.size]
end
check('cesta místo zdroje neprojde', true) { run.('pozastav', '../sources/adent_twitter').include?('neznám') }
check('zásahy jsou zapsané i s autorem', [%w[pause resume pause resume resume sync], [ADMIN]]) do
  log = File.readlines(File.join(config[:health_log_dir], 'actions.jsonl')).map { |l| JSON.parse(l) }
  [log.map { |l| l['action'] }, log.map { |l| l['by'] }.uniq]
end

give = ->(source, message = '700', valid_for: 3600) { offers.offer([{ key: source, action: 'pause', source_id: source, reason: 'vlna', valid_for: valid_for, quiet_for: 3600 }]) { message } }
check('holé ano pod prošlým návrhem nepotvrdí jiný', [true, true, true]) do
  give.('dva_rss', '600', valid_for: -1)
  give.('adent_twitter')
  ['600', nil].map { |to| run.('ano', reply_to: to).include?('Čekají na odpověď') } << yaml.('adent_twitter').include?('enabled: true')
end
check('holé ano pod svým návrhem ho provede', [true, true]) { [run.('ano', reply_to: '700').include?('pozastaven'), yaml.('adent_twitter').include?('enabled: false')] }
check('holé ano pod zprávou se dvěma návrhy nic neprovede', [true, 2]) do
  offers.offer(%w[ct_rss dva_twitter].map { |id| { key: "2#{id}", action: 'pause', source_id: id.sub('ct_', 'dva_'), reason: 'vlna', valid_for: 3600, quiet_for: 3600 } }) { '800' }
  [run.('ano', reply_to: '800').include?('Čekají na odpověď'), offers.open.size]
end
check('ne zdroj nechá běžet', [true, true]) { [run.('ne', '3').include?('dva_rss nechávám běžet'), yaml.('dva_rss').include?('enabled: true')] }
check('neplatné číslo nic neprovede', 'Návrh 99 už neplatí.') { run.('ano', '99') }

# =============================================================================
section('Příkaz ze zprávy')
# =============================================================================
listener = Monitoring::CommandListener.new(config.merge(mastodon_instance: 'http://m.test', alert_bot_token: 'x'))
html = '<p><span class="h-card"><a href="https://m.test/@udrzbot" class="u-url mention">@<span>udrzbot</span></a></span> Proč ' \
       '<a href="https://x.com/ucet/status/123?s=20&amp;t=a" rel="nofollow"><span class="invisible">https://</span><span>x.com/ucet/sta</span><span class="invisible">tus/123</span></a></p>'
check('odkaz se bere celý, zmínka ne', ['https://x.com/ucet/status/123?s=20&t=a']) { listener.send(:extract_links, html) }
check('interpunkce za příkazem nevadí', { command: 'ano', args: '3' }) { listener.send(:parse_command, '<p>@udrzbot Ano, 3</p>') }

# =============================================================================
section('Proč příspěvek nevyšel')
# =============================================================================
check('podle čeho se hledá', %w[123 PQeLfgWk4QU]) do
  [Monitoring::PostLookup.post_keys('https://x.com/u/status/123?s=20').first, Monitoring::PostLookup.post_keys('https://www.youtube.com/watch?v=PQeLfgWk4QU').first]
end
lookup = lambda do |tables, url = 'https://x.com/adent/status/123'|
  conn = FakeConn.new { |sql, _| tables.find { |name, _| sql.include?("FROM #{name}") }&.last || [] }
  Monitoring::PostLookup.new({ mastodon_instance: 'https://m.test' }, actions, conn: conn).explain(url)
end
check('vyšel: odkaz na post', true) do
  lookup.({ 'published_posts' => [{ 'source_id' => 'adent_twitter', 'mastodon_status_id' => '9', 'published_at' => '2026-12-22 20:00:00+00' }] }).include?('https://m.test/@adent/9')
end
check('zastavil ho filtr', true) do
  lookup.({ 'activity_log' => [{ 'source_id' => 'adent_twitter', 'action' => 'skip', 'reason' => 'banned_phrase' }], 'twitter_seen_tweets' => [{ 'source_id' => 'adent_twitter' }] })
        .include?('adent_twitter: nevyšel, filtr: obsahuje zakázané slovo')
end
check('neviděný: stav zdroje podle účtu v odkazu', true) do
  lookup.({ 'source_state' => [{ 'source_id' => 'adent_twitter', 'disabled_at' => '2026-12-08' }] }).include?('adent_twitter: pozastavený')
end
check('neznámý účet', true) { lookup.({}, 'https://x.com/nikdo/status/5').include?('Účet @nikdo') }

puts "\n#{'=' * 60}\nResults: #{$passed} passed, #{$failed} failed\n#{'=' * 60}"
exit($failed.zero? ? 0 : 1)
