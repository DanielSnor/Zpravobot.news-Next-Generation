#!/usr/bin/env ruby
# frozen_string_literal: true

# IFTTT removal: Twitter runs via Nitter polling, IFTTT code is gone.
#   - Údržbot does not watch IFTTT (activity, queue, processing sub-check, log file)
#   - webhook server serves only the tlambot broadcast: no IFTTT route, queue or token
#   - the server starts without IFTTT_AUTH_TOKEN
#   - the runner processes every Twitter source (no nitter_polling.sources gate)
# Run: ruby test/test_ifttt_shutdown.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'tmpdir'
require 'stringio'
require 'json'
require 'open3'
require 'rbconfig'

# Stub 'pg' gem — DB is not used here
unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require_relative '../lib/health/health_config'
require_relative '../lib/health/health_monitor'
require_relative '../lib/health/checks/log_analysis_check'
require_relative '../lib/monitoring/command_handlers'
require_relative '../lib/webhook/http_server'
require_relative '../lib/config/config_loader'
require_relative '../lib/orchestrator'

ROOT = File.expand_path('..', __dir__)

puts '=' * 60
puts 'IFTTT removal Tests'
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

config = HealthConfig.new

# =============================================================================
section('HealthMonitor — no IFTTT checks')
# =============================================================================

check_names = HealthMonitor.new(config).instance_variable_get(:@checks).map { |c| c.class.name }
test('no IFTTT activity check', false, check_names.any? { |n| n.include?('Ifttt') })
test('no IFTTT queue check', false, check_names.include?('HealthChecks::QueueCheck'))
test('WebhookCheck still runs (server serves broadcast)', true, check_names.include?('HealthChecks::WebhookCheck'))
test('ProcessingCheck still runs', true, check_names.include?('HealthChecks::ProcessingCheck'))
test('IFTTT check files are gone', [false, false],
     [File.exist?(File.join(ROOT, 'lib/health/checks/ifttt_activity_check.rb')),
      File.exist?(File.join(ROOT, 'lib/health/checks/queue_check.rb'))])

test('HealthConfig has no IFTTT queue dir', nil, config[:queue_dir])
test('HealthConfig has no IFTTT webhook threshold', nil, config.threshold('ifttt_no_webhook_minutes'))

Dir.mktmpdir('ifttt_logs') do |dir|
  cfg = HealthConfig.new
  cfg.instance_variable_get(:@config)[:log_dir] = dir
  stamp = Time.now.strftime('%Y-%m-%d %H:%M:%S')
  # 60 errors in the last hour would be critical if the old IFTTT log were still read
  File.write(File.join(dir, 'ifttt_processor.log'), "[#{stamp}] ERROR: stale IFTTT error\n" * 60)
  result = HealthChecks::LogAnalysisCheck.new(cfg).run
  test('old ifttt_processor.log is not read by LogAnalysisCheck', :ok, result.level)
end

# =============================================================================
section('ProcessingCheck — no IFTTT Activity sub-check')
# =============================================================================

ok = ->(name) { CheckResult.new(name: name, level: :ok, message: 'ok') }
processing = HealthChecks::ProcessingCheck.new(config)
processing.define_singleton_method(:connect_db) { nil }
processing.define_singleton_method(:check_last_publish) { ok.call('Last Publish') }
processing.define_singleton_method(:check_error_sources) { ok.call('Error Sources') }
processing.define_singleton_method(:check_activity_trend) { ok.call('Activity Trend') }
processing.define_singleton_method(:check_ifttt_activity) do
  CheckResult.new(name: 'IFTTT Activity', level: :warning, message: 'Žádný IFTTT webhook')
end

result = processing.run
sub_names = Array(result.details).map { |d| d[:name] }
test('Processing is OK without IFTTT webhooks', :ok, result.level)
test('no IFTTT Activity in sub-results', false, sub_names.include?('IFTTT Activity'))
test('Last Publish still checked', true, sub_names.include?('Last Publish'))

# =============================================================================
section('CommandHandlers — no IFTTT queue alias')
# =============================================================================

aliases = Monitoring::CommandHandlers::CHECK_ALIASES
test("CHECK_ALIASES has no 'queue'", false, aliases.key?('queue'))
test('no alias points to IFTTT Queue', false, aliases.value?('IFTTT Queue'))
test("CHECK_ALIASES keeps 'webhook'", 'Webhook Server', aliases['webhook'])

# =============================================================================
section('HttpServer — broadcast only')
# =============================================================================

Dir.mktmpdir('ifttt_shutdown') do |dir|
  bc_q = File.join(dir, 'broadcast')
  server = begin
    Webhook::HttpServer.new(port: 0, bind: '127.0.0.1', broadcast_queue_dir: bc_q, broadcast_secret: 'sec')
  rescue ArgumentError => e
    e
  end
  test('server builds without IFTTT token and queue dirs', true, server.is_a?(Webhook::HttpServer))

  if server.is_a?(Webhook::HttpServer)
    server.define_singleton_method(:log) { |*_a, **_k| nil }
    test('only the broadcast queue is created', ['broadcast'], Dir.children(dir).sort)

    payload = JSON.generate('text' => 'Hello', 'username' => 'SeznamZpravy')
    headers = { 'content-length' => payload.bytesize.to_s }

    status, = server.send(:route, 'POST', '/api/ifttt/twitter', headers, StringIO.new(payload))
    test('old IFTTT path → 404 like any unknown path', 404, status)
    test('nothing queued', 0, Dir.glob(File.join(dir, '**', '*.json')).size)

    status, data, = server.send(:route, 'GET', '/health', {}, StringIO.new(''))
    test('GET /health still healthy', [200, 'healthy'], [status, data[:status]])

    status, data, = server.send(:route, 'GET', '/stats', {}, StringIO.new(''))
    test('/stats has no IFTTT environments', [200, false], [status, data.key?(:environments)])

    status, = server.send(:route, 'POST', '/api/mastodon/broadcast', {}, StringIO.new(''))
    test('broadcast route still answers itself (unsigned → 401)', 401, status)
  end
end

# =============================================================================
section('bin/webhook_server.rb — starts without IFTTT_AUTH_TOKEN')
# =============================================================================

launcher = File.join(ROOT, 'bin', 'webhook_server.rb')
test('launcher bin/webhook_server.rb exists', true, File.exist?(launcher))
test('old launcher bin/ifttt_webhook.rb is gone', false, File.exist?(File.join(ROOT, 'bin', 'ifttt_webhook.rb')))
test('cron_webhook.sh starts bin/webhook_server.rb', true,
     File.read(File.join(ROOT, 'cron_webhook.sh')).include?('bin/webhook_server.rb'))

if File.exist?(launcher)
  env = { 'IFTTT_AUTH_TOKEN' => nil, 'TLAMBOT_WEBHOOK_SECRET' => 'sec' }
  out, status = Open3.capture2e(env, RbConfig.ruby, launcher, '--help')
  test('--help works without IFTTT_AUTH_TOKEN', true, status.success?)
  test('help mentions no IFTTT route', false, out.include?('/api/ifttt'))

  _out, status = Open3.capture2e({ 'IFTTT_AUTH_TOKEN' => 'tok', 'TLAMBOT_WEBHOOK_SECRET' => nil }, RbConfig.ruby, launcher, '--help')
  test('still refuses to start without TLAMBOT_WEBHOOK_SECRET', false, status.success?)
end

# =============================================================================
section('WEBHOOK_PORT/WEBHOOK_BIND (IFTTT_PORT/IFTTT_BIND only as fallback)')
# =============================================================================

clean = { 'TLAMBOT_WEBHOOK_SECRET' => 'sec', 'WEBHOOK_PORT' => nil, 'WEBHOOK_BIND' => nil,
          'IFTTT_PORT' => nil, 'IFTTT_BIND' => nil }
port_bind = lambda do |env|
  probe = "load #{launcher.dump}; print PORT, ' ', BIND_ADDRESS"
  out, = Open3.capture2e(clean.merge(env), RbConfig.ruby, '-e', probe)
  out.strip
end

test('WEBHOOK_PORT/WEBHOOK_BIND are read', '18123 127.0.0.2',
     port_bind.call('WEBHOOK_PORT' => '18123', 'WEBHOOK_BIND' => '127.0.0.2'))
test('old IFTTT_PORT/IFTTT_BIND still work as fallback', '18124 127.0.0.3',
     port_bind.call('IFTTT_PORT' => '18124', 'IFTTT_BIND' => '127.0.0.3'))
test('new names win over old ones', '18123 127.0.0.2',
     port_bind.call('WEBHOOK_PORT' => '18123', 'WEBHOOK_BIND' => '127.0.0.2',
                    'IFTTT_PORT' => '18124', 'IFTTT_BIND' => '127.0.0.3'))
test('defaults without any variable', '8089 0.0.0.0', port_bind.call({}))

watchdog = File.read(File.join(ROOT, 'cron_webhook.sh'))
port_line = watchdog.lines.find { |l| l.start_with?('WEBHOOK_PORT=') }.to_s
watchdog_port = lambda do |env|
  out, = Open3.capture2e(clean.merge(env), 'bash', '-c', "#{port_line}\necho \"$WEBHOOK_PORT\"")
  out.strip
end
test('watchdog health check uses WEBHOOK_PORT', true, watchdog.include?('localhost:${WEBHOOK_PORT}/health'))
test('watchdog: WEBHOOK_PORT', '18123', watchdog_port.call('WEBHOOK_PORT' => '18123'))
test('watchdog: falls back to IFTTT_PORT', '18124', watchdog_port.call('IFTTT_PORT' => '18124'))
test('watchdog: default 8089', '8089', watchdog_port.call({}))

# =============================================================================
section('Runner — every Twitter source is polled (no nitter_polling gate)')
# =============================================================================

runner = Orchestrator::Runner.new(config_dir: File.join(ROOT, 'config'), schema: 'zpravobot_test')
fake_state = Object.new
fake_state.define_singleton_method(:connect) { nil }
fake_state.define_singleton_method(:disconnect) { nil }
fake_state.define_singleton_method(:cleanup_twitter_seen) { |**_k| 0 }
fake_state.define_singleton_method(:cleanup_media_fingerprints) { |**_k| 0 }
runner.instance_variable_set(:@state_manager, fake_state)

sources = [
  { id: 'a_twitter', platform: 'twitter', source: { handle: 'a' } },
  { id: 'b_twitter', platform: 'twitter', source: { handle: 'b' }, nitter_polling: { sources: [] } },
  { id: 'c_rss', platform: 'rss', source: { feed_url: 'https://example.com/feed' } }
]
fake_loader = Object.new
fake_loader.define_singleton_method(:load_sources_by_platform) { |p| sources.select { |s| s[:platform] == p } }
fake_loader.define_singleton_method(:load_all_sources) { sources }
fake_loader.define_singleton_method(:load_source) { |id| sources.find { |s| s[:id] == id } }
runner.instance_variable_set(:@config_loader, fake_loader)

processed = []
runner.define_singleton_method(:process_source) { |s| processed << s.id }
runner.define_singleton_method(:log_info) { |*_a| nil }
runner.define_singleton_method(:log_warn) { |*_a| nil }

runner.run_platform('twitter')
test('run_platform twitter polls sources with and without the old key', %w[a_twitter b_twitter], processed)

processed.clear
runner.run_source('b_twitter')
test('run_source polls a Twitter source outside the old list', %w[b_twitter], processed)

processed.clear
runner.run
test('run polls all sources', %w[a_twitter b_twitter c_rss], processed)

test('SourceConfig#nitter_polling? is gone', false,
     Config::SourceConfig.new(sources.first).respond_to?(:nitter_polling?))

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
