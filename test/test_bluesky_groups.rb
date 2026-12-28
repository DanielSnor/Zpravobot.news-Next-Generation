#!/usr/bin/env ruby
# frozen_string_literal: true

# Zařazení přenesených botů do skupin na Bluesky: adresa účtu z mostu,
# výběr seznamů podle tématu a to, že opakovaný běh nic nezdvojí.
#
# Použití: ruby test/test_bluesky_groups.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'publishers/bluesky_groups'

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  ✅ #{name}"
    $passed += 1
  else
    puts "  ❌ #{name}: čekáno #{expected.inspect}, je #{actual.inspect}"
    $failed += 1
  end
end

def error_of
  yield
  nil
rescue ArgumentError => e
  e.message
end

G = Publishers::BlueskyGroups
MOD = 'app.bsky.graph.defs#modlist'
LISTS = [
  { 'name' => 'Zprávobot.news', 'purpose' => 'app.bsky.graph.defs#curatelist', 'uri' => 'all' },
  { 'name' => 'Zprávobot.news: a complete mute list', 'purpose' => MOD, 'uri' => 'mute' },
  { 'name' => 'Zprávobot.news: "football" mute list', 'purpose' => MOD, 'uri' => 'fm' },
  { 'name' => 'Zprávobot.news: "education, history, nature & science" mutelist', 'purpose' => MOD, 'uri' => 'em' },
  { 'name' => 'Zprávobot.news: "others & uncategorized" mute list', 'purpose' => MOD, 'uri' => 'om' }
].freeze
PACKS = [
  { 'name' => 'Zprávobot.news: "football"', 'list' => 'fp' },
  { 'name' => 'Zprávobot.news: "edu, history, nature & science"', 'list' => 'ep' }
].freeze
uris = ->(*topics) { G.targets(topics, lists: LISTS, packs: PACKS).map { |t| t[:uri] } }

puts "\n--- adresa na Bluesky ---"
test 'podtržítko je pomlčka, malá písmena', 'heroine-cz.zpravobot.news.ap.brid.gy', G.bridged_handle('Heroine_cz')
test 'podtržítko uvnitř nevadí', true, G.bridgeable?('Heroine_cz')
test 'podtržítko na začátku most neumí', false, G.bridgeable?('_yesbut')
test 'podtržítko na konci most neumí', false, G.bridgeable?('yesbut_')

puts "\n--- výběr seznamů ---"
test 'kompletní, mute, téma a balíček', %w[all mute fm fp], uris.call('football')
test 'balíček „edu“ patří k „education“', %w[all mute em ep], uris.call('education, history, nature & science')
test 'dvě témata', %w[all mute fm fp em ep], uris.call('football', 'education, history, nature & science')
test 'téma bez balíčku', %w[all mute om], uris.call('others & uncategorized')
test 'překlep v tématu zastaví běh', 'unknown topic: footbal', error_of { uris.call('footbal') }
test 'bez tématu se nezařazuje', 'no topic given', error_of { uris.call }
test 'chybějící mute seznam zastaví běh', 'mute list not found: gaming', error_of { uris.call('gaming') }
test 'chybějící kompletní seznam zastaví běh', 'list not found: Zprávobot.news: a complete mute list',
     error_of { G.targets(['football'], lists: LISTS.reject { |l| l['uri'] == 'mute' }, packs: PACKS) }

# Účet bez sítě: záznamy se čtou z paměti a zápisy se jen sbírají.
class FakeGroups < G
  attr_reader :written, :pauses

  def initialize(items: [], follows: [])
    @records = { LIST_ITEM => items, FOLLOW => follows }
    @written = []
    @pauses  = []
  end

  def lists = LISTS
  def packs = PACKS
  def bridged_did(name) = name.start_with?('new') ? nil : "did:#{name}"

  private

  def pause(seconds) = @pauses << seconds
  def own_records(collection)
    @records.fetch(collection).map { |r| { 'createdAt' => '2025-01-01T00:00:00Z' }.merge(r) }
  end
  def create_graph_record(collection, fields) = @written << [collection, fields['list'], fields['subject']]
end

puts "\n--- přidání ---"
fresh = FakeGroups.new
fresh.add('did:a', ['football'])
test 'nový účet: čtyři seznamy a sledování', ['all', 'mute', 'fm', 'fp', nil], fresh.written.map { |w| w[1] }
test 'zapisuje se správný účet', ['did:a'], fresh.written.map(&:last).uniq
test 'druhý běh nic nepřidá', [], fresh.add('did:a', ['football'])

partial = FakeGroups.new(items: [{ 'list' => 'all', 'subject' => 'did:a' }, { 'list' => 'fm', 'subject' => 'did:b' }],
                         follows: [{ 'subject' => 'did:a' }])
partial.add('did:a', ['football'])
test 'doplní jen chybějící, cizí členství nevadí', %w[mute fm fp], partial.written.map { |w| w[1] }

puts "\n--- rozestupy a denní strop ---"
test 'mezi pěti zápisy jsou čtyři rozestupy', [G::WRITE_PAUSE] * 4, fresh.pauses
test 'staré záznamy strop neubírají', G::DAILY_LIMIT, FakeGroups.new(items: [{ 'list' => 'all', 'subject' => 'x' }]).writes_left
test 'vlastní zápisy strop ubírají', G::DAILY_LIMIT - 5, fresh.writes_left

recent = ->(n) { Array.new(n) { |i| { 'list' => 'z', 'subject' => "did:#{i}", 'createdAt' => (Time.now - 3600).utc.iso8601 } } }
almost = FakeGroups.new(items: recent.(G::DAILY_LIMIT - 7))
today, later = almost.split_by_limit('new1' => ['football'], 'new2' => ['football'])
test 'vejde se jen celý bot', [['new1'], ['new2']], [today.keys, later.keys]

full = FakeGroups.new(items: recent.(G::DAILY_LIMIT + 3))
test 'přečerpaný strop je nula', 0, full.writes_left
test 'po vyčerpání se nic nezapíše', [Publishers::BlueskyPublisher::BlueskyRateLimitError, []],
     [begin; full.add('did:a', ['football']); rescue StandardError => e; e.class; end, full.written]
have = %w[all mute fm fp].map { |l| { 'list' => l, 'subject' => 'did:a' } }
done = FakeGroups.new(items: have + recent.(G::DAILY_LIMIT), follows: [{ 'subject' => 'did:a' }])
test 'hotový bot strop nepotřebuje', ['a'], done.split_by_limit('a' => ['football']).first.keys

puts "\n#{$passed} prošlo, #{$failed} selhalo"
exit($failed.zero? ? 0 : 1)
