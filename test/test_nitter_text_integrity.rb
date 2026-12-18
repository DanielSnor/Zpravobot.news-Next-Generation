#!/usr/bin/env ruby
# frozen_string_literal: true

# A long tweet from Nitter must keep its paragraphs and its link
# Run: ruby test/test_nitter_text_integrity.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/processors/url_processor'
require_relative '../lib/processors/content_processor'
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

def section(title)
  puts
  puts "--- #{title} ---"
end

ADAPTER = Adapters::TwitterAdapter.new(handle: 'chmuchmi', nitter_instance: 'http://nitter.test')

def extract(body)
  ADAPTER.send(:extract_text_from_html, %(<div class="tweet-content media-body" dir="auto">#{body}</div>))
end

# =============================================================================
section 'parser: link text shortened by Nitter'

test 'scheme-less link becomes the full href',
     'Více na https://vystrahy-cr.chmi.cz/',
     extract('Více na <a href="https://vystrahy-cr.chmi.cz/">vystrahy-cr.chmi.cz/</a>')
test 'www. dropped from the link text',
     'https://www.example.cz/a',
     extract('<a href="https://www.example.cz/a">example.cz/a</a>')
test 'cut link becomes the full href',
     'https://example.cz/very/long/article',
     extract('<a href="https://example.cz/very/long/article">example.cz/very/lon…</a>')
test 'hashtag link keeps its text',
     '#počasí',
     extract('<a href="/search?q=%23po%C4%8Das%C3%AD">#počasí</a>')
test 'link with its own words keeps them',
     'tady',
     extract('<a href="https://example.cz/">tady</a>')

# =============================================================================
section 'truncation indicator: Nitter text is complete'

PROCESSOR = Processors::PostProcessor.allocate
CONFIG = { platform: 'twitter', processing: {} }.freeze
LONG = "#{'a' * 280} bez tečky"
FakePost = Struct.new(:raw)

%w[nitter nitter_html].each do |source|
  post = FakePost.new({ source: source })
  test "#{source}: no ellipsis", LONG, PROCESSOR.send(:mark_source_truncation, LONG, post, CONFIG)
  test "#{source}: no forced read-more", nil, post.raw[:force_read_more]
end
%w[syndication ifttt].each do |source|
  test "#{source}: ellipsis stays", "#{LONG}…",
       PROCESSOR.send(:mark_source_truncation, LONG, FakePost.new({ source: source }), CONFIG)
end

# =============================================================================
section 'URL cleanup keeps paragraphs'

URLS = Processors::UrlProcessor.new

test 'cut URL removed, paragraphs kept',
     "Nadpis\n\nPrvní odstavec.\n\nVíce na …",
     URLS.process_content("Nadpis\n\nPrvní odstavec.\n\nVíce na https://example.cz/…")
test 'cut URL on its own line in the middle',
     "Nadpis\n…\nKonec.",
     URLS.process_content("Nadpis  \nhttps://example.cz/a…  \nKonec.")
test 'paragraph starting with an ellipsis stays separate',
     "Konec.\n\n…a pokračování.",
     URLS.process_content("Konec.\n\n…a pokračování.")

# =============================================================================
section 'the whole path: parser → indicator → URL step'

body = "VÝSTRAHA\n\n#{'Bude foukat silný vítr. ' * 14}\n\nVíce na " \
       '<a href="https://vystrahy-cr.chmi.cz/">vystrahy-cr.chmi.cz/</a>'
html = %(<div class="main-tweet"><div class="tweet-content media-body" dir="auto">#{body}</div></div>)
post = ADAPTER.send(:parse_main_tweet_from_html, html, '1', 'chmuchmi')
text = PROCESSOR.send(:mark_source_truncation, post.text, post, CONFIG)
text = URLS.process_content(URLS.apply_domain_fixes(text, ['chmi.cz']))

test 'paragraphs kept', 4, text.count("\n")
test 'ends with the link', true, text.end_with?("Více na https://vystrahy-cr.chmi.cz/")

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
