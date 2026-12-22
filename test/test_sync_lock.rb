#!/usr/bin/env ruby
# frozen_string_literal: true

# sync_test_to_prod.sh must not change files under a running runner
# Offline; works in temporary directories only. Needs flock and rsync (server).
# Run: bundle exec ruby test/test_sync_lock.rb

require 'tmpdir'
require 'fileutils'
require 'open3'

SCRIPT = File.expand_path('../scripts/sync_test_to_prod.sh', __dir__)

# Without these overrides the script would really deploy to production
unless %w[SYNC_TEST_DIR SYNC_PROD_DIR].all? { |v| File.read(SCRIPT, encoding: 'UTF-8').include?("${#{v}:-") }
  puts 'FAIL: the script ignores SYNC_TEST_DIR/SYNC_PROD_DIR, not running it'
  exit 1
end

unless %w[flock rsync].all? { |tool| system('which', tool, out: File::NULL, err: File::NULL) }
  puts 'SKIP: flock or rsync not available'
  exit 0
end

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

LOCKS = %w[run_zbnw.lock run_zbnw_twitter.lock].freeze

Dir.mktmpdir do |dir|
  from = File.join(dir, 'from')
  to = File.join(dir, 'to')
  %w[bin lib docs test scripts config/platforms db].each { |d| FileUtils.mkdir_p(File.join(from, d)) }
  %w[bin lib config/platforms tmp].each { |d| FileUtils.mkdir_p(File.join(to, d)) }
  File.write(File.join(from, 'bin/new.rb'), '# new')
  File.write(File.join(from, 'lib/new.rb'), '# new')

  # rsync that first notes whether a runner could start at that moment
  tools = File.join(dir, 'tools')
  seen = File.join(dir, 'seen')
  FileUtils.mkdir_p(tools)
  real = `which rsync`.strip
  probes = LOCKS.map { |l| "flock -n '#{to}/tmp/#{l}' true && echo free >> '#{seen}' || echo held >> '#{seen}'" }
  File.write(File.join(tools, 'rsync'), "#!/bin/bash\n#{probes.join("\n")}\nexec #{real} \"$@\"\n")
  File.chmod(0o755, File.join(tools, 'rsync'))

  env = { 'SYNC_TEST_DIR' => from, 'SYNC_PROD_DIR' => to, 'SYNC_LOCK_WAIT' => '1',
          'PATH' => "#{tools}:#{ENV['PATH']}" }
  run = ->(*args) { Open3.capture2e(env, 'bash', SCRIPT, *args).last.success? }
  copied = -> { %w[bin/new.rb lib/new.rb].map { |f| File.exist?(File.join(to, f)) } }

  LOCKS.each do |name|
    File.open(File.join(to, 'tmp', name), File::RDWR | File::CREAT) do |held|
      held.flock(File::LOCK_EX)
      test("#{name} held: sync gives up", false, run.call)
      test("#{name} held: nothing copied", [false, false], copied.call)
      test("#{name} held: dry run still works", true, run.call('--dry-run'))
    end
  end

  test('no runner: sync succeeds', true, run.call)
  test('no runner: files copied', [true, true], copied.call)
  test('runner cannot start while copying', ['held'], File.exist?(seen) ? File.readlines(seen, chomp: true).uniq : [])
  free = LOCKS.map { |l| File.open(File.join(to, 'tmp', l)) { |f| f.flock(File::LOCK_NB | File::LOCK_EX) == 0 } }
  test('locks released afterwards', [true, true], free)
end

puts "\n#{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
