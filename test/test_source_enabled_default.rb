#!/usr/bin/env ruby
# frozen_string_literal: true

# A source file without the `enabled` key is an enabled source. The loader used
# to skip it silently, status listed it as paused and pause did not touch it.
#
# Run: ruby test/test_source_enabled_default.rb

require 'tmpdir'
require 'fileutils'
require 'yaml'

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'config/config_loader'
require 'source_wizard/source_manager'

$passed = 0
$failed = 0

def check(name, ok)
  ok ? $passed += 1 : $failed += 1
  puts "  #{ok ? "\e[32m✓\e[0m" : "\e[31m✗\e[0m"} #{name}"
end

def source_yaml(id, enabled_line)
  <<~YAML
    id: #{id}
    #{enabled_line}
    platform: rss
    source:
      feed_url: https://example.com/feed.xml
    target:
      mastodon_account: testbot
  YAML
end

Dir.mktmpdir do |dir|
  FileUtils.mkdir_p(File.join(dir, 'sources'))
  FileUtils.mkdir_p(File.join(dir, 'platforms'))
  File.write(File.join(dir, 'global.yml'), "mastodon:\n  instance: https://example.social\n")
  File.write(File.join(dir, 'platforms', 'rss.yml'), "{}\n")
  File.write(File.join(dir, 'mastodon_accounts.yml'), "testbot:\n  token: x\n")
  { 'nokey_rss' => '', 'on_rss' => 'enabled: true', 'off_rss' => 'enabled: false' }.each do |id, line|
    File.write(File.join(dir, 'sources', "#{id}.yml"), source_yaml(id, line))
  end

  ids = Config::ConfigLoader.new(dir).load_all_sources.map { |s| s[:id] }.sort
  check('loader takes a source without the key', ids.include?('nokey_rss'))
  check('loader still skips enabled: false', ids == %w[nokey_rss on_rss])

  manager = SourceManager.new(config_dir: dir, db_schema: 'unused')
  manager.define_singleton_method(:with_db) { |&_block| nil }

  status = ->(id) { manager.source_status(id)[:yaml_enabled] }
  check('status reports a source without the key as enabled', status.call('nokey_rss'))
  check('status reports enabled: false as paused', !status.call('off_rss'))

  real_stdout = $stdout
  $stdout = File.open(File::NULL, 'w')
  manager.pause('nokey_rss', reason: 'test')
  $stdout = real_stdout

  text = File.read(File.join(dir, 'sources', 'nokey_rss.yml'))
  check('pause writes enabled: false into a file without the key',
        YAML.safe_load(text)['enabled'] == false && text.include?('# paused_reason: test'))
  check('paused source is no longer loaded',
        Config::ConfigLoader.new(dir).load_all_sources.none? { |s| s[:id] == 'nokey_rss' })
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
