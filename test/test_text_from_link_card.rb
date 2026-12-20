#!/usr/bin/env ruby
# frozen_string_literal: true

# processing.text_from_link_card: the link card title replaces a generic post text
# Run: ruby test/test_text_from_link_card.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'processors/post_processor'
require 'models/post'
require 'models/media'

$passed = 0
$failed = 0

def test(name, expected, actual)
  ok = expected == actual
  ok ? $passed += 1 : $failed += 1
  puts "  #{ok ? "\e[32m✓\e[0m" : "\e[31m✗\e[0m"} #{name}"
  puts "    Expected: #{expected.inspect}\n    Actual:   #{actual.inspect}" unless ok
end

Post_ = Struct.new(:text, :media)
ON = { processing: { text_from_link_card: true } }.freeze
card = ->(title) { Media.new(type: :link_card, url: 'https://dennikn.sk/1/', title: title) }

def apply(post, config)
  processor = Processors::PostProcessor.allocate
  processor.send(:use_link_card_title, post, config) if processor.respond_to?(:use_link_card_title, true)
  post.text
end

test 'generic text is replaced by the card title', 'Danglár: Spoločenská zmluva',
     apply(Post_.new('Aktuálny Danglár', [card.call('Danglár: Spoločenská zmluva')]), ON)
test 'without a card the text stays', 'Aktuálny Danglár',
     apply(Post_.new('Aktuálny Danglár', []), ON)
test 'card without a title: text stays', 'Aktuálny Danglár',
     apply(Post_.new('Aktuálny Danglár', [card.call(' ')]), ON)
test 'off by default', 'Aktuálny Danglár',
     apply(Post_.new('Aktuálny Danglár', [card.call('Iný názov')]), { processing: {} })

puts "\nPassed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
