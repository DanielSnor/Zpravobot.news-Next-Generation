#!/usr/bin/env ruby
# frozen_string_literal: true

# Jazyk postu: co engine pozná, kdy mlčí a co z toho dostane Mastodon
# Run: ruby test/test_post_language.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end
require 'time'
require_relative '../lib/orchestrator'
require_relative '../lib/utils/post_language'

$passed = 0
$failed = 0

def check(name, expected)
  actual = yield
  if actual == expected
    $passed += 1
    puts "  \e[32m✓\e[0m #{name}"
  else
    $failed += 1
    puts "  \e[31m✗\e[0m #{name}\n    čekáno: #{expected.inspect}\n    je:     #{actual.inspect}"
  end
rescue StandardError => e
  $failed += 1
  puts "  \e[31m✗\e[0m #{name}: #{e.class} #{e.message}"
end

def guess(text, home: 'cs') = Utils::PostLanguage.guess(text, home: home)

puts "\nPozná"
{
  'en' => 'Ukrainians built replicas of key elements of the bridge to test their weapons.',
  'de' => 'Unbekannte haben einen Brandsatz in ein Geschäft geworfen, das Gegenstände aus Israel verkauft.',
  'fr' => "Certains disent que ce n'est pas notre guerre. Je suis en Ukraine pour trois jours.",
  'es' => 'El conflicto vasco está activo. Mientras escribe una carta a su hermano ausente, el país se prepara para lo peor.',
  'pl' => 'Po 14 latach nasza misja wraca do Damaszku. Polska przeszła drogę, którą dziś może pomóc przejść Syrii.',
  'uk' => "Пам'ятаєте зустріч у 2019 році? Саме цього дня він вирішив напасти.",
  'ru' => 'Как один фейк может изменить историю и привести к реальным трагедиям. Это логика.',
  'he' => 'זו הייתה המיליציה החמושה ביותר במזרח התיכון',
  'ja' => '悪いことしたら跳ね返ってくる、伝説の映像です',
  'zh' => '极客圈这两天直接炸锅了上刚冒出一个开源项目'
}.each { |language, text| check(language, language) { guess(text) } }
{
  'cizí text s českými jmény' => 'The match of Jiří Novák and Petra Dvořáková was the best of the season and we want more of them.',
  'co-host a ten nejsou česká slova' => 'The co-host of the show has been here for ten years and we are proud of all that he did.',
  'dlouhý cizí text s jedním českým slovem' => 'This is the story of a woman who was in the city when the war began and what she did for all of them with svíčková on the table.'
}.each { |name, text| check(name, 'en') { guess(text) } }
check('jedno české slovo u zdroje v angličtině nevadí', 'en') { guess('The band is on the road and we are playing na Moravě for the first time.', home: 'en') }
check('zkratky měn a čísla nejsou česká slova', nil) { guess('GDP per capita: Guyana $39k Uruguay $27k Panama $21k Chile $18k', home: 'en') }
check('čeština u zdroje v angličtině', 'cs') { guess('Přes 200 investorů na streamu! Chcete mít kontext k dění na trzích? Tak se přidejte', home: 'en') }

puts "\nMlčí"
{
  'čeština' => 'Mezi Ruskem a Ukrajinou začalo ve středu večer příměří, které má trvat 48 hodin.',
  'čeština bez diakritiky' => 'Podle me by obecne melo jit oboje, respektovat rozhodnuti lidi a vnimat jejich situace',
  'slovenština' => 'Medzi Ruskom a Ukrajinou začalo v stredu platiť prvé z troch krátkodobých prímerí.',
  'krátký výkřik' => 'What a goal!',
  'česká věta s anglickým názvem' => 'Dnes hrajeme The House of the Rising Sun a taky The End od The Doors, přijďte.',
  'krátká česká zpráva s dlouhým názvem' => 'Dua Lipa vydala singl The End of the World as We Know It. Poslouchejte na Spotify.',
  'krátká zpráva s otázkou v názvu' => 'Vyšlo album What Is It All For? Poslouchejte na Spotify.',
  'česká zpráva s německým názvem' => 'Die Toten Hosen vydávají album Alles aus Liebe und noch mehr. Turné startuje v Praze.',
  'česká poznámka a cizí text za >' => "Stojí za přečtení\n> This is what the world looks like when the war is over and we are not there.",
  'bulharština' => 'Това е една много дълга и интересна история за България',
  'jen odkaz a zmínky' => '@the_and_of https://example.com/this/is/the/and/of #the #and #of',
  'prázdný text' => nil
}.each { |name, text| check(name, nil) { guess(text) } }

puts "\nCesta až na Mastodon"
class LanguagePublisher < Publishers::MastodonPublisher
  attr_reader :sent
  def initialize = super(instance_url: 'https://example.com', access_token: 'x')

  def api_post(_path, params, **)
    @sent = params
    Struct.new(:code, :body).new('200', '{"id":"1","url":"https://example.com/1"}')
  end
end

SOURCE = { id: 'zkouska', platform: 'twitter', target: { mastodon_account: 'x' }, formatting: {}, processing: {} }.freeze

def sent_language(text, title: nil, platform: 'twitter', language: nil)
  publisher = LanguagePublisher.new
  processor = Processors::PostProcessor.new(state_manager: Object.new, config_loader: Object.new)
  processor.define_singleton_method(:get_publisher) { |_| publisher }
  processor.define_singleton_method(:prepare_media) { |_, body, *, **| [body, []] }
  config = Config::SourceConfig.new(SOURCE.merge(platform: platform, language: language)).to_processor_hash(mentions: {})
  post = Post.new(platform: platform, id: '1', url: 'https://example.com/p', title: title, text: text, published_at: Time.now, author: nil)
  result = processor.send(:publish_post, "Tomáš Novák 𝕏🔁 @nekdo:\n#{text}", post, config)
  raise result[:error].to_s unless result[:success]

  publisher.sent.fetch(:language, :neposlán)
end

ENGLISH = 'This is the text of a man who was in the city when the war began.'
check('cizí post má svůj jazyk', 'en') { sent_language(ENGLISH) }
check('českému se jazyk neposílá', :neposlán) { sent_language('Tohle je obyčejná česká věta, která se nemá měnit.') }
check('rozhoduje i titulek článku', 'en') { sent_language('It was the first of them.', title: 'What we know about the attack on the city', platform: 'rss') }
check('jazyk zdroje dojde z nastavení až k rozpoznávání', 'cs') { sent_language('Tohle je obyčejná česká věta, která se nemá měnit.', language: 'en') }

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
