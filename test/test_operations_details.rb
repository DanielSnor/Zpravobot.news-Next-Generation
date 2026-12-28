#!/usr/bin/env ruby
# frozen_string_literal: true

# Menší chyby provozních částí z prohlídky 22. 12. 2026 (třetí dávka): synchronizace
# profilů, správa zdrojů, webhook, broadcast, dohled, reporty a katalog.
# Bez DB; síť jen na vlastní port 127.0.0.1. Run: ruby test/test_operations_details.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'open3'
require 'openssl'
require 'rbconfig'
require 'socket'
require 'stringio'
require 'time'
require 'tmpdir'
require 'yaml'

unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require_relative '../lib/logging'
require_relative '../lib/broadcast/broadcaster'
require_relative '../lib/catalog/posts_collector'
require_relative '../lib/catalog/renderer'
require_relative '../lib/health/check_result'
require_relative '../lib/health/health_config'
require_relative '../lib/health/health_monitor'
require_relative '../lib/health/checks/runner_health_check'
require_relative '../lib/monitoring/command_listener'
require_relative '../lib/publishers/mastodon_publisher'
require_relative '../lib/reporting/source_reporter'
require_relative '../lib/source_wizard/source_manager'
require_relative '../lib/source_wizard/source_generator'
require_relative '../lib/syncers/facebook_profile_syncer'
require_relative '../lib/syncers/instagram_profile_syncer'
require_relative '../lib/trending/trending_checker'
require_relative '../lib/webhook/http_server'

TMP = Dir.mktmpdir('zbnw_ops_')
at_exit { FileUtils.rm_rf(TMP) }
Logging.setup(name: 'test', dir: File.join(TMP, 'logs'))

$passed = 0
$failed = 0

def check(name, expected)
  actual = begin
    quietly { yield }
  rescue StandardError => e
    "#{e.class}: #{e.message[0, 160]}"
  end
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
  old = [$stdout, $stderr]
  $stdout = StringIO.new
  $stderr = StringIO.new
  yield
ensure
  $stdout, $stderr = old
end

def dir(name) = File.join(TMP, name).tap { |d| FileUtils.mkdir_p(d) }

# =============================================================================
section('Synchronizace profilů')
# =============================================================================
def syncer(platform)
  klass = { fb: Syncers::FacebookProfileSyncer, ig: Syncers::InstagramProfileSyncer }.fetch(platform)
  klass.allocate.tap do |s|
    s.instance_variable_set(:@instagram_handle, 'zb')
    s.define_singleton_method(:expand_short_urls) { |t| t }
    s.define_singleton_method(:apply_mentions) { |t| t }
    s.define_singleton_method(:instagram_handle) { 'zb' }
  end
end

check('Facebook: čeština a emoji v popisu', "Příliš 😀\nkůň") { syncer(:fb).send(:unescape_json_string, 'P\u0159\u00edli\u0161 \ud83d\ude00\nk\u016f\u0148') }
check('Instagram: čeština v popisu', 'Příliš') { syncer(:ig).send(:parse_instagram_profile, '{"biography":"P\u0159\u00edli\u0161"}')[:description] }

long_bio = "#{'slovo ' * 90}https://example.com/#{'x' * 60}"
check('dlouhý popis se vejde do 500 znaků', true) { syncer(:fb).send(:format_bio_text, long_bio).then { |t| t.length <= 500 && t.end_with?('slovo…') } }
check('popis s dlouhými adresami se nekrátí zbytečně', true) do
  text = "#{'a' * 400} https://example.com/#{'x' * 200}"
  syncer(:fb).send(:format_bio_text, text) == text
end

# Celý sync!: co dorazí na Mastodon
def synced(profile)
  sent = nil
  s = syncer(:fb)
  s.define_singleton_method(:log_sync_details) { |_f| nil }
  s.define_singleton_method(:fetch_platform_profile) { { handle: 'zb' }.merge(profile) }
  images = Object.new
  images.define_singleton_method(:download_image_cached) { |url, *_a, **_o| { data: url, content_type: 'image/png' } }
  images.define_singleton_method(:unchanged_since_upload?) { |*| false }
  images.define_singleton_method(:mark_uploaded) { |*| nil }
  updater = Object.new
  updater.define_singleton_method(:respond_to_missing?) { |*| true }
  updater.define_singleton_method(:method_missing) { |_name, *args, **opts| (sent ||= []) << [args, opts].flatten; { success: true } }
  s.instance_variable_set(:@image_cache, images)
  s.instance_variable_set(:@profile_updater, updater)
  s.sync!(sync_fields: false, sync_banner: false)
  sent.to_s
rescue StandardError => e
  "#{sent} #{e.class}: #{e.message}"
end
check('běžný profil se zapíše', [true, true]) { synced(description: 'Naše noviny', avatar_url: 'https://cdn.test/a.png').then { |r| [r.include?('Naše noviny'), r.include?('a.png')] } }
check('text a obrázek přihlašovací stránky ne', [false, false]) do
  synced(description: 'Log into Facebook to start sharing', avatar_url: 'https://static.xx.fbcdn.net/rsrc.php/v3/logo.png').then { |r| [r.include?('Log into'), r.include?('rsrc')] }
end

# =============================================================================
section('Správa zdrojů')
# =============================================================================
RETIRE_YAML = "id: ct24_twitter\nplatform: twitter\nenabled: true\ntarget:\n  mastodon_account: \"ct24\" # hlavní\n"

def manager(name, files, conn: nil)
  config = dir("#{name}/config")
  FileUtils.mkdir_p([File.join(config, 'sources'), File.join(TMP, name, 'tmp')])
  files.each { |file, text| File.write(File.join(config, file), text) }
  m = SourceManager.new(config_dir: config, db_schema: 'zpravobot_test')
  m.define_singleton_method(:ask_yes_no) { |*_a, **_o| true }
  m.define_singleton_method(:get_db_connection) { conn }
  [m, config]
end

class RetireConnection
  attr_reader :sql
  def initialize(broken: false) = (@broken, @sql = broken, [])
  def exec(sql) = @sql << sql
  def close = @sql << 'close'
  def exec_params(sql, _params)
    raise PG::Error, 'spadlo' if @broken && sql.include?('source_state')

    @sql << sql
  end
end

Object.send(:remove_const, :PG_AVAILABLE) if defined?(PG_AVAILABLE)
PG_AVAILABLE = true
check('retire: chyba databáze nic nezmění', [false, true, false]) do
  conn = RetireConnection.new(broken: true)
  m, config = manager('retire_err', { 'sources/ct24_twitter.yml' => RETIRE_YAML }, conn: conn)
  [m.retire('ct24_twitter'), File.exist?(File.join(config, 'sources/ct24_twitter.yml')), conn.sql.include?('COMMIT')]
end
check('retire: bez připojení se zdroj nepřesune', [false, true]) do
  m, config = manager('retire_off', { 'sources/ct24_twitter.yml' => RETIRE_YAML })
  [m.retire('ct24_twitter'), File.exist?(File.join(config, 'sources/ct24_twitter.yml'))]
end
check('retire: vše v jedné transakci, pak přesun', [true, %w[BEGIN COMMIT], true]) do
  conn = RetireConnection.new
  m, config = manager('retire_ok', { 'sources/ct24_twitter.yml' => RETIRE_YAML }, conn: conn)
  [m.retire('ct24_twitter'), conn.sql.grep(/\A(BEGIN|COMMIT)/), File.exist?(File.join(config, 'sources/retired/ct24_twitter.yml'))]
end

check('druhý zdroj účtu se najde i s uvozovkami a komentářem', ['ct24_rss']) do
  m, = manager('others', { 'sources/ct24_twitter.yml' => RETIRE_YAML, 'sources/ct24_rss.yml' => RETIRE_YAML.sub('ct24_twitter', 'ct24_rss') })
  m.send(:other_sources_for_account, 'ct24', 'ct24_twitter')
end

resume = lambda do |name, yaml|
  m, config = manager(name, { 'sources/a.yml' => yaml })
  path = File.join(config, 'sources/a.yml')
  [m.send(:edit_yaml_resume, path), YAML.safe_load(File.read(path), permitted_classes: [Date, Time])['enabled']]
end
check('resume: komentář za enabled nevadí', [true, true]) { resume.call('resume1', "id: a\nenabled: false # zatím\nod: 2026-12-01\n") }
check('resume: co neumí zapnout, to ohlásí', [false, false]) { resume.call('resume2', "id: a\n\"enabled\": false\n") }

check('průvodce i resume předají runneru začátek', [['ct24_twitter', '2026-12-22T20:00:00Z']] * 2) do
  start = Time.utc(2026, 12, 22, 20)
  logged = []
  conn = Object.new
  conn.define_singleton_method(:exec) { |_sql| nil }
  conn.define_singleton_method(:close) { nil }
  conn.define_singleton_method(:exec_params) { |sql, params| logged << [params[0], JSON.parse(params[1])['start_from']] if sql.include?('activity_log') }
  m, = manager('resume_start', { 'sources/ct24_twitter.yml' => RETIRE_YAML.sub('true', 'false') }, conn: conn)
  m.define_singleton_method(:ask_init_time) { start }
  m.resume('ct24_twitter')
  g = SourceGenerator.allocate
  g.instance_variable_set(:@db_schema, 'zpravobot_test')
  g.define_singleton_method(:get_db_connection) { conn }
  g.send(:init_source_state, 'ct24_twitter', start)
  logged
end

check('resume: dokud není začátek v databázi, zdroj zůstane vypnutý', [false, true, [true]]) do
  states = []
  path = nil
  conn = Object.new
  conn.define_singleton_method(:exec) { |_sql| nil }
  conn.define_singleton_method(:close) { nil }
  conn.define_singleton_method(:exec_params) { |*_args| states << File.read(path).include?('enabled: false'); raise PG::Error, 'spadlo' }
  m, config = manager('resume_db', { 'sources/ct24_twitter.yml' => RETIRE_YAML.sub('true', 'false') }, conn: conn)
  path = File.join(config, 'sources/ct24_twitter.yml')
  m.define_singleton_method(:ask_init_time) { Time.now }
  [m.resume('ct24_twitter'), File.read(path).include?('enabled: false'), states]
end

accounts = lambda do |name, yaml|
  m, config = manager(name, { 'mastodon_accounts.yml' => yaml })
  m.send(:remove_from_mastodon_accounts, 'ct24')
  File.read(File.join(config, 'mastodon_accounts.yml'))
end
check('účet na konci souboru bez nového řádku', { 'a' => { 'token' => 'x' } }) { YAML.safe_load(accounts.call('acc1', "a:\n  token: x\n\nct24: # ČT\n  token: y\n  aggregator: false")) }
odd = "ct24:\n  token: y\n\n  aggregator: false\na:\n  token: x\n"
check('co nejde odebrat bezpečně, zůstane celé', odd) { accounts.call('acc2', odd) }

check('kategorie s dvojtečkou projde z průvodce do reportu', ['film: recenze', 'kultura']) do
  g = SourceGenerator.allocate
  g.instance_variable_set(:@new_mastodon_account, { id: 'zb', token: 't', instance: SourceGenerator::DEFAULT_INSTANCE, aggregator: false, categories: ['film: recenze', 'kultura'] })
  path = File.join(TMP, 'accounts.yml')
  File.write(path, g.send(:generate_mastodon_account_yaml))
  from_yaml = YAML.safe_load(File.read(path))['zb']['categories']
  from_report = Reporting::SourceReporter.new(accounts_file: path, snapshot_path: '/dev/null', publisher: nil).load_accounts['zb'][:categories]
  from_yaml == from_report ? from_yaml : [from_yaml, from_report]
end

# =============================================================================
section('Webhook')
# =============================================================================
Webhook::HttpServer.send(:remove_const, :REQUEST_TIMEOUT)
Webhook::HttpServer.const_set(:REQUEST_TIMEOUT, 1)
queue = dir('queue')
port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
server = Webhook::HttpServer.new(port: port, bind: '127.0.0.1', broadcast_queue_dir: queue, broadcast_secret: 'tajne')
server.define_singleton_method(:setup_signal_handlers) { nil }
server.define_singleton_method(:log) { |*_a, **_o| nil }
Thread.new { server.start }
50.times { TCPSocket.open('127.0.0.1', port, &:close) && break rescue sleep(0.05) }

body = JSON.generate(event: 'status.created', object: { id: '123', account: { username: 'tlambot' }, content: 'Ahoj' })
request = "POST /api/mastodon/broadcast HTTP/1.1\r\nHost: x\r\nContent-Length: #{body.bytesize}\r\n" \
          "X-Hub-Signature: sha256=#{OpenSSL::HMAC.hexdigest('SHA256', 'tajne', body)}\r\n\r\n#{body}"
ask = lambda do |text|
  TCPSocket.open('127.0.0.1', port) do |s|
    s.write(text)
    s.wait_readable(4) ? s.read.to_s[/\{.*\}/m].to_s : 'bez odpovědi'
  end
end
check('klient, který nic nepošle, server nezablokuje', true) do
  silent = TCPSocket.new('127.0.0.1', port)
  sleep 0.1
  answer = ask.call("GET /health HTTP/1.1\r\n\r\n")
  silent.close
  answer != 'bez odpovědi'
end
check('první doručení se zařadí', 'queued') { JSON.parse(ask.call(request))['status'] }
check('opakované doručení už ne', ['already queued', 1]) { [JSON.parse(ask.call(request))['reason'], Dir.glob("#{queue}/pending/*.json").size] }
check('ani po odeslání', 'already queued') do
  FileUtils.mkdir_p("#{queue}/processed")
  FileUtils.mv(Dir.glob("#{queue}/pending/*.json"), "#{queue}/processed")
  JSON.parse(ask.call(request))['reason']
end

# =============================================================================
section('Broadcast a publikace')
# =============================================================================
class BroadcastPublisher
  class << self
    attr_accessor :published
  end
  self.published = []
  def initialize(instance_url:, access_token:) = @token = access_token
  def detect_content_type_from_path(*) = 'image/png'
  def upload_media(*, **) = @token == 'vadny' ? raise('Token revoked') : 'm1'
  def publish(_text, media_ids: [], **) = (self.class.published << [@token, media_ids]) && { 'id' => '1' }
end
check('účet s chybou média nezastaví ostatní', [[['b', ['m1']]], 1, 1, 'Token revoked']) do
  original = Publishers.send(:remove_const, :MastodonPublisher)
  Publishers.const_set(:MastodonPublisher, BroadcastPublisher)
  image = File.join(TMP, 'a.png').tap { |f| File.write(f, 'x') }
  b = Broadcast::Broadcaster.allocate
  b.instance_variable_set(:@options, {})
  b.instance_variable_set(:@config, { throttle: { delay_seconds: 0 } })
  b.instance_variable_set(:@config_loader, Struct.new(:config_dir).new(dir('bc/config')))
  b.instance_variable_set(:@results, results = { success: 0, failed: 0, skipped: 0, errors: [] })
  begin
    b.send(:broadcast!, message: 'Ahoj', accounts: { 'a' => { instance: 'http://m', token: 'vadny' }, 'b' => { instance: 'http://m', token: 'b' } },
                        visibility: 'public', media_path: image, alt_text: nil)
  ensure
    Publishers.send(:remove_const, :MastodonPublisher)
    Publishers.const_set(:MastodonPublisher, original)
  end
  [BroadcastPublisher.published, results[:success], results[:failed], results[:errors].first[:error]]
end
check('--test u broadcastu není: tvářil se jako zkouška a posílal naostro', false) { File.read(File.expand_path('../bin/broadcast.rb', __dir__)).include?("'--test'") }

check('trvalá chyba serveru se vrátí jako odpověď', '503') do
  HttpClient.define_singleton_method(:execute) { |*_a, **_o| Struct.new(:code, :body).new('503', '') }
  p = Publishers::MastodonPublisher.new(instance_url: 'http://m.test', access_token: 'x')
  p.define_singleton_method(:sleep) { |*| nil }
  p.send(:execute_with_retry, URI('http://m.test/'), nil)&.code
end

# =============================================================================
section('Příkazy pro údržbota')
# =============================================================================
listener_dir = dir('listener')
listener = Monitoring::CommandListener.new(mastodon_instance: 'http://m.test', alert_bot_token: 'x', health_log_dir: listener_dir,
                                          command_listener: { response_visibility: 'direct' })
sent = []
bot = Object.new.tap { |b| b.define_singleton_method(:publish) { |text, **_o| sent << text; { 'id' => sent.size.to_s } } }
check('dlouhá odpověď: zmínka v každém dílu, délka v limitu', [true, true, true]) do
  listener.send(:send_reply, bot, { 'status' => { 'id' => '1' } }, 'admin@example.com', 'slovo ' * 900)
  [sent.size > 1, sent.all? { |t| t.start_with?('@admin@example.com ') }, sent.all? { |t| t.length <= 2400 }]
end
check('posun kurzoru nesmaže ostatní stav', %w[jiny 5]) do
  File.write(File.join(listener_dir, 'command_listener_state.json'), JSON.generate('last_notification_id' => nil, 'last_poll_id' => 'jiny'))
  listener.define_singleton_method(:fetch_mentions) { |_id| [{ 'id' => '5' }] }
  listener.run
  JSON.parse(File.read(File.join(listener_dir, 'command_listener_state.json'))).values_at('last_poll_id', 'last_notification_id')
end

# =============================================================================
section('Dohled')
# =============================================================================
class RunnerConfig
  def initialize(log_dir) = @log_dir = log_dir
  def [](key) = key == :log_dir ? @log_dir : nil
  def threshold(name) = { runner_stale_minutes: 30, runner_critical_minutes: 60, runner_consecutive_crashes: 3 }[name.to_sym]
end
runner_level = lambda do |name, today, yesterday|
  logs = dir(name)
  { Time.now => today, Time.now - 86_400 => yesterday }.each do |day, lines|
    File.write(File.join(logs, "runner_#{day.strftime('%Y%m%d')}.log"), "#{lines.join("\n")}\n") if lines
  end
  HealthChecks::RunnerHealthCheck.new(RunnerConfig.new(logs)).run.level
end
stamp = ->(time) { "[#{time.strftime('%Y-%m-%d %H:%M:%S')}]" }
old_run = ["#{stamp.call(Time.now - 90_000)} INFO: Run complete. Published: 1, Skipped: 1, Failed: 0"]
check('po půlnoci bez úspěšného běhu: počítá se od včerejška', :critical) { runner_level.call('rh1', ["#{stamp.call(Time.now - 60)} === Starting ZBNW runner (non_twitter) ==="], old_run) }
check('runner dnes vůbec nenaběhl', :critical) { runner_level.call('rh2', nil, old_run) }

# Skutečný bin/health_monitor.rb s jednou kontrolou a falešným odesláním
stubs = dir('stubs')
FileUtils.mkdir_p(File.join(stubs, 'bundler'))
File.write(File.join(stubs, 'bundler/setup.rb'), '')
File.write(File.join(stubs, 'pg.rb'), "module PG; class Error < StandardError; end; class Connection; end; end\n")
File.write(File.join(stubs, 'fake_monitor.rb'), <<~'RUBY')
  $LOAD_PATH.unshift File.join(ENV['ZBNW_LIB'])
  require 'yaml'
  require 'net/http'
  require 'json'
  require 'time'
  require 'health/health_config'
  require 'health/check_result'
  require 'health/health_monitor'
  HealthConfig.prepend(Module.new { def [](key) = key == :health_log_dir ? ENV['ZBNW_STATE'] : super })
  HealthMonitor.prepend(Module.new do
    def run_all = [CheckResult.new(name: 'Zkouška', level: :critical, message: 'nejede')]
    def post_to_mastodon(*, **) = (warn('ODESLANO')) || ENV['ZBNW_SENT'] == '1'
  end)
RUBY
alerts = lambda do |state_dir, sent_ok|
  env = { 'ZBNW_LIB' => File.expand_path('../lib', __dir__), 'ZBNW_STATE' => state_dir, 'ZBNW_SENT' => sent_ok ? '1' : '0' }
  _out, err, = Open3.capture3(env, RbConfig.ruby, '-I', stubs, '-r', 'fake_monitor', File.expand_path('../bin/health_monitor.rb', __dir__), '--alert', '-c', '/neexistuje.yml')
  err.scan('ODESLANO').size
end
check('neodeslané upozornění se pošle znovu, odeslané ne', [1, 1, 0]) { d = dir('alerts'); [alerts.call(d, false), alerts.call(d, true), alerts.call(d, true)] }

# Skutečný bin/run_zbnw.rb v kopii, kde zámek drží jiný běh
run_locks = %w[run_zbnw.lock run_zbnw_twitter.lock]
run_locks.each do |held| # každý zámek má svou kopii, aby šlo zkoušet oba najednou
  root = dir("run-#{held}")
  FileUtils.mkdir_p(%w[bin tmp config/sources].map { |d| File.join(root, d) })
  FileUtils.cp(File.expand_path('../bin/run_zbnw.rb', __dir__), File.join(root, 'bin'))
  FileUtils.ln_s(File.expand_path('../lib', __dir__), File.join(root, 'lib'))
  { 'a_twitter' => 'twitter', 'b_rss' => 'rss' }.each { |id, platform| File.write(File.join(root, "config/sources/#{id}.yml"), "id: #{id}\nplatform: #{platform}\n") }
end
second_run = lambda do |held, *args|
  root = File.join(TMP, "run-#{held}")
  File.open(File.join(root, 'tmp', held), File::RDWR | File::CREAT) do |lock|
    lock.flock(File::LOCK_EX)
    out, = Open3.capture2e({ 'RUBYLIB' => $LOAD_PATH.join(':') }, RbConfig.ruby, '-I', dir('stubs'), File.join(root, 'bin/run_zbnw.rb'), *args, '--dry-run',
                           '--schema', 'zpravobot_test', '--config', 'config', chdir: root)
    out.include?('already running') ? :skonci : :bezi
  end
end
{
  %w[--exclude-platform twitter] => %i[skonci bezi], %w[--platform twitter] => %i[bezi skonci], %w[--platform rss] => %i[skonci bezi],
  %w[--source a_twitter] => %i[bezi skonci], %w[--source b_rss] => %i[skonci bezi],
  %w[--source neznamy] => %i[skonci skonci], %w[--priority high] => %i[skonci skonci],
  %w[--exclude-platform rss] => %i[skonci skonci], [] => %i[skonci skonci]
}.each do |args, expected|
  check("dva běhy naráz, druhý #{args.empty? ? 'bez omezení' : args.join(' ')}", expected) do
    run_locks.map { |held| Thread.new { second_run.call(held, *args) } }.map(&:value)
  end
end

queue_check = lambda do |name, files|
  queue = dir(name)
  files.each do |path, minutes|
    FileUtils.mkdir_p(File.join(queue, File.dirname(path)))
    File.write(File.join(queue, path), '{}')
    File.utime(Time.now, Time.now - (minutes * 60), File.join(queue, path))
  end
  config = HealthConfig.new
  config.define_singleton_method(:[]) { |key| key == :broadcast_queue_dir ? queue : super(key) }
  result = HealthChecks::BroadcastQueueCheck.new(config).run
  [result.level, result.message]
end
check('fronta broadcastů je prázdná, staré jsou jen hotové', [:ok, 'Prázdná']) { queue_check.call('bq1', 'processed/a.json' => 9000, 'failed/b.json' => 9000) }
check('broadcast čeká chvíli', [:ok, '1 čeká, nejdéle 10 min']) { queue_check.call('bq2', 'pending/a.json' => 10) }
check('broadcast nikdo nezpracoval', [:warning, 'Fronta stojí: 2 čeká, nejdéle 180 min']) { queue_check.call('bq3', 'pending/a.json' => 180, 'pending/b.json' => 5) }
check('broadcast uvázl uprostřed', [:warning, 'Fronta stojí: 1 čeká, nejdéle 90 min']) { queue_check.call('bq4', 'processing/a.json' => 90) }
check('údržbot frontu broadcastů hlídá', true) { HealthMonitor.new(HealthConfig.new).instance_variable_get(:@checks).any?(HealthChecks::BroadcastQueueCheck) }

%w[log_report instance_status].each do |tool|
  check("#{tool} zná i běh jedné platformy", true) { File.read(File.expand_path("../bin/#{tool}.rb", __dir__)).include?('(?:Run|Platform) complete') }
end

# =============================================================================
section('Trendy a přehled zdrojů')
# =============================================================================
def trending(name, dry_run: false, &post)
  path = File.join(dir(name), 'state.json')
  File.write(path, JSON.generate('announced_ids' => []))
  c = Trending::TrendingChecker.new(instance_url: 'http://m.test', access_token: 'x', state_path: path, dry_run: dry_run)
  c.define_singleton_method(:fetch_trends) { %w[1 2].map { |id| { 'id' => id, 'url' => "http://m.test/#{id}", 'account' => { 'acct' => 'a' } } } }
  c.define_singleton_method(:sleep) { |*| nil }
  c.define_singleton_method(:post_quote, &post) if post
  begin
    c.run
  rescue RuntimeError
    nil
  end
  JSON.parse(File.read(path))['announced_ids']
end
check('zkušební běh trendů nic neoznačí', []) { trending('t1', dry_run: true) }
check('chyba u druhého trendu nezapomene první', ['1']) { trending('t2') { |t| t['id'] == '1' || raise('výpadek') } }

check('přehled zdrojů: když selže druhé vlákno, první se neopakuje', %w[novy stary zruseny]) do
  path = File.join(TMP, 'accounts2.yml')
  snap = File.join(TMP, 'snapshot.yml')
  File.write(path, "stary:\n  aggregator: false\nnovy:\n  aggregator: false\n")
  File.write(snap, YAML.dump('accounts' => %w[stary zruseny]))
  r = Reporting::SourceReporter.new(accounts_file: path, snapshot_path: snap, publisher: nil)
  threads = 0
  r.define_singleton_method(:publish_thread) { |_posts| raise 'výpadek' if (threads += 1) == 2 }
  begin
    r.run
  rescue RuntimeError
    nil
  end
  YAML.safe_load(File.read(snap), permitted_classes: [Symbol])['accounts'].sort
end

# =============================================================================
section('Katalog')
# =============================================================================
check('stránka účtu, který v katalogu není, zmizí', ['zb.html']) do
  out = dir('catalog')
  FileUtils.mkdir_p(File.join(out, 'zdroj'))
  File.write(File.join(out, 'zdroj/zruseny.html'), 'x')
  r = Catalog::Renderer.allocate
  r.define_singleton_method(:render_account_stub) { |*| 'x' }
  r.send(:write_account_stubs, [{ id: 'zb' }], out, 'http://k.test')
  Dir.children(File.join(out, 'zdroj'))
end
Dir.mktmpdir do |out|
  written = quietly { Catalog::Renderer.new.render([], output_dir: out, site_url: 'http://k.test') }.map { |path| File.basename(path) }
  head = File.read(File.join(out, 'index.html'), encoding: 'UTF-8')[%r{<head>.*</head>}m]
  check('katalog: v hlavičce není viditelný text, jen <link rel="me">', [nil, 'https://zpravobot.news/@zpravobot']) { [head[/<a\b[^>]*>/], head[/<link rel="me" href="([^"]+)"/, 1]] }
  upload = File.read(File.expand_path('../bin/build_catalog.rb', __dir__), encoding: 'UTF-8')[/UPLOAD_FILES = %w\[(.*?)\]/m, 1].split
  check('katalog: ikona se vyrobí i nahraje', ['favicon.png', true, true]) { [head[/<link rel="icon"[^>]*href="([^"]+)"/, 1], written.include?('favicon.png'), upload.include?('favicon.png')] }
end
html = ->(text) { Catalog::PostsCollector.allocate.send(:build_content_html, text) }
check('tečka a závorka za adresou nejsou její součástí', ['http://a.cz/x', '</a>).']) { h = html.call('Více (http://a.cz/x).'); [h[/href="([^"]+)"/, 1], h[%r{</a>[^<]*}]] }
check('závorka uvnitř adresy zůstane', 'http://a.cz/x_(y)') { html.call('http://a.cz/x_(y)')[/href="([^"]+)"/, 1] }

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
