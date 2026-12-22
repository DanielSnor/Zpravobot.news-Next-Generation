#!/usr/bin/env ruby
# frozen_string_literal: true

# Dva zdroje čtou týž účet na X (@chmuchmi, @mzvcr): bot na všechno a bot na
# vyfiltrovanou část. Každý z nich si stránku z Nitteru stahoval sám, takže se
# totéž stahovalo dvakrát za běh. Stažená stránka se teď krátce drží v procesu
# a druhý zdroj ji použije. Chyby se nedrží, opakování jde dál na Nitter.
#
# Použití: ruby test/test_twitter_response_cache.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'adapters/twitter_adapter'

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

FakeResponse = Struct.new(:code, :body, :headers) do
  def [](k) = headers[k.to_s.downcase]
  def message = 'fake'
end

RSS = '<?xml version="1.0"?><rss version="2.0"><channel><title>t</title></channel></rss>'

$calls = []
$status = 200
HttpClient.define_singleton_method(:get) do |url, **_opts|
  $calls << url
  FakeResponse.new($status.to_s, RSS.dup, { 'min-id' => '' })
end

def adapter(handle)
  Adapters::TwitterAdapter.new(handle: handle, nitter_instance: 'http://nitter.test')
end

def reset!(status = 200)
  Adapters::TwitterAdapter.clear_response_cache
  $calls.clear
  $status = status
end

puts "\n--- timeline ---"
reset!
adapter('chmuchmi').fetch_timeline(max_pages: 1)
adapter('chmuchmi').fetch_timeline(max_pages: 1)
test 'týž účet ve dvou zdrojích se stáhne jednou', 1, $calls.size

reset!
adapter('chmuchmi').fetch_timeline(max_pages: 1)
adapter('mzvcr').fetch_timeline(max_pages: 1)
test 'různé účty se stahují zvlášť', 2, $calls.size

reset!
adapter('ChmuChmi').fetch_timeline(max_pages: 1)
adapter('@chmuchmi').fetch_timeline(max_pages: 1)
test 'velikost písmen a @ nevadí', 1, $calls.size

puts "\n--- chyby ---"
reset!(500)
2.times { begin; adapter('chmuchmi').fetch_timeline(max_pages: 1); rescue Adapters::TwitterAdapter::FeedError; end }
test 'chyba se nedrží, další pokus jde na Nitter', 2, $calls.size

puts "\n--- HTML jednoho tweetu ---"
reset!
2.times { adapter('mzvcr').send(:fetch_html_page, 'http://nitter.test/mzvcr/status/1') }
test 'stránka tweetu se stáhne jednou', 1, $calls.size
adapter('mzvcr').send(:fetch_html_page, 'http://nitter.test/mzvcr/status/2')
test 'jiný tweet se stáhne zvlášť', 2, $calls.size

puts "\n--- stáří ---"
reset!
adapter('chmuchmi').fetch_timeline(max_pages: 1)
cache = Adapters::TwitterAdapter.instance_variable_get(:@response_cache)
cache.transform_values! { |(_at, r)| [Time.now - Adapters::TwitterAdapter::RESPONSE_CACHE_TTL - 1, r] }
adapter('chmuchmi').fetch_timeline(max_pages: 1)
test 'po vypršení se stáhne znovu', 2, $calls.size

puts "\n#{$passed} prošlo, #{$failed} selhalo"
exit($failed.zero? ? 0 : 1)
