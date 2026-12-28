#!/usr/bin/env ruby
# frozen_string_literal: true

# activity_log retention: old fetch, publish and skip rows are deleted, in batches, by the runner
# Part 1 (offline): Orchestrator calls the cleanup in run/run_platform, not in dry run
# Part 2 (PostgreSQL, skipped without CLOUDRON_POSTGRESQL_URL/DATABASE_URL):
#   ActivityLogger#cleanup against a throwaway schema
# Run: ruby test/test_activity_log_retention.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'stringio'
require 'json'
require_relative '../lib/orchestrator'

puts "=" * 60
puts "activity_log retention"
puts "=" * 60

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

# The cleanup runs in one hour of the day
def at_hour(hour)
  original = Time.method(:now)
  now = Time.now
  time = Time.new(now.year, now.month, now.day, hour, 10)
  Time.define_singleton_method(:now) { time }
  yield
ensure
  Time.define_singleton_method(:now, original)
end

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

# =============================================================================
# 1. Orchestrator wiring
# =============================================================================
section('Orchestrator calls the cleanup')

class RetentionFakeState
  attr_reader :calls

  def initialize = @calls = []
  def connect; end
  def disconnect; end
  def cleanup_media_fingerprints(**) = 0
  def cleanup_twitter_seen(**) = 0

  def cleanup_activity_log(**kwargs)
    @calls << kwargs
    7
  end
end

class RetentionFakeConfig
  def load_all_sources = []
  def load_sources_by_platform(_platform) = []
end

def runner_with_fakes
  state = RetentionFakeState.new
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  runner.instance_variable_set(:@config_loader, RetentionFakeConfig.new)
  [runner, state]
end

call_of = ->(state) { state.calls.map { |c| [c[:action], c[:retention_days]] } }
RETENTION = [['fetch', 30], ['publish', 30], ['skip', 180]].freeze

runner, state = runner_with_fakes
quietly { at_hour(4) { runner.run(dry_run: false) } } rescue nil
test('run: fetch and publish 30 days, skip 180, errors not at all', RETENTION, call_of.(state))

runner, state = runner_with_fakes
quietly { at_hour(4) { runner.run(dry_run: true) } } rescue nil
test('run in dry run: no cleanup', [], call_of.(state))

runner, state = runner_with_fakes
quietly { at_hour(4) { runner.run_platform('twitter', dry_run: false) } } rescue nil
test('run_platform (twitter cron): the same', RETENTION, call_of.(state))

runner, state = runner_with_fakes
quietly { at_hour(4) { runner.run_platform('twitter', dry_run: true) } } rescue nil
test('run_platform in dry run: no cleanup', [], call_of.(state))

runner, state = runner_with_fakes
[3, 5, 16].each { |hour| quietly { at_hour(hour) { runner.run(dry_run: false) } } rescue nil }
test('other hours: no cleanup, it walks through all the history', [], call_of.(state))

runner, state = runner_with_fakes
state.define_singleton_method(:cleanup_activity_log) { |action:, **| { 'fetch' => 5, 'publish' => 20 }.fetch(action, 0) }
messages = []
runner.define_singleton_method(:log_info) { |message| messages << message }
quietly { at_hour(4) { runner.run(dry_run: false) } } rescue nil
test('the log says how many rows of which action', ['Activity log cleanup: 25 old entries removed (fetch 5, publish 20)'],
     messages.grep(/Activity log cleanup/))

runner, state = runner_with_fakes
state.define_singleton_method(:cleanup_activity_log) { |**| raise PG::Error, 'boom' } if defined?(PG)
raised = begin
  quietly { at_hour(4) { runner.run(dry_run: false) } }
  false
rescue StandardError
  true
end
test('cleanup failure does not stop the run', false, raised)

# =============================================================================
# 2. ActivityLogger#cleanup against PostgreSQL
# =============================================================================
section('ActivityLogger#cleanup (PostgreSQL)')

db_url = ENV['CLOUDRON_POSTGRESQL_URL'] || ENV['DATABASE_URL']
if db_url.nil? || !defined?(PG)
  puts "  (skipped: no database)"
else
  schema = "zbnw_retention_test_#{Process.pid}"
  conn = PG.connect(db_url)
  begin
    conn.exec("CREATE SCHEMA #{schema}")
    conn.exec("SET search_path TO #{schema}")
    conn.exec(<<~SQL)
      CREATE TABLE activity_log (
        id BIGSERIAL PRIMARY KEY, source_id VARCHAR(100), action VARCHAR(50) NOT NULL,
        details JSONB, created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
      )
    SQL
    conn.exec(<<~SQL)
      CREATE TABLE published_posts (
        id BIGSERIAL PRIMARY KEY, source_id VARCHAR(100) NOT NULL, post_id VARCHAR(255) NOT NULL,
        mastodon_status_id TEXT, UNIQUE (source_id, post_id)
      )
    SQL
    seed = lambda do |action, days_ago, n|
      n.times do
        conn.exec_params("INSERT INTO activity_log (source_id, action, created_at) VALUES ('s', $1, NOW() - ($2 || ' days')::INTERVAL)",
                         [action, days_ago.to_s])
      end
    end
    seed.('fetch', 200, 5)    # old fetch → delete
    seed.('fetch', 91, 3)     # just past 90 days → delete
    seed.('fetch', 89, 2)     # inside retention → keep
    seed.('publish', 200, 4)  # history → keep
    seed.('error', 200, 1)    # history → keep

    db = Struct.new(:conn).new(conn)
    logger = State::ActivityLogger.new(db)
    count = ->(action) { conn.exec_params('SELECT COUNT(*) FROM activity_log WHERE action = $1', [action]).getvalue(0, 0).to_i }
    oldest_fetch_age = -> { conn.exec("SELECT EXTRACT(DAY FROM NOW() - MIN(created_at))::int FROM activity_log WHERE action = 'fetch'").getvalue(0, 0).to_i }

    test('batch of 6: deletes 6 rows', 6, logger.cleanup(action: 'fetch', retention_days: 90, batch_size: 6))
    test('batch: oldest go first (200-day rows gone)', true, oldest_fetch_age.() < 200)
    test('next call deletes the remaining 2', 2, logger.cleanup(action: 'fetch', retention_days: 90, batch_size: 6))
    test('nothing left to delete', 0, logger.cleanup(action: 'fetch', retention_days: 90))
    test('fetch inside retention kept', 2, count.('fetch'))
    test('old publish rows kept', 4, count.('publish'))
    test('old error rows kept', 1, count.('error'))

    3.times { |i| conn.exec_params("INSERT INTO activity_log (source_id, action, created_at) VALUES ('paused', 'fetch', NOW() - ($1 || ' days')::INTERVAL)", [(100 + i).to_s]) }
    test('source paused for long: all but the last fetch deleted', 2, logger.cleanup(action: 'fetch', retention_days: 90))
    test('it does not become a new source', nil, logger.pending_start('paused'))

    # publish: only what published_posts has too
    conn.exec("DELETE FROM activity_log")
    log = lambda do |action, source, post, days_ago, status = nil|
      details = { post_id: post, mastodon_status_id: status }.compact.to_json
      conn.exec_params("INSERT INTO activity_log (source_id, action, details, created_at) VALUES ($1, $2, $3, NOW() - ($4 || ' days')::INTERVAL)",
                       [source, action, details, days_ago.to_s])
    end
    conn.exec("INSERT INTO published_posts (source_id, post_id, mastodon_status_id) VALUES ('s', 'old', '11'), ('s', 'new', '12'), ('s', 'twice', '14'), ('s', 'nostatus', NULL)")
    log.('publish', 's', 'old', 31, '11')       # copy → delete
    log.('publish', 's', 'nostatus', 31)        # copy, no status in either → delete
    log.('publish', 's', 'new', 29, '12')       # inside retention → keep
    log.('publish', 's', 'twice', 40, '13')     # first of two publications → keep
    log.('publish', 's', 'twice', 39, '14')     # the second one is in published_posts → delete
    log.('publish', 'retired', 'old', 200, '9') # another source with the same post id → keep
    test('publish: rows that published_posts has too are deleted', 3, logger.cleanup(action: 'publish', retention_days: 30))
    left = conn.exec("SELECT source_id || ':' || (details->>'mastodon_status_id') AS k FROM activity_log ORDER BY 1").map { |r| r['k'] }
    test('publish: recent, retired and the first of two publications stay', %w[retired:9 s:12 s:13], left)
    test('publish: published_posts is not touched', 4, conn.exec('SELECT COUNT(*) FROM published_posts').getvalue(0, 0).to_i)

    # skip: age only, and the last one of a source goes as well
    log.('skip', 's', 'a', 200)
    log.('skip', 's', 'b', 179)
    log.('skip', 'silent', 'c', 200)
    test('skip: past 180 days deleted', 2, logger.cleanup(action: 'skip', retention_days: 180))
    test('skip: inside 180 days kept', 1, count.('skip'))
    test('cleaning up skip leaves publish alone', 3, count.('publish'))
  ensure
    conn.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    conn.close
  end
end

puts
puts "=" * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts "=" * 60

exit($failed == 0 ? 0 : 1)
