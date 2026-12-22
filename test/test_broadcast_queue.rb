#!/usr/bin/env ruby
# frozen_string_literal: true

# Fronta Tlambota: jeden zpracovatel, žádný účet dvakrát ani vynechaný
# Run: ruby test/test_broadcast_queue.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'stringio'
require 'tmpdir'
require 'json'
require_relative '../lib/broadcast/tlambot_queue_processor'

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

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

$sent = []
$keys = []
$on_publish = nil

class FakePublisher
  def initialize(instance_url:, access_token:) = @token = access_token

  def publish(_text, idempotency_key: nil, **)
    $on_publish&.call(@token)
    $sent << @token
    $keys << idempotency_key
    { 'id' => '1' }
  end
end

ACCOUNTS = %w[a b c d].to_h { |id| [id.to_sym, { token: id, instance: 'https://m.test' }] }

def processor(dir)
  p = Broadcast::TlambotQueueProcessor.new(queue_dir: dir, config_dir: File.join(dir, 'config'))
  p.instance_variable_set(:@broadcast_config, { throttle: { delay_seconds: 0 }, retry: { max_attempts: 1 } })
  p.define_singleton_method(:resolve_target_accounts) { |_routing| ACCOUNTS.dup }
  p.define_singleton_method(:favourite_source_status) { |_id| nil }
  p.define_singleton_method(:resolve_log_dir) { File.join(dir, 'logs') }
  p
end

def files(dir, sub) = Dir.children(File.join(dir, sub)).sort

def queue
  $sent = []
  $keys = []
  $on_publish = nil
  $shutdown_requested = false
  Dir.mktmpdir do |dir|
    FileUtils.mkdir_p([File.join(dir, 'pending'), File.join(dir, 'config')])
    payload = { event: 'status.created', object: { id: '77', content: '<p>Zpráva</p>', account: { username: 'tlambot' } } }
    File.write(File.join(dir, 'pending', 'job.json'), JSON.generate(payload))
    yield dir
  end
end

Publishers.send(:remove_const, :MastodonPublisher)
Publishers::MastodonPublisher = FakePublisher

queue do |dir|
  second = nil
  $on_publish = lambda do |token|
    next unless token == 'b' && second.nil?

    second = {}
    second = quietly { processor(dir).process_queue }
  end
  quietly { processor(dir).process_queue }
  test('dva běhy najednou: každý účet jednou', %w[a b c d], $sent)
  test('druhý běh nechá frontu být', 0, second[:processed])
  test('hotová úloha je v processed/, nic nezbylo', [['job.json'], [], []], %w[processed processing pending].map { |s| files(dir, s) })
  test('každý účet má vlastní Idempotency-Key', %w[a b c d].map { |id| "broadcast:77:#{id}" }, $keys)
end

queue do |dir|
  $on_publish = ->(token) { $shutdown_requested = true if token == 'b' }
  quietly { processor(dir).process_queue }
  test('ukončení uprostřed: úloha čeká v processing/', %w[job.json job.json.done], files(dir, 'processing'))
  $on_publish = nil
  $shutdown_requested = false
  quietly { processor(dir).process_queue }
  test('další běh pošle jen zbytek', %w[a b c d], $sent)
  test('po dokončení je uklizeno', [['job.json'], []], %w[processed processing].map { |s| files(dir, s) })
end

queue do |dir|
  $on_publish = ->(token) { raise SignalException, 'KILL' if token == 'c' }
  begin
    quietly { processor(dir).process_queue }
  rescue SignalException
    nil
  end
  $on_publish = nil
  quietly { processor(dir).process_queue }
  test('pád uprostřed: nikdo dvakrát, nikdo vynechaný', %w[a b c d], $sent)
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
