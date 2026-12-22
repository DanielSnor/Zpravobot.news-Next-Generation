#!/usr/bin/env ruby
# frozen_string_literal: true

# Test script for UrlProcessor
# Run: ruby test_url_processor.rb

require_relative '../lib/processors/url_processor'

# Helper for colored output
def pass(msg)
  puts "\e[32m✓ #{msg}\e[0m"
end

def fail(msg, expected, got)
  puts "\e[31m✗ #{msg}\e[0m"
  puts "  Expected: #{expected.inspect}"
  puts "  Got:      #{got.inspect}"
end

def test(name, expected, actual)
  if expected == actual
    pass(name)
    true
  else
    fail(name, expected, actual)
    false
  end
end

puts "=" * 60
puts "Testing UrlProcessor"
puts "=" * 60
puts

processor = Processors::UrlProcessor.new

results = []

# ============================================================
# Test 1: Query parameter trimming
# ============================================================
puts "## Query Parameter Trimming"

results << test(
  "Removes utm params",
  "https://example.com/article",
  processor.process_url("https://example.com/article?utm_source=twitter&utm_medium=social")
)

results << test(
  "Removes generic params",
  "https://news.site/story",
  processor.process_url("https://news.site/story?ref=homepage&tracking=123")
)

results << test(
  "Keeps URL without params unchanged",
  "https://example.com/page",
  processor.process_url("https://example.com/page")
)

puts

# ============================================================
# Test 2: No-trim domains (preserve query params)
# ============================================================
puts "## No-Trim Domains"

results << test(
  "Preserves YouTube short URL params",
  "https://youtu.be/abc123%26t=120",
  processor.process_url("https://youtu.be/abc123&t=120")
)

results << test(
  "Preserves Facebook params (encoded)",
  "https://facebook.com/post/123%26ref=share",
  processor.process_url("https://facebook.com/post/123&ref=share")
)

results << test(
  "Preserves bit.ly params (shortener keeps query)",
  "https://bit.ly/abc123?utm_source=x",
  processor.process_url("https://bit.ly/abc123?utm_source=x")
)

results << test(
  "Preserves Instagram params",
  "https://instagram.com/p/xyz%26igshid=abc",
  processor.process_url("https://instagram.com/p/xyz&igshid=abc")
)

puts

# ============================================================
# Test 3: Truncated URL detection
# ============================================================
puts "## Truncated URL Detection"

results << test(
  "Detects URL with ellipsis",
  true,
  processor.has_truncated_url?("Check https://example.com/very/long/path…")
)

results << test(
  "Detects URL with mid-ellipsis",
  true,
  processor.has_truncated_url?("Link: https://example.com/…/page")
)

results << test(
  "No false positive on normal text with ellipsis",
  false,
  processor.has_truncated_url?("This is nice… really nice")
)

results << test(
  "Detects www URL with ellipsis",
  true,
  processor.has_truncated_url?("Go to www.example.c…")
)

puts

# ============================================================
# Test 4: Truncated URL removal
# ============================================================
puts "## Truncated URL Removal"

results << test(
  "Removes truncated URL, keeps ellipsis marker",
  "Check this …",
  processor.remove_truncated_urls("Check this https://example.com/path…")
)

results << test(
  "Handles multiple truncated URLs",
  "Links: … and …",
  processor.remove_truncated_urls("Links: https://a.com/… and https://b.com/…")
)

results << test(
  "Normalizes multiple ellipses",
  "See …",
  processor.remove_truncated_urls("See https://example.com/…/path…")
)

puts

# ============================================================
# Test 5: Incomplete URL at end
# ============================================================
puts "## Incomplete URL at End"

results << test(
  "Detects URL ending with dot",
  true,
  processor.has_incomplete_url_at_end?("Check https://www.instagram.")
)

results << test(
  "Detects very short domain",
  true,
  processor.has_incomplete_url_at_end?("Go to https://www")
)

results << test(
  "Detects incomplete TLD",
  true,
  processor.has_incomplete_url_at_end?("Visit https://example.c")
)

results << test(
  "Detects protocol fragment",
  true,
  processor.has_incomplete_url_at_end?("More at http…")
)

results << test(
  "No false positive on complete URL",
  false,
  processor.has_incomplete_url_at_end?("See https://example.com/page")
)

puts

# ============================================================
# Test 6: Incomplete URL removal
# ============================================================
puts "## Incomplete URL Removal"

results << test(
  "Removes incomplete URL at end",
  "Check this article",
  processor.remove_incomplete_url_from_end("Check this article https://exampl")
)

results << test(
  "Keeps complete URL",
  "Read more https://example.com/article",
  processor.remove_incomplete_url_from_end("Read more https://example.com/article")
)

results << test(
  "Removes protocol fragment",
  "More info at",
  processor.remove_incomplete_url_from_end("More info at http…")
)

puts

# ============================================================
# Test 7: URL deduplication
# ============================================================
puts "## URL Deduplication"

results << test(
  "Removes duplicate URL at end",
  "Check https://example.com/page",
  processor.deduplicate_trailing_urls("Check https://example.com/page\nhttps://example.com/page")
)

results << test(
  "Handles URLs with different query params",
  "See https://example.com/page?a=1",
  processor.deduplicate_trailing_urls("See https://example.com/page?a=1\nhttps://example.com/page?b=2")
)

results << test(
  "Keeps different URLs",
  "Link https://a.com and https://b.com",
  processor.deduplicate_trailing_urls("Link https://a.com and https://b.com")
)

results << test(
  "Handles trailing newline",
  "Check https://example.com",
  processor.deduplicate_trailing_urls("Check https://example.com\n\nhttps://example.com")
)

puts

# ============================================================
# Test 8: Full content processing
# ============================================================
puts "## Full Content Processing"

results << test(
  "Processes URL with utm params in text",
  "Check https://example.com/article for more",
  processor.process_content("Check https://example.com/article?utm_source=x for more")
)

results << test(
  "Removes truncated URL and normalizes",
  "Read more …",
  processor.process_content("Read more https://example.com/very/long…")
)

results << test(
  "Deduplicates and trims in one pass",
  "News: https://news.com/story",
  processor.process_content("News: https://news.com/story?ref=tw\nhttps://news.com/story?ref=fb")
)

results << test(
  "Preserves YouTube URL in content",
  "Watch https://youtu.be/abc%26t=30",
  processor.process_content("Watch https://youtu.be/abc&t=30")
)

puts

# ============================================================
# Test 9: Edge cases
# ============================================================
puts "## Edge Cases"

results << test(
  "Empty string",
  "",
  processor.process_content("")
)

results << test(
  "Nil",
  "",
  processor.process_content(nil)
)

results << test(
  "Text without URLs",
  "Just plain text here",
  processor.process_content("Just plain text here")
)

results << test(
  "URL only",
  "https://example.com/page",
  processor.process_content("https://example.com/page?utm=x")
)

puts

# ============================================================
# Test 10: Domain rewrite (alternative frontends)
# ============================================================
puts "## Domain Rewrite (alternative frontends)"

rewrite_rules = [
  { to: 'youtu.be', domains: ['piped.video', 'yewtu.be', 'inv.nadeko.net', 'invidious.nerdvpn.de'] }
]
rw_processor = Processors::UrlProcessor.new(domain_rewrites: rewrite_rules)

results << test(
  "piped.video/watch?v=ID → youtu.be/watch?v=ID (query preserved)",
  "https://youtu.be/watch?v=dQw4w9WgXcQ",
  rw_processor.process_url("https://piped.video/watch?v=dQw4w9WgXcQ")
)

results << test(
  "piped.video/VIDEO_ID (krátký formát) → youtu.be/VIDEO_ID",
  "https://youtu.be/BKemw5v1vBU",
  rw_processor.process_url("https://piped.video/BKemw5v1vBU")
)

results << test(
  "www.piped.video → youtu.be",
  "https://youtu.be/watch?v=abc123",
  rw_processor.process_url("https://www.piped.video/watch?v=abc123")
)

results << test(
  "yewtu.be → youtu.be",
  "https://youtu.be/watch?v=xyz",
  rw_processor.process_url("https://yewtu.be/watch?v=xyz")
)

results << test(
  "inv.nadeko.net → youtu.be",
  "https://youtu.be/watch?v=abc",
  rw_processor.process_url("https://inv.nadeko.net/watch?v=abc")
)

results << test(
  "invidious.nerdvpn.de → youtu.be",
  "https://youtu.be/watch?v=def",
  rw_processor.process_url("https://invidious.nerdvpn.de/watch?v=def")
)

results << test(
  "Jiná doména se nemění",
  "https://example.com/page",
  rw_processor.process_url("https://example.com/page")
)

results << test(
  "Rewrite funguje i v process_content (text s piped.video URL)",
  "Koukni na https://youtu.be/watch?v=abc123",
  rw_processor.process_content("Koukni na https://piped.video/watch?v=abc123")
)

results << test(
  "Prázdná domain_rewrites = žádná změna",
  "https://piped.video/watch?v=abc",
  processor.process_url("https://piped.video/watch?v=abc")
)

puts

# ============================================================
# Test 11: apply_domain_fixes + trailing slash
# ============================================================
puts "## apply_domain_fixes — trailing slash URL"

fix_processor = Processors::UrlProcessor.new(no_trim_domains: [], domain_rewrites: [])

results << test(
  "URL se trailing slash zůstane po apply_domain_fixes + process_content (chmi.cz případ)",
  "👉 Aktuální výstrahy sledujte na https://vystrahy-cr.chmi.cz/",
  fix_processor.process_content(fix_processor.apply_domain_fixes(
    "👉 Aktuální výstrahy sledujte na vystrahy-cr.chmi.cz/.", ["chmi.cz"]
  ))
)

results << test(
  "URL bez trailing slash projde také",
  "Výstrahy na https://vystrahy-cr.chmi.cz",
  fix_processor.process_content(fix_processor.apply_domain_fixes(
    "Výstrahy na vystrahy-cr.chmi.cz.", ["chmi.cz"]
  ))
)

results << test(
  "URL s cestou projde (https://example.cz/page)",
  "Text https://example.cz/page",
  fix_processor.process_content("Text https://example.cz/page.")
)

puts

# ============================================================
# Addresses without https://
# ============================================================
puts "Addresses without https://"

fb = "\n\nhttps://www.facebook.com/reel/1/"
{
  'bare name' => ["Reportáž na tnlive.sk 🎤#{fb}", "Reportáž na https://tnlive.sk 🎤#{fb}"],
  'in brackets, end of sentence' => ['Opasky? (360tka.sk) Viac: tnlive.sk.', 'Opasky? (https://360tka.sk) Viac: https://tnlive.sk.'],
  'with a path' => ['Lístky donio.sk/nech-zije?id=5&a=1', 'Lístky https://donio.sk/nech-zije?id=5&a=1'],
  'short link' => ['Celý článok bit.ly/4le9fwW', 'Celý článok https://bit.ly/4le9fwW'],
  'www' => ['Vstupenky: www.ballderoesterreicher.cz 🎻', 'Vstupenky: https://www.ballderoesterreicher.cz 🎻'],
  'www after a colon without a space' => ['Web:www.goethe.de/tschechien', 'Web:https://www.goethe.de/tschechien'],
  'subdomain and x.com link' => ["na shop.tnlive.sk\n\nhttps://x.com/a/status/1", "na https://shop.tnlive.sk\n\nhttps://x.com/a/status/1"]
}.each { |name, (from, to)| results << test("linked: #{name}", to, processor.link_bare_addresses(from)) }

{
  'name with a capital letter' => 'Seznam.cz podal žalobu na iDNES.cz a Lupa.cz',
  'article link keeps its preview' => "Píše tnlive.sk\n\nhttps://www.idnes.cz/zpravy/a1",
  'mention' => 'Díky @respekt.cz a @ct24@zpravobot.news',
  'e-mail' => 'Pište na info@tnlive.sk nebo jan.sk@post.cz',
  'missing space after a sentence' => 'To je konec.to nevadí. Koniec.a hotovo',
  'number, abbreviation, file' => 'Cena 3.500 Kč, s.r.o. a v.o.s./a.s., soubor data.json/x, 12.30/13.00',
  'word with diacritics' => 'zvěstník.cz',
  'cut address' => 'Více na tnlive.sk/clanok-o-tom…',
  'longer name' => 'tnlive.sk.example a tnlive.skala',
  'full links' => 'https://www.facebook.com/tnlive.sk/posts/1 https://x.com/www.a.cz'
}.each { |name, text| results << test("untouched: #{name}", text, processor.link_bare_addresses(text)) }

puts

# ============================================================
# Summary
# ============================================================
puts "=" * 60
passed = results.count(true)
total = results.length
puts "Results: #{passed}/#{total} tests passed"
puts "=" * 60

exit(passed == total ? 0 : 1)
