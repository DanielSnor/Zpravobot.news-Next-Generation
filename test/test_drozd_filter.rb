#!/usr/bin/env ruby
# frozen_string_literal: true

# Filtr @drozd: z timeline @mzvcr jen zprávy systému DROZD
#
# Vzorek 375 tweetů @mzvcr (20.2.–9.12.2026): dřívější filtr (drozd, evakuace,
# upozornění, zemětřesení, doporuč, varu…) pustil 25 tweetů a jen 10 z nich
# byly zprávy DROZD. Zbytek byly upoutávky na registraci, soustrast po
# zemětřesení, cestovní doporučení a retweety. Zprávy DROZD vždy začínají
# „DROZD:“, „DROZD |“ nebo „DROZD <země>“.
#
# Run: ruby test/test_drozd_filter.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/errors'
require_relative '../lib/config/config_loader'
require_relative '../lib/processors/pipeline_steps'

puts '=' * 60
puts 'Filtr @drozd (drozd_mzvcr_twitter)'
puts '=' * 60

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

FakePost = Struct.new(:text, :title, :url, :is_reply, :is_thread_post, :is_repost, :is_quote,
                      keyword_init: true)

config_dir = File.expand_path('../config', __dir__)
# Zdroje nejsou v gitu. Kde ostrý zdroj je (server), zkouší se on, jinak kopie jeho filtru.
source = if File.exist?(File.join(config_dir, 'sources/drozd_mzvcr_twitter.yml'))
           Config::ConfigLoader.new(config_dir).send(:load_yaml, 'sources/drozd_mzvcr_twitter.yml')
         else
           { filtering: { banned_phrases: [], skip_replies: true, skip_retweets: false,
                          required_keywords: [{ type: 'regex', pattern: '\A[^\p{L}\p{N}]*DROZD\b', flags: '' }] } }
         end
step = Processors::ContentFilterStep.new
verdict = lambda do |text, **opts|
  post = FakePost.new(text: text, url: 'https://x.com/mzvcr/status/2130703287884173778', **opts)
  step.call(post, source) || 'pass'
end

puts
puts '--- zprávy DROZD projdou ---'
[
  'DROZD | Maledivy MZV ČR upozorňuje na cyklón Kaani, který má ve dnech 10.-12. 12. 2026 zasáhnout celé území Malediv.',
  'DROZD: Írán MZV ČR varuje před cestami do Íránu a vyzývá k opuštění země.',
  'DROZD Kypr V souvislosti s eskalací konfliktu v regionu Blízkého východu doporučujeme občanům…',
  'DROZD Thajsko zavedlo mimořádná opatření na podporu turistů…',
  '📢 DROZD: Řecko MZV upozorňuje všechny návštěvníky Řecka na stávku.'
].each { |t| test(t[0, 40], 'pass', verdict.call(t)) }

puts
puts '--- ostatní tweety MZV neprojdou ---'
[
  '☀️ Chystáte se na dovolenou do zahraničí? 📱Zaregistrujte se do systému DROZD',
  '📢 Aktuální informace pro Čechy na Blízkém východě • Připomínáme registraci v systému DROZD: ➡️ drozd.mzv.gov.cz',
  'Naši občané v zahraničí mohou volat nonstop linku. Sledujte prosím aktuální doporučení a registrujte se v systému DROZD.',
  '“S hlubokým zármutkem sleduji zprávy o ničivém zemětřesení ve Venezuele.',
  '‼️ Změna cestovního doporučení pro Saúdskou Arábii Ministerstvo zahraničních věcí ČR nově varuje před cestami…',
  '❗️ Upozornění pro cestující do Mexika V různých částech země dochází k blokádám silnic.',
  'Šéf české diplomacie dnes na Valném shromáždění OSN zdůraznil…',
  'Drozd zpěvný je pták roku.'
].each { |t| test(t[0, 40], 'missing_required_keyword', verdict.call(t)) }

puts
puts '--- odkaz na drozd.mzv.gov.cz sám nestačí ---'
test('URL s drozd v adrese', 'missing_required_keyword',
     step.call(FakePost.new(text: 'Více informací na webu.', url: 'https://drozd.mzv.gov.cz/'), source) || 'pass')

puts
puts '--- pokračování vlákna ---'
continuation = 'Doporučuje se vyhýbat se shromážděním, sledovat aktuální informace.'
test('bez vydaného začátku neprojde', 'missing_required_keyword',
     verdict.call(continuation, is_reply: true, is_thread_post: true))
inherited = begin
  step.call(FakePost.new(text: continuation, is_reply: true, is_thread_post: true), source,
            thread_parent_published: true) || 'pass'
rescue ArgumentError => e
  "ArgumentError: #{e.message}"
end
test('s vydaným začátkem projde', 'pass', inherited)

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
