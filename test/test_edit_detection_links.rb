#!/usr/bin/env ruby
# frozen_string_literal: true

# Dva různé posty, které se liší jen odkazem, nejsou původní verze a její úprava.
# Krátký popisek po dlouhém tweetu taky ne (viz poslední oddíl).
#
# Nález 14.12.2026: porovnávaný text se čistil od odkazů, takže post složený
# z odkazu (nebo z téhož krátkého textu a jiného odkazu) vyšel jako „100% similar"
# a přepsal na Mastodonu ten předchozí. Za týden nejméně deset příspěvků,
# mj. dva různé „Aktuálny Shooty" (dennikn) a dva přenosy (giroditalia).
#
# Použití: ruby test/test_edit_detection_links.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'tmpdir'
require 'fileutils'
require 'config/config_loader'
require 'processors/post_processor'
require 'models/post'
require 'models/author'
require 'models/media'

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

# Buffer v paměti se stejným chováním jako EditBufferManager
class MemoryState
  def initialize = @buffer = []
  def published?(*) = false
  def mark_published(*, **) = true
  def mark_updated(*, **) = true
  def log_publish(*, **) = true
  def log_skip(*, **) = true

  def mark_edit_superseded(source_id, post_id)
    @buffer.reject! { |e| e[:source_id] == source_id && e[:post_id] == post_id }
  end

  def add_to_edit_buffer(**entry)
    @buffer << entry
    true
  end

  def find_by_text_hash(username, text_hash, source_ids:)
    scoped(username, source_ids).reverse.find { |e| e[:text_hash] == text_hash }
  end

  def find_recent_buffer_entries(username, source_ids:, within_seconds: 3600)
    scoped(username, source_ids).reverse.first(10)
  end

  private

  def scoped(username, source_ids)
    @buffer.select { |e| e[:username] == username && source_ids.include?(e[:source_id]) }
  end
end

dir = Dir.mktmpdir('edit_links')
at_exit { FileUtils.remove_entry(dir) if File.directory?(dir) }
FileUtils.mkdir_p([File.join(dir, 'sources'), File.join(dir, 'platforms')])
File.write(File.join(dir, 'global.yml'), "mastodon:\n  instance: https://example.test\n")
File.write(File.join(dir, 'platforms/twitter.yml'), "processing:\n  max_length: 2400\n")
File.write(File.join(dir, 'mastodon_accounts.yml'), "news:\n  token: test\n")
%w[news_main_twitter news_side_twitter].each do |id|
  File.write(File.join(dir, "sources/#{id}.yml"),
             "id: #{id}\nenabled: true\nplatform: twitter\nsource:\n  handle: news\ntarget:\n  mastodon_account: news\n")
end
LOADER = Config::ConfigLoader.new(dir)

def build(id, text, card: nil, quote: nil, image: nil)
  media = []
  media << Media.new(type: 'link_card', url: card, title: 'Karta') if card
  media << Media.new(type: 'image', url: image) if image
  Post.new(
    platform: 'twitter', id: id, url: "https://x.com/news/status/#{id}", text: text,
    published_at: Time.now, author: Author.new(username: 'news', full_name: 'News'), media: media,
    is_quote: !quote.nil?, quoted_post: quote && { url: quote, author: 'nekdo' }
  )
end

# První post vyšel jako m1; co se stane s druhým?
# :new = vyjde samostatně, :update = přepíše m1, jinak důvod přeskočení
def outcome(first, second, first_source: 'news_main_twitter', second_source: 'news_main_twitter')
  state = MemoryState.new
  Processors::EditDetectionStep.new(state, true).add_to_buffer(first_source, first, 'm1')
  result = Processors::PostProcessor.new(state_manager: state, config_loader: LOADER, dry_run: true)
                                    .process(second, LOADER.load_source(second_source))
  return result.skipped_reason unless result.status == :published

  result.mastodon_id == 'm1' ? :update : :new
end

section('Jiný odkaz = jiný post')
test('jen odkaz, pokaždé jiný (giroditalia)', :new,
     outcome(build('1001', 'https://x.com/i/broadcasts/2peYdqoypbgVMr'), build('1002', 'https://x.com/i/broadcasts/2aWERWlmAAePvO')))
test('emotikon a jiný odkaz (respekt)', :new,
     outcome(build('1001', '👉 https://rspkt.cz/300013367'), build('1002', '👉 https://rspkt.cz/300013365')))
test('stejný krátký text, jiný odkaz v textu (livesport)', :new,
     outcome(build('1001', 'Postřehy z utkání ⬇️ https://flashsco.re/bou'), build('1002', 'Postřehy z utkání ⬇️ https://flashsco.re/sal')))
test('stejný krátký text, jiný odkaz v kartě (dennikn)', :new,
     outcome(build('1001', 'Aktuálny Shooty', card: 'https://dennikn.sk/5911036/shooty-vykladanie-kariet/'),
             build('1002', 'Aktuálny Shooty', card: 'https://dennikn.sk/5908979/shooty-delirium-2/')))
test('stejný komentář k jiné citaci', :new,
     outcome(build('1001', 'Přesně tak', quote: 'https://x.com/jeden/status/501'),
             build('1002', 'Přesně tak', quote: 'https://x.com/druhy/status/502')))
test('odkazy, které se liší jen parametrem (YouTube)', :new,
     outcome(build('1001', 'Nové video https://www.youtube.com/watch?v=aaa'), build('1002', 'Nové video https://www.youtube.com/watch?v=bbb')))

section('Bez vlastního textu')
test('dva různé obrázky bez textu (f1trollofficial)', :new,
     outcome(build('1001', '', image: 'https://pbs.twimg.com/media/A.jpg'), build('1002', '', image: 'https://pbs.twimg.com/media/B.jpg')))
test('dvě citace bez komentáře (vojtechpecka)', :new,
     outcome(build('1001', '', quote: 'https://x.com/a/status/501'), build('1002', '', quote: 'https://x.com/b/status/502')))
test('dva posty jen s emotikonem', :new, outcome(build('1001', '😎'), build('1002', '😎')))
test('starší verze s textem a nový post jen s odkazem', :new,
     outcome(build('1001', 'Ministr dnes přivítal hosty'), build('1002', 'https://example.org/b')))
test('týž post bez textu přes druhý zdroj účtu podruhé nevyjde', 'older_version',
     outcome(build('1001', '', image: 'https://pbs.twimg.com/media/A.jpg'), build('1001', '', image: 'https://pbs.twimg.com/media/A.jpg'),
             second_source: 'news_side_twitter'))
test('týž post, odkaz se podruhé načetl jinak, podruhé nevyjde', 'older_version',
     outcome(build('1001', 'Aktuálny Shooty https://kratky.example/x'), build('1001', 'Aktuálny Shooty https://dennikn.sk/5911036/'),
             second_source: 'news_side_twitter'))

section('Skutečné úpravy zůstávají úpravami')
LONG = 'Zhruba 70 kulturních organizací vyzvalo premiéra, aby navrhl odvolání ministra'
test('týž text a týž odkaz', :update,
     outcome(build('1001', "#{LONG} https://example.org/a"), build('1002', "#{LONG} https://example.org/a")))
test('doplněný odkaz (posledniskaut)', :update,
     outcome(build('1001', LONG), build('1002', "#{LONG} https://example.org/a")))
test('odebraný odkaz', :update,
     outcome(build('1001', "#{LONG} https://example.org/a https://example.org/b"), build('1002', "#{LONG} https://example.org/a")))
test('opravený překlep a týž odkaz', :update,
     outcome(build('1001', "#{LONG} čtyř miliardy https://example.org/a"), build('1002', "#{LONG} čtyři miliardy https://example.org/a")))
test('opravený text i odkaz', :update,
     outcome(build('1001', "#{LONG} kultůry https://example.org/a"), build('1002', "#{LONG} kultury https://example.org/b")))
test('odkaz zapsaný jinak je pořád týž', :update,
     outcome(build('1001', "#{LONG} http://www.example.org/a/"), build('1002', "#{LONG} https://example.org/a?utm_source=tw#x")))
test('t.co má každý tweet jiné, nic neříká', :update,
     outcome(build('1001', "#{LONG} https://t.co/abc"), build('1002', "#{LONG} https://t.co/xyz")))
test('týž komentář k téže citaci', :update,
     outcome(build('1001', 'Přesně tak', quote: 'https://x.com/jeden/status/501'),
             build('1002', 'Přesně tak', quote: 'https://nitter.net/jeden/status/501#m')))

# Nález 14.12.2026 (ron_eisele): po dlouhém tweetu přijde k další fotce krátký
# popisek se stejnými slovy. Kratší text je v delším celý obsažený, takže vyšel
# jako úprava a dlouhý tweet přepsal.
section('Krátký popisek po dlouhém tweetu')
CAPTION = '15 December 1960. 09.11.00 UTC/GMT. Launch of Pioneer P-31.'
STORY = '15 December 1960. 09.11.00 UTC/GMT. Launch of Pioneer P-31 (Atlas-Able 5B or Pioneer Z) from Cape Canaveral. ' \
        'The American lunar orbiter probe was lost when the rocket exploded 68 seconds after launch at an altitude of 13 km.'
test('popisek dlouhý tweet nepřepíše', :new, outcome(build('1001', STORY), build('1002', CAPTION)))
test('ani dlouhý tweet nepřepíše popisek', :new, outcome(build('1001', CAPTION), build('1002', STORY)))
test('kousek pod hranicí 60 % délky', :new, outcome(build('1001', 'aaaa bbbb cc dddd ee'), build('1002', 'aaaa bbbb c')))
test('přesně 60 % délky je ještě úprava', :update, outcome(build('1001', 'aaaa bbbb cc dddd ee'), build('1002', 'aaaa bbbb cc')))
test('odkaz se do délky nepočítá', :update,
     outcome(build('1001', CAPTION), build('1002', "#{CAPTION} https://example.org/#{'a' * 200}")))

puts "\n#{'=' * 60}"
puts "Results: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
