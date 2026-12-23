#!/usr/bin/env ruby
# frozen_string_literal: true

# Co zdroj nabízí při založení, nesmí vyjít ani v dalších bězích: s --first-run
# i u zdroje, který přibyl jen jako soubor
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

  def initialize(last_check: nil)
    @published = {}
    @last_check = last_check
  end
  def connect = nil
  def disconnect = nil
  attr_writer :pending_start
  def pending_start(_id) = @pending_start
  def published?(_source, id) = @published.key?(id)
  def skipped_recently?(*) = false
  def publish_failing_for(*) = nil

  def get_source_state(_id)
    return { last_success: @last_check, last_check: @last_check } if @last_check

    @checked && { last_success: Time.now - 7200, last_check: Time.now - 7200 }
  end

  State::DryRunState::WRITES.each { |name| define_method(name) { |*_args, **_o| nil } }

  def mark_published(_source, id, mastodon_status_id: nil, **_o) = @published[id] = mastodon_status_id
  def mark_check_success(*, **) = @checked = true
end

Item = Struct.new(:id, :published_at, :raw) do
  def url = "https://example.com/#{id}"
  def external_reply? = false
end

# Založí zdroj a pustí běžný běh, do kterého přibude jeden nový post
# @param first [Hash] volby prvního běhu
# @param checked [Boolean] zdroj už stav má, na řadě ještě není (tak ho nechá průvodce)
# @return [Array] evidence po prvním běhu, co vydaly oba běhy
def start_source(platform, items, first: { first_run: true }, pending: nil, checked: false)
  state = MemoryState.new(last_check: checked ? Time.now : nil)
  state.pending_start = pending
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  loader = Object.new
  loader.define_singleton_method(:load_source) do |id|
    { id: id, platform: platform, source: { handle: 'zb' }, scheduling: { max_posts_per_run: 10 } }
  end
  runner.instance_variable_set(:@config_loader, loader)
  offered = items.dup
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap { |adapter| adapter.define_singleton_method(:fetch_posts) { |since: nil| offered.select { |i| since.nil? || i.published_at > since } } }
  end
  out = []
  runner.define_singleton_method(:process_post) do |_source, post|
    next :skipped if state.published?('zb', post.id) || out.include?(post.id)

    out << post.id
    :published
  end

  quietly { runner.run_source('zb', **first) }
  state.pending_start = nil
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

# Zdroj přidaný jen jako soubor: první je hned běžný běh
future = Item.new('s datem v budoucnu', Time.now + 7200)
{ 'nikdy nestahoval' => :never, 'obnovený po vyřazení' => nil }.each do |name, pending|
  known, out = start_source('rss', newest_first + [future], first: {}, pending: pending)
  test("rss bez --first-run, #{name}: všechny položky se jen označí", (newest_first + [future]).map(&:id).sort, known.keys.sort)
  test("rss bez --first-run, #{name}: vyjde až to, co přibylo", ['nový'], out)
end

%w[bluesky youtube].each do |platform|
  { 'nikdy nestahoval' => :never, 'obnovený po vyřazení' => nil }.each do |name, pending|
    known, out = start_source(platform, newest_first, first: {}, pending: pending)
    test("#{platform} bez --first-run, #{name}: staré posty se jen označí, vyjde nový", [newest_first.map(&:id).sort, ['nový']], [known.keys.sort, out])
  end

  known, out = start_source(platform, newest_first.first(3), first: { dry_run: true }, pending: :never)
  test("#{platform}, první běh nanečisto: posty vypíše, nic neoznačí", [{}, %w[starý3 starý2 starý1]], [known, out.first(3)])

  _, out = start_source(platform, newest_first, first: {}, pending: Time.now - 2.5 * 86_400)
  test("#{platform} se zvoleným začátkem: vyjde, co je novější", %w[starý2 starý1 nový], out)
end

known, out = start_source('rss', newest_first.first(3), first: { dry_run: true }, pending: :never)
test('rss, první běh nanečisto: položky vypíše, nic neoznačí', [{}, %w[starý3 starý2 starý1]], [known, out.first(3)])

_, out = start_source('rss', newest_first, first: {}, pending: Time.now - 2.5 * 86_400)
test('rss se zvoleným začátkem: vyjde, co je novější', %w[starý2 starý1 nový], out)

# Zdroj z průvodce: stav i začátek má, na řadu přijde až za interval
%w[rss bluesky youtube].each do |platform|
  known, out = start_source(platform, newest_first.first(3), first: { dry_run: true }, pending: Time.now, checked: true)
  test("#{platform} z průvodce: běh nanečisto nečeká na interval a ukáže posty", [{}, %w[starý3 starý2 starý1]], [known, out])
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
