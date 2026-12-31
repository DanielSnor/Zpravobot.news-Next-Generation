#!/usr/bin/env ruby
# frozen_string_literal: true

# Radbot ve zkušebním provozu: ohlašuje velké události z Radaru přes @titulka,
# jen pro jeho sledující. Bez --send nic neodesílá, jen zapisuje, co by poslal.
#
# Čte hotový radar.json a data.json z buildu katalogu, databázi nepotřebuje.
# Zapisuje dvě varianty hranice vedle sebe (VARIANTS), odesílá se jen první.
#
# Usage:
#   ruby bin/radbot.rb --catalog tmp/catalog --out logs/radbot          # jen zápis
#   ruby bin/radbot.rb --send --story-url https://…/2905-test/titulka/#zprava-
#   … --cards                          karta z Titulky místo z článku; --story-url musí vést na Titulku,
#                                      nahrává se přes TITULKA_USERNAME + TITULKA_PASSWORD, když míří
#                                      na TITULKA_URL, přes SURFER_TEST_*, když míří pod SURFER_TEST_URL; jinam ne
#   … --first-run                      dovolí --send i bez stav.json (jinak by po přesunu ohlásil vše znovu)
#     logs/radbot/stav.json          co už bylo ohlášeno
#     logs/radbot/<varianta>.jsonl   jedno rozhodnutí na řádek

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'fileutils'
require 'json'
require 'optparse'
require 'time'
require 'catalog/radar/announcer'
require 'catalog/radar/beta_sender'
require 'catalog/titulka/cards'

VARIANTS = {
  '10-za-6h' => { publishers: 10, hours: 6 },   # schválená podoba
  '8-za-24h' => { publishers: 8, hours: 24 }    # hranice velké karty v Radaru
}.freeze
MAX_AGE = 2 * 3600 # starší radar.json = build selhal, nerozhodovat z něj

options = { catalog: 'tmp/catalog', out: 'logs/radbot', story_url: Catalog::Radar::Announcer::STORY_URL, send: false, cards: false, first: false }
OptionParser.new do |o|
  o.on('--catalog DIR', 'Složka s radar.json a data.json') { |v| options[:catalog] = v }
  o.on('--out DIR', 'Kam zapisovat rozhodnutí a stav') { |v| options[:out] = v }
  o.on('--story-url URL', 'Začátek odkazu na kauzu, přidá se značka článku') { |v| options[:story_url] = v }
  o.on('--cards', 'Karta příspěvku z Titulky') { options[:cards] = true }
  o.on('--first-run', 'Odesílat i bez předchozího stavu') { options[:first] = true }
  o.on('--send', 'Odesílat přes @titulka, jen pro sledující') { options[:send] = true }
end.parse!

read = ->(path) { JSON.parse(File.read(path, encoding: 'UTF-8')) }
radar = read.call(File.join(options[:catalog], 'radar.json'))
now = Time.now
abort "radar.json je z #{Time.at(radar['generated_at'])}, nerozhoduji" if now.to_i - radar['generated_at'] > MAX_AGE

accounts = read.call(File.join(options[:catalog], 'data.json'))
names = accounts.to_h { |a| [(a['username'] || a['id']).to_s.downcase, a['display_name'].to_s] }.reject { |_, n| n.empty? }

FileUtils.mkdir_p(options[:out])
state_path = File.join(options[:out], 'stav.json')
if options[:send] && !options[:first] && !File.exist?(state_path)
  abort "Chybí #{state_path}: nevím, co už bylo ohlášeno. Přenést ho z minulého provozu, nebo --first-run"
end
state = File.exist?(state_path) ? read.call(state_path) : {}

# Přes dočasný soubor: useknutý stav by znamenal ohlásit všechno znovu
save = lambda do
  File.write("#{state_path}.tmp", JSON.generate(state))
  File.rename("#{state_path}.tmp", state_path)
end

if options[:cards]
  titulka, story = options[:story_url].split('#')
  abort '--cards potřebuje --story-url s adresou Titulky (…/#zprava-)' unless story == 'zprava-' && titulka.end_with?('/')
  # Heslo jednoho webu nesmí na druhý
  under = ->(name) { (url = ENV["#{name}_URL"].to_s.chomp('/')) && !url.empty? && titulka.start_with?("#{url}/") }
  own = %w[TITULKA SURFER_TEST].find(&under) or abort "--cards: k #{titulka} neznám přihlášení (TITULKA_URL, SURFER_TEST_URL)"
  cards = Catalog::Titulka::Cards.new(titulka, user: ENV["#{own}_USERNAME"], password: ENV["#{own}_PASSWORD"])
end
sender = options[:send] ? Catalog::Radar::BetaSender.from_config : nil

VARIANTS.each_with_index do |(variant, limits), i|
  announcer = Catalog::Radar::Announcer.new(radar: radar, names: names, state: state[variant] || {}, now: now,
                                            story_url: options[:story_url], sender: i.zero? ? sender : nil, cards: cards,
                                            saved: ->(current) { state[variant] = current; save.call }, **limits)
  found = announcer.call
  state[variant] = announcer.state
  save.call
  File.open(File.join(options[:out], "#{variant}.jsonl"), 'a') { |f| found.each { |d| f.puts JSON.generate(d) } }
  puts "[#{now.strftime('%F %T')}] #{variant}: #{found.map { |d| d['card_failed'] ? "#{d['what']} bez karty" : d['what'] }.tally.map { |k, n| "#{k} #{n}" }.join(', ').then { |s| s.empty? ? 'nic' : s }}"
end
