#!/usr/bin/env ruby
# frozen_string_literal: true

# --first-run: co zdroj nabízí při založení, nesmí vyjít ani v dalších bězích
# Run: ruby test/test_first_run.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'stringio'
unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end
require_relative '../lib/orchestrator'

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

# Pamatuje si vydané posty a stav zdroje jako databáze
class MemoryState
  attr_reader :published

  def initialize = @published = {}
  def connect = nil
  def disconnect = nil
  def pending_start(_id) = nil
  def published?(_source, id) = @published.key?(id)
  def skipped_recently?(*) = false
  def publish_failing_for(*) = nil

  def get_source_state(_id)
    @checked && { last_success: Time.now - 7200, last_check: Time.now - 7200 }
  end

  State::DryRunState::WRITES.each { |name| define_method(name) { |*_args, **_o| nil } }

  def mark_published(_source, id, mastodon_status_id: nil, **_o) = @published[id] = mastodon_status_id
  def mark_check_success(*, **) = @checked = true
end

Item = Struct.new(:id, :published_at) do
  def url = "https://example.com/#{id}"
  def external_reply? = false
end

# Založí zdroj a pustí běžný běh, do kterého přibude jeden nový post
# @return [Array] evidence po --first-run, co vydal další běh
def start_source(platform, items)
  state = MemoryState.new
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  loader = Object.new
  loader.define_singleton_method(:load_source) do |id|
    { id: id, platform: platform, source: { handle: 'zb' }, scheduling: { max_posts_per_run: 10 } }
  end
  runner.instance_variable_set(:@config_loader, loader)
  offered = items.dup
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap { |adapter| adapter.define_singleton_method(:fetch_posts) { |since: nil| offered.dup } }
  end
  out = []
  runner.define_singleton_method(:process_post) do |_source, post|
    next :skipped if state.published?('zb', post.id)

    out << post.id
    :published
  end

  quietly { runner.run_source('zb', first_run: true) }
  known = state.published.dup
  offered.unshift(Item.new('nový', Time.now - 60))
  quietly { runner.run_source('zb') }
  [known, out]
end

newest_first = (1..12).map { |n| Item.new("starý#{n}", Time.now - n * 86_400) }

{ 'nejnovější první' => newest_first, 'nejstarší první' => newest_first.reverse }.each do |order, items|
  known, out = start_source('rss', items)
  test("rss, #{order}: --first-run označí všechny položky", items.map(&:id).sort, known.keys.sort)
  test("rss, #{order}: označené nemají post na Mastodonu", [nil], known.values.uniq)
  test("rss, #{order}: další běh vydá jen to, co přibylo", ['nový'], out)
end

known, out = start_source('rss', [])
test('rss: prázdný zdroj nic neoznačí', {}, known)
test('rss: první článek prázdného zdroje vyjde', ['nový'], out)

test('bluesky: další běh vydá jen to, co přibylo', ['nový'], start_source('bluesky', newest_first).last)

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
