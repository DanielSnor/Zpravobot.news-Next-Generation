#!/usr/bin/env ruby
# frozen_string_literal: true

# bin/instance_status.rb reports sources paused in the database, not only in YAML
# Offline; a stand-in pg library plays the database.
# Run: bundle exec ruby test/test_instance_status.rb

require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'

ROOT = ENV['STATUS_ROOT'] || File.expand_path('..', __dir__)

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

Dir.mktmpdir do |dir|
  sources = File.join(dir, 'config/sources')
  FileUtils.mkdir_p([sources, File.join(dir, 'logs'), File.join(dir, 'stub')])
  File.write(File.join(sources, 'running_rss.yml'), "enabled: true\n")
  File.write(File.join(sources, 'paused_db_rss.yml'), "enabled: true\n")
  File.write(File.join(sources, 'paused_yaml_rss.yml'), "enabled: false\n# paused_at: 2026-12-01\n# paused_reason: test\n")
  File.write(File.join(dir, 'stub/pg.rb'), <<~STUB)
    module PG
      class Error < StandardError; end
      def self.connect(target = nil, **_params)
        raise Error, 'no such database' unless target == 'postgres://cloudron.test/db'
        new_conn = Object.new
        def new_conn.exec(sql) = sql.start_with?('SELECT') ? [{ 'source_id' => 'paused_db_rss', 'disabled_at' => '2026-12-20 10:00:00' }] : []
        def new_conn.close = nil
        new_conn
      end
    end
  STUB

  status = lambda do |url|
    env = { 'ZBNW_DIR' => dir, 'ZBNW_CONFIG_DIR' => File.join(dir, 'config'), 'ZPRAVOBOT_SCHEMA' => 'zpravobot_test',
            'NITTER_INSTANCE' => 'http://127.0.0.1:9', 'CLOUDRON_POSTGRESQL_URL' => url, 'DATABASE_URL' => nil }
    out, err, = Open3.capture3(env, RbConfig.ruby, '-I', File.join(dir, 'stub'), File.join(ROOT, 'bin/instance_status.rb'))
    [JSON.parse(out)['paused_sources'], err]
  end

  paused, err = status.call('postgres://cloudron.test/db')
  test('lists sources paused in the database and in YAML', %w[paused_db_rss paused_yaml_rss], paused.map { |p| p['source'] })
  test('time of the pause comes from the database', '2026-12-20 10:00', paused.first['since'])
  test('no warning when the database answers', false, err.include?('DB'))

  paused, err = status.call('postgres://elsewhere.test/db')
  test('database down: YAML only', %w[paused_yaml_rss], paused.map { |p| p['source'] })
  test('database down: says so outside the JSON', true, err.include?('DB nedostupná'))
end

puts "\n#{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
