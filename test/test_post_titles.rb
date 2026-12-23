#!/usr/bin/env ruby
# frozen_string_literal: true

# Titulek nad textem u RSS a YouTube, s nastavením z config/platforms
# Run: ruby test/test_post_titles.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'tmpdir'
require 'fileutils'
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

class NoState
  def method_missing(*, **) = nil
  def respond_to_missing?(*) = true
end

URL = 'https://web.cz/clanek'

# @param extra [String] další nastavení zdroje v YAML
# @return [String] text, jak by šel na Mastodon
def published(title, text, id: 'zb_rss', platform: 'rss', extra: '')
  Dir.mktmpdir do |dir|
    FileUtils.mkdir_p(File.join(dir, 'sources'))
    FileUtils.cp_r(File.expand_path('../config/platforms', __dir__), dir)
    File.write(File.join(dir, 'global.yml'), "scheduling:\n  priority: normal\n")
    File.write(File.join(dir, 'sources', "#{id}.yml"), "id: #{id}\nenabled: true\nplatform: #{platform}\n#{extra}")
    runner = Orchestrator::Runner.new(config_dir: dir, schema: 'zpravobot_test')
    runner.instance_variable_set(:@state_manager, NoState.new)
    runner.instance_variable_set(:@dry_run, true)
    source = Config::SourceConfig.new(Config::ConfigLoader.new(dir).load_source(id))
    post = Post.new(platform: platform, id: '1', url: URL, title: title, text: text, published_at: Time.now,
                    author: Author.new(username: 'zb', full_name: 'zb', url: ''))
    final = nil
    quietly { runner.send(:post_processor).process(post, runner.send(:build_source_config_hash, source), { on_final: ->(t) { final = t } }) }
    final
  end
end

def rules(*patterns)
  "processing:\n  content_replacements:\n" + patterns.map { |p, r| "    - { pattern: #{p.inspect}, replacement: #{r.to_s.inspect}, flags: gi }\n" }.join
end

TEXT = 'Čeští studenti se dočkají návratu oblíbené destinace. Program začne v roce 2027.'

puts '--- Titulek a text ---'
test('RSS', "Erasmus se vrací\n\n#{TEXT}\n\n#{URL}", published('Erasmus se vrací', TEXT))
test('YouTube', "Erasmus se vrací\n\n#{TEXT}\n\n📺 #{URL}", published('Erasmus se vrací', TEXT, id: 'zb_youtube', platform: 'youtube'))
test('bez textu jen titulek', "Erasmus se vrací\n\n#{URL}", published('Erasmus se vrací', ''))
test('entity v titulku', "Funk & soul’s\n\n#{TEXT}\n\n#{URL}", published('Funk &amp; soul&rsquo;s', TEXT))
test('jen text na přání zdroje', "#{TEXT}\n\n#{URL}", published('Erasmus se vrací', TEXT, extra: "content:\n  combine_title_and_content: false\n"))
test('Facebook přes RSS beze změny', "#{TEXT}\n\n#{URL}", published('Erasmus se vrací', TEXT, id: 'zb_facebook'))
long = 'Věta o studentech v Británii. ' * 40
test('nejvýš 500 znaků i s odkazem', [true, true], published('Titulek', long).then { |t| [t.length.between?(400, 500), t.end_with?("Británii.\n\n#{URL}")] })

puts '--- Titulek, který text opakuje ---'
start = 'Soud na severu Ruska v Murmanské oblasti poslal na čtyři roky'
test('useknutý začátek textu', "#{start} do vězení Nora.\n\n#{URL}", published("#{start}...", "#{start} do vězení Nora."))
test('liší se jen pevnou mezerou', "#{start.tr(' ', "\u00a0")} do vězení Nora.\n\n#{URL}", published("#{start}...", "#{start.tr(' ', "\u00a0")} do vězení Nora."))
test('„X Posted“ není titulek', "#{TEXT}\n\n#{URL}", published('Donald Trump Posted', TEXT))

puts '--- Pravidla zdroje ---'
test('smaž vše pod prvním odstavcem', "Titulek\n\nPrvní odstavec.\n\n#{URL}", published('Titulek', "První odstavec.\n\nDruhý odstavec.", extra: rules(['\n\n[\s\S]*$', ''])))
test('smaž vše před první odrážkou', "Titulek\n\n• bod\n\n#{URL}", published('Titulek', 'Úvod • bod', extra: rules(['\A(?!•)([\s\S]*•)', '•'])))
test('mezera místo odkazu nespojí titulek s textem', "Titulek\n\nPopis videa.\n\n#{URL}",
     published('Titulek', '🔗 | Celý rozhovor ZDE: https://dvtv.ink/a Popis videa.', extra: rules(['\s*🔗\s*\|\s*Celý rozhovor ZDE:\s*\S+\s*', ' '])))

puts '--- Patička WordPressu ---'
{
  'Článek Titulek se nejdříve objevil na ROCK&POP .' => 'česky',
  'The post Titulek appeared first on iVELO .' => 'anglicky',
  'The post Titulek first appeared on GPF1 .' => 'anglicky podruhé',
  'Príspevok Titulek zobrazený najskôr SITA.sk .' => 'slovensky'
}.each { |footer, name| test(name, "Titulek\n\n#{TEXT}\n\n#{URL}", published('Titulek', "#{TEXT} #{footer}")) }
test('věta o článku v textu zůstane', "Titulek\n\nČlánek popisuje soud. #{TEXT}\n\n#{URL}", published('Titulek', "Článek popisuje soud. #{TEXT} Článek Titulek se nejdříve objevil na ROCK&POP ."))
test('patička uprostřed není patička', true, published('Titulek', "Článek se nejdříve objevil na webu #{'a pak v novinách ' * 8}konec.").include?('Článek se nejdříve objevil'))

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
