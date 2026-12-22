#!/usr/bin/env ruby
# frozen_string_literal: true

# Zařazení nového bota do seznamů @zpravobot: jazyk a platforma se odvodí,
# téma se jen ověří. Pojistka proti překlepu v názvu seznamu, který by bota
# potichu nechal bez seznamu.
#
# Použití: ruby test/test_account_lists.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'utils/account_lists'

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

puts "\n--- titles ---"
test 'jazyk + platforma + téma', ['czech', '! 𝕏', 'football', 'ice hockey'],
     AccountLists.titles(lang: 'cs', platform: 'twitter', topics: ['football', 'ice hockey'])
test 'anglický účet', ['english', '! 𝕏', 'the rest of sport'],
     AccountLists.titles(lang: 'en', platform: 'twitter', topics: ['the rest of sport'])
test 'slovenský RSS bot', ['slovak', '!📙📗', 'news & media'],
     AccountLists.titles(lang: 'sk', platform: 'rss', topics: ['news & media'])
test 'Threads má vlastní seznam', ['czech', '! 🧵'], AccountLists.titles(lang: 'cs', platform: 'threads')
test 'bez platformy jen jazyk a téma', ['czech', 'technology'],
     AccountLists.titles(lang: 'cs', topics: ['technology'])
test 'duplicitní téma se sloučí', ['czech', 'football'],
     AccountLists.titles(lang: 'cs', topics: ['football', ' football '])

puts "\n--- problems ---"
test 'platný vstup nemá problémy', [],
     AccountLists.problems(lang: 'cs', platform: 'rss', topics: ['education, history, nature & science'])
test 'překlep v tématu se ohlásí', 1,
     AccountLists.problems(lang: 'cs', topics: ['footbal']).size
test 'neznámá platforma se ohlásí', 1,
     AccountLists.problems(lang: 'cs', platform: 'mastodon').size
test 'neznámý jazyk se ohlásí', 1,
     AccountLists.problems(lang: 'de').size
test 'titulek s mezerou na konci projde', [],
     AccountLists.problems(lang: 'cs', topics: ['education, history, nature & science '])

puts "\n#{$passed} prošlo, #{$failed} selhalo"
exit($failed.zero? ? 0 : 1)
