#!/usr/bin/env ruby
# frozen_string_literal: true

# A quoted tweet is written out in full, with working links
# Run: ruby test/test_quoted_tweet.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/formatters/twitter_formatter'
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

adapter = Adapters::TwitterAdapter.new(handle: 'u', nitter_instance: 'http://nitter.test')

quoted = 'První odstavec, @nekdo.' \
         "\n\nDruhý: <a href=\"https://example.cz/velmi/dlouhy/clanek\">example.cz/velmi/dlo…</a>" \
         "\n<a href=\"https://example.org/\">example.org/</a>"
html = <<~HTML
  <div class="main-tweet"><div class="tweet-content media-body" dir="auto">Můj komentář.</div>
  <div class="quote quote-big"><a class="quote-link" href="/autor/status/99#m"></a>
  <div class="tweet-name-row"><a class="fullname" href="/autor" title="Jan &amp; syn">Jan &amp; syn</a><a class="username" href="/autor">@autor</a></div>
  <div class="quote-text" dir="auto">#{quoted}</div></div></div>
HTML

post = adapter.send(:parse_main_tweet_from_html, html, '1', 'u')
test 'own comment stays own', 'Můj komentář.', post.text
test 'quoted url is complete', 'https://x.com/autor/status/99', post.quoted_post[:url]
test 'quoted text keeps paragraphs and full links',
     "První odstavec, @nekdo.\n\nDruhý: https://example.cz/velmi/dlouhy/clanek\nhttps://example.org/",
     post.quoted_post[:text]

test 'quoted author name', 'Jan & syn', post.quoted_post[:author_name]

out = Formatters::TwitterFormatter.new(source_name: 'Zdroj').format(post)
test 'quote block in the post',
     "Zdroj 𝕏💬:\n\nMůj komentář.\n\n↪️ Jan & syn (@autor@twitter.com):\n„První odstavec, @nekdo@twitter.com.\n\n" \
     "Druhý: https://example.cz/velmi/dlouhy/clanek\nhttps://example.org/“\n\nhttps://x.com/u/status/1",
     out
test 'switched off per source: no block', false,
     Formatters::TwitterFormatter.new(source_name: 'Zdroj', include_quoted_text: false).format(post).include?('↪️')

# A 500-character bot: the quotation is shortened, the comment and the link are not
processor = Processors::PostProcessor.new(state_manager: nil, config_loader: nil)
config = { platform: 'twitter', formatting: {}, processing: {}, truncation: { max_length: 500 } }
comment = 'Vlastní komentář, který musí zůstat celý. ' * 3
text = "Zdroj 𝕏💬:\n\n#{comment.strip}\n\n↪️ Autor (@autor@twitter.com):\n„#{'Citovaná věta. ' * 60}“\n\nhttps://x.com/u/status/1"
short = processor.send(:process_content, text, config)
test '500 chars: fits', true, short.length <= 500
test '500 chars: comment whole', true, short.include?(comment.strip)
test '500 chars: link at the end', true, short.end_with?("\n\nhttps://x.com/u/status/1")
test '500 chars: a piece of the quotation remains', true, short.include?("\n„Citovaná věta.") && short.include?("“\n\nhttps")

long = "Zdroj 𝕏💬:\n\n#{'x' * 400}\n\n↪️ Autor (@autor@twitter.com):\n„#{'Citace. ' * 30}“\n\nhttps://x.com/u/status/1"
tight = processor.send(:process_content, long, config)
test 'no room: quotation dropped, its author stays', true,
     tight.include?("↪️ Autor (@autor@twitter.com)\n") && !tight.include?('„')

full = long.sub('x' * 400, 'x' * 440)
gone = processor.send(:trim_quote, full, 500)
test 'not even the author fits: the whole quotation goes', "Zdroj 𝕏💬:\n\n#{'x' * 440}\n\nhttps://x.com/u/status/1", gone

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
