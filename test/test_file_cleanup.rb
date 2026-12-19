#!/usr/bin/env ruby
# frozen_string_literal: true

# File cleanup: rotation of undated logs and pruning of the profile image cache
# Offline; works in temporary directories only.
# Run: bundle exec ruby test/test_file_cleanup.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'tmpdir'
require 'fileutils'
require_relative '../lib/syncers/image_cache_manager'

ROOT = File.expand_path('..', __dir__)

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
# 1. scripts/rotate_logs.sh
# =============================================================================
section('rotate_logs.sh')

Dir.mktmpdir do |dir|
  path = ->(n) { File.join(dir, n) }
  File.write(path.('health_monitor.log'), 'x' * 200)
  File.write(path.('health_monitor.log.1'), 'old backup')
  File.write(path.('small.log'), 'x' * 50)
  File.write(path.('runner_20261219.log'), 'x' * 200)

  held = File.open(path.('webhook_server.log'), 'a')
  held.write('y' * 200)
  held.flush

  ok = system('bash', File.join(ROOT, 'scripts/rotate_logs.sh'), dir, '100', err: File::NULL)
  held.write('after')
  held.close

  read = ->(n) { File.exist?(path.(n)) ? File.read(path.(n)) : nil }
  test('script succeeds', true, ok)
  test('big log emptied', '', read.('health_monitor.log'))
  test('big log saved to .1 (older backup replaced)', 'x' * 200, read.('health_monitor.log.1'))
  test('small log untouched', 'x' * 50, read.('small.log'))
  test('dated log untouched', 'x' * 200, read.('runner_20261219.log'))
  test('process appending to a rotated log keeps writing into it', 'after', read.('webhook_server.log'))
end

test('cron_health.sh runs the rotation', true,
     File.read(File.join(ROOT, 'cron_health.sh'), encoding: 'UTF-8').match?(%r{^bash .*scripts/rotate_logs\.sh" "\$ZBNW_LOG_DIR"}))

# =============================================================================
# 2. ImageCacheManager.prune_expired
# =============================================================================
section('ImageCacheManager.prune_expired')

Dir.mktmpdir do |dir|
  now = Time.now
  make = lambda do |name, days_old|
    file = File.join(dir, name)
    File.write(file, '12345')
    File.utime(now - (days_old * 86_400), now - (days_old * 86_400), file)
  end
  make.('avatar_old_aaaa', 15)
  make.('avatar_old_aaaa.meta', 15)
  make.('avatar_new_bbbb', 13)
  make.('avatar_new_bbbb.meta', 13)
  make.('avatar_old.twitter.uploaded', 200)

  result = if Syncers::ImageCacheManager.respond_to?(:prune_expired)
             Syncers::ImageCacheManager.prune_expired(cache_dir: dir)
           end
  left = Dir.children(dir).sort
  test('returns deleted count and bytes', [2, 10], result)
  test('keeps fresh files and upload records', %w[avatar_new_bbbb avatar_new_bbbb.meta avatar_old.twitter.uploaded], left)
end

test('missing directory is fine', [0, 0],
     (Syncers::ImageCacheManager.prune_expired(cache_dir: '/nonexistent/zbnw') if Syncers::ImageCacheManager.respond_to?(:prune_expired)))

# =============================================================================
# 3. ProfileSyncRunner prunes on each real run
# =============================================================================
section('ProfileSyncRunner')

require_relative '../bin/sync_profiles'

def prune_calls(dry_run)
  calls = 0
  meta = Syncers::ImageCacheManager.singleton_class
  had = meta.method_defined?(:prune_expired)
  meta.alias_method(:__orig_prune, :prune_expired) if had
  meta.define_method(:prune_expired) { |**| calls += 1; [0, 0] }
  runner = ProfileSyncRunner.new(dry_run: dry_run)
  runner.define_singleton_method(:load_sources) { [] }
  runner.define_singleton_method(:build_account_platforms) {}
  runner.run
  calls
ensure
  if had
    meta.alias_method(:prune_expired, :__orig_prune)
  else
    meta.remove_method(:prune_expired)
  end
end

Dir.mktmpdir do |dir|
  Logging.setup(name: 'cleanup_test', dir: dir, stdout: false)
  test('real run prunes the cache once', 1, prune_calls(false))
  test('dry run leaves the cache alone', 0, prune_calls(true))
end

puts
puts "Results: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
