#!/usr/bin/env ruby
# frozen_string_literal: true

# IFTTT shutdown: Twitter runs via Nitter polling, IFTTT is retired.
#   - Údržbot no longer watches IFTTT (activity, queue, processing sub-check)
#   - webhook server answers POST /api/ifttt/twitter with 410 Gone and queues nothing
#   - broadcast and health endpoints keep working
# Run: ruby test/test_ifttt_shutdown.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'tmpdir'
require 'stringio'
require 'json'
require_relative '../lib/health/health_config'
require_relative '../lib/health/health_monitor'
require_relative '../lib/health/checks/queue_check'
require_relative '../lib/health/checks/ifttt_activity_check'
require_relative '../lib/monitoring/command_handlers'
require_relative '../lib/webhook/http_server'

puts '=' * 60
puts 'IFTTT shutdown Tests'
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

check_classes = HealthMonitor.new(config).instance_variable_get(:@checks).map(&:class)
test('IftttActivityCheck is not run', false, check_classes.include?(HealthChecks::IftttActivityCheck))
test('QueueCheck (IFTTT queue) is not run', false, check_classes.include?(HealthChecks::QueueCheck))
test('WebhookCheck still runs (server serves broadcast)', true, check_classes.include?(HealthChecks::WebhookCheck))
test('ProcessingCheck still runs', true, check_classes.include?(HealthChecks::ProcessingCheck))

# =============================================================================
section('ProcessingCheck — no IFTTT Activity sub-check')
# =============================================================================

ok = ->(name) { CheckResult.new(name: name, level: :ok, message: 'ok') }
processing = HealthChecks::ProcessingCheck.new(config)
processing.define_singleton_method(:connect_db) { nil }
processing.define_singleton_method(:check_last_publish) { ok.call('Last Publish') }
processing.define_singleton_method(:check_error_sources) { ok.call('Error Sources') }
processing.define_singleton_method(:check_activity_trend) { ok.call('Activity Trend') }
# Stale IFTTT would warn — must not be consulted any more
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
section('HttpServer — IFTTT route is gone')
# =============================================================================

Dir.mktmpdir('ifttt_shutdown') do |dir|
  prod_q = File.join(dir, 'ifttt')
  test_q = File.join(dir, 'ifttt-test')
  bc_q   = File.join(dir, 'broadcast')
  server = Webhook::HttpServer.new(
    port: 0, bind: '127.0.0.1', auth_token: 'tok',
    queue_dirs: { 'prod' => prod_q, 'test' => test_q },
    broadcast_queue_dir: bc_q, broadcast_secret: 'sec'
  )
  server.define_singleton_method(:log) { |*_a, **_k| nil }

  queued = -> { Dir.glob(File.join(dir, '**', '*.json')).size }

  payload = JSON.generate(
    'text' => 'Hello', 'username' => 'SeznamZpravy',
    'link_to_tweet' => 'https://x.com/SeznamZpravy/status/2130527897857171878'
  )
  headers = { 'authorization' => 'Bearer tok', 'content-length' => payload.bytesize.to_s }

  status, _data, _msg = server.send(:route, 'POST', '/api/ifttt/twitter', {}, headers, StringIO.new(payload))
  test('valid authorized IFTTT webhook → 410', 410, status)
  test('nothing queued for prod', 0, queued.call)

  status, = server.send(:route, 'POST', '/api/ifttt/twitter', { 'env' => 'test' }, headers, StringIO.new(payload))
  test('IFTTT webhook with env=test → 410', 410, status)
  test('nothing queued for test', 0, queued.call)

  status, = server.send(:route, 'POST', '/api/ifttt/twitter', {}, {}, StringIO.new(''))
  test('unauthenticated IFTTT webhook → 410', 410, status)

  out = StringIO.new
  server.send(:send_response, out, 410, '{}')
  test('410 status line says Gone', 'HTTP/1.1 410 Gone', out.string.lines.first.strip)

  status, data, = server.send(:route, 'GET', '/health', {}, {}, StringIO.new(''))
  test('GET /health still healthy', [200, 'healthy'], [status, data[:status]])

  status, = server.send(:route, 'POST', '/api/mastodon/broadcast', {}, {}, StringIO.new(''))
  test('broadcast route still answers itself (unsigned → 401)', 401, status)

  status, = server.send(:route, 'GET', '/nope', {}, {}, StringIO.new(''))
  test('unknown path → 404', 404, status)
end

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
