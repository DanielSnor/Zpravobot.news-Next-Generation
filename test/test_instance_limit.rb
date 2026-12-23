#!/usr/bin/env ruby
# frozen_string_literal: true

# Limit znaků cizí instance (truncation v konfiguraci zdroje) a dlouhý poslední odstavec s odkazem
# Run: ruby test/test_instance_limit.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'stringio'
require 'tmpdir'
unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end
require_relative '../lib/config/config_loader'
require_relative '../lib/processors/content_processor'
require_relative '../lib/processors/content_filter'
require_relative '../lib/processors/post_processor'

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

def config(truncation: nil, processing: {})
  data = { id: 'zb', platform: 'twitter', source: { handle: 'zb' }, target: {}, formatting: {}, filtering: {}, processing: processing }
  data[:truncation] = truncation if truncation
  Config::SourceConfig.new(data).to_processor_hash(mentions: {})
end

limited = config(truncation: { max_length: 700 })
test('limit ze zdroje se dostane do zpracování', 700, Processors::PostProcessor.content_max_length(limited))
test('zdroj bez limitu', true, Processors::PostProcessor.content_max_length(config) > 0)

processor = Processors::PostProcessor.new(state_manager: nil, config_loader: nil)
sentence = 'Dlouhá věta o tom, co se dnes stalo ve sněmovně. '
text = "Nadpis zprávy\n\n#{sentence * 20}https://web.cz/clanek"
short = processor.trim_text(text, limited)
test('text se vejde do limitu', true, short.length <= 700)
test('nadpis zůstane', true, short.start_with?("Nadpis zprávy\n\nDlouhá věta"))
test('odkaz na konci zůstane', true, short.end_with?(' https://web.cz/clanek'))

own_line = processor.trim_text("Nadpis\n#{sentence * 20}\n\n📖➡️ https://web.cz/clanek", limited)
test('odkaz na vlastním řádku zůstane celý i s ikonou', [true, true], [own_line.length <= 700, own_line.end_with?("\n\n📖➡️ https://web.cz/clanek")])
cta = processor.trim_text("Nadpis\n\n#{sentence * 20}\n\nPodpořte nezávislou žurnalistiku 👉 https://web.cz/clanek", limited)
test('výzva před odkazem zůstane', true, cta.end_with?("\n\nPodpořte nezávislou žurnalistiku 👉 https://web.cz/clanek"))
kept = "Nadpis\n\nKrátký odstavec, za kterým je adresa článku na webu https://web.cz/clanek"
test('krátký text se nezmění', kept, processor.trim_text(kept, limited))

filter = config(processing: { content_replacements: [{ pattern: 'reklama', replacement: 'inzerce', literal: true }] })
replaced = Processors::FormatStep.new.send(:apply_replacements, "Nadpis\n\nDlouhý odstavec, ve kterém je slovo reklama a potom adresa https://web.cz/reklama", nil, filter)
test('náhrada platí i v posledním odstavci, adresa zůstane',
     "Nadpis\n\nDlouhý odstavec, ve kterém je slovo inzerce a potom adresa https://web.cz/reklama", replaced)

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
