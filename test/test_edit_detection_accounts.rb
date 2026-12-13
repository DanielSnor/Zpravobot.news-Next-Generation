#!/usr/bin/env ruby
# frozen_string_literal: true

# Detekce úprav smí porovnávat jen s tím, co vyšlo na TÉMŽE Mastodon účtu,
# a filtr zdroje platí i pro tweet, který vypadá jako úprava staršího.
#
# Nález 13.12.2026: buffer se hledal jen podle autora tweetu. Tweet sdílený dvěma
# boty proto druhému propadl („older version, 100% similar" k témuž ID, 65× za
# 6 dní) a na @drozd vyšel tweet bez DROZD jako „úprava" tweetu z @mzvcr.
#
# Použití: ruby test/test_edit_detection_accounts.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'pg'
require 'tmpdir'
require 'fileutils'
require 'config/config_loader'
require 'processors/post_processor'
require 'state/edit_buffer_manager'
require 'models/post'
require 'models/author'

$passed = 0
$failed = 0

def section(title)
  puts "\n--- #{title} ---"
end

def test(name, expected, actual)
  if expected == actual
    puts "  ✅ #{name}"
    $passed += 1
  else
    puts "  ❌ #{name}: čekáno #{expected.inspect}, je #{actual.inspect}"
    $failed += 1
  end
end

# Buffer v paměti se stejným chováním jako EditBufferManager. source_ids: nil =
# bez omezení na účet (tak se volal starý kód), aby test na něm padal chováním.
class MemoryState
  attr_reader :skipped

  def initialize
    @buffer = []
    @skipped = []
  end

  def published?(*) = false
  def mark_published(*, **) = true
  def log_publish(*, **) = true
  def log_skip(source_id, **opts) = @skipped << [source_id, opts]
  def mark_edit_superseded(source_id, post_id)
    @buffer.reject! { |e| e[:source_id] == source_id && e[:post_id] == post_id }
  end

  def add_to_edit_buffer(**entry)
    @buffer << entry
    true
  end

  def find_by_text_hash(username, text_hash, source_ids: nil)
    scoped(username, source_ids).reverse.find { |e| e[:text_hash] == text_hash }
  end

  def find_recent_buffer_entries(username, source_ids: nil, within_seconds: 3600)
    scoped(username, source_ids).reverse
  end

  private

  def scoped(username, source_ids)
    @buffer.select { |e| e[:username] == username && (source_ids.nil? || source_ids.include?(e[:source_id])) }
  end
end

# Skutečný ConfigLoader nad dočasnou konfigurací
dir = Dir.mktmpdir('edit_accounts')
at_exit { FileUtils.remove_entry(dir) if File.directory?(dir) }
FileUtils.mkdir_p([File.join(dir, 'sources'), File.join(dir, 'platforms')])
File.write(File.join(dir, 'global.yml'), "mastodon:\n  instance: https://example.test\n")
File.write(File.join(dir, 'platforms/twitter.yml'), "processing:\n  max_length: 2400\n")
File.write(File.join(dir, 'mastodon_accounts.yml'),
           %w[ministry alerts news].map { |a| "#{a}:\n  token: test\n" }.join)

write_source = lambda do |id, account, enabled: true, filtering: nil|
  yaml = +"id: #{id}\nenabled: #{enabled}\nplatform: twitter\nsource:\n  handle: ministry\n"
  yaml << "target:\n  mastodon_account: #{account}\n"
  yaml << filtering if filtering
  File.write(File.join(dir, "sources/#{id}.yml"), yaml)
end
write_source.call('ministry_twitter', 'ministry')
write_source.call('alerts_twitter', 'alerts',
                  filtering: "filtering:\n  required_keywords:\n    - type: regex\n      pattern: '\\AALERT\\b'\n      flags: ''\n")
write_source.call('picky_twitter', 'news', filtering: "filtering:\n  banned_phrases:\n    - doprav\n")
write_source.call('news_main_twitter', 'news')
write_source.call('news_side_twitter', 'news')
write_source.call('news_off_twitter', 'news', enabled: false)

loader = Config::ConfigLoader.new(dir)

run = lambda do |state, source_id, post_id, text|
  processor = Processors::PostProcessor.new(state_manager: state, config_loader: loader, dry_run: true)
  post = Post.new(
    platform: 'twitter', id: post_id, url: "https://x.com/ministry/status/#{post_id}",
    text: text, published_at: Time.now, author: Author.new(username: 'ministry', full_name: 'Ministry')
  )
  processor.process(post, loader.load_source(source_id))
end

published = lambda do |state, source_id, post_id, text, mastodon_id|
  Processors::EditDetector.new(state).add_to_buffer(source_id, post_id, 'ministry', text, mastodon_id: mastodon_id)
end

OLD_TEXT = 'Ministr dnes na letišti přivítal předsedu vlády a jednal s ním o obchodu'
NEW_TEXT = 'Ministr dnes na letišti přivítal předsedu vlády a jednal s ním o obchodu a dopravě'

section('Týž tweet na dvou účtech')
state = MemoryState.new
published.call(state, 'ministry_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'news_main_twitter', '1001', OLD_TEXT)
test('tweet, který už vyšel na jiném účtu, na tomhle vyjde', :published, result.status)
test('vyjde jako nový, ne jako úprava cizího postu', nil, result.mastodon_id)

section('Novější verze na jiném účtu')
state = MemoryState.new
published.call(state, 'ministry_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'news_main_twitter', '1002', NEW_TEXT)
test('cizí post se neupravuje, vyjde nový', [:published, nil], [result.status, result.mastodon_id])

section('Dva zdroje na témže účtu')
state = MemoryState.new
published.call(state, 'news_main_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'news_side_twitter', '1001', OLD_TEXT)
test('týž tweet na témže účtu podruhé nevyjde', 'older_version', result.skipped_reason)
state = MemoryState.new
published.call(state, 'news_off_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'news_off_twitter', '1002', NEW_TEXT)
test('zdroj mimo zapnuté pořád vidí vlastní posty', 'm1', result.mastodon_id)

section('Úprava na vlastním účtu')
state = MemoryState.new
published.call(state, 'ministry_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'ministry_twitter', '1002', NEW_TEXT)
test('novější verze upraví vlastní post', [:published, 'm1'], [result.status, result.mastodon_id])
result = run.call(state, 'ministry_twitter', '1000', OLD_TEXT)
test('starší verze se přeskočí', 'older_version', result.skipped_reason)

section('Filtr platí i pro úpravy')
state = MemoryState.new
published.call(state, 'picky_twitter', '1001', OLD_TEXT, 'p1')
result = run.call(state, 'picky_twitter', '1002', NEW_TEXT)
test('úprava se zakázanou frází post neupraví', 'banned_phrase', result.skipped_reason)
state = MemoryState.new
published.call(state, 'ministry_twitter', '1001', OLD_TEXT, 'm1')
result = run.call(state, 'alerts_twitter', '1002', NEW_TEXT)
test('případ @drozd: „úprava“ cizího postu bez klíčového slova nevyjde', 'missing_required_keyword', result.skipped_reason)
state = MemoryState.new
published.call(state, 'alerts_twitter', '1001', "ALERT #{OLD_TEXT}", 'a1')
result = run.call(state, 'alerts_twitter', '1003', "ALERT #{NEW_TEXT}")
test('úprava, která filtrem projde, post upraví', 'a1', result.mastodon_id)

section('Dotaz do databáze')
fake_result = Class.new(Array) { def ntuples = size }
conn = Class.new do
  attr_reader :calls

  define_method(:initialize) { @calls = [] }
  define_method(:exec_params) { |sql, params| @calls << [sql, params]; fake_result.new }
end.new
manager = State::EditBufferManager.new(Struct.new(:conn).new(conn))
manager.find_by_text_hash('ministry', 'abc', source_ids: %w[news_main_twitter news_side_twitter])
manager.find_recent_buffer_entries('ministry', source_ids: %w[news_main_twitter], within_seconds: 60)
test('oba dotazy omezují zdroje', [true, true], conn.calls.map { |sql, _| sql.include?('source_id = ANY(') })
test('seznam zdrojů jde do dotazu jako pole', ['{news_main_twitter,news_side_twitter}', '{news_main_twitter}'],
     conn.calls.map { |_, params| params.find { |p| p.to_s.start_with?('{') } })

puts "\n#{'=' * 60}"
puts "Results: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
