#!/usr/bin/env ruby
# frozen_string_literal: true

# Mapa zpráv (Google News sitemap) místo RSS

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'stringio'
require 'adapters/rss_adapter'
require 'models/post'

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

def posts(xml)
  adapter = Adapters::RssAdapter.new(feed_url: 'https://web.example/sitemap-news.xml')
  adapter.define_singleton_method(:log) { |*, **| nil }
  adapter.define_singleton_method(:fetch_url) { |_url, &block| block.call(StringIO.new(xml.dup)) }
  adapter.fetch_posts
rescue StandardError => e
  e
end

def article(loc, title, date, prefix: 'news')
  title_tag = title && "<#{prefix}:title>#{title}</#{prefix}:title>"
  date_tag = date && "<#{prefix}:publication_date>#{date}</#{prefix}:publication_date>"
  "<url><loc>#{loc}</loc><#{prefix}:news><#{prefix}:publication><#{prefix}:name>Web</#{prefix}:name>" \
    "<#{prefix}:language>cs</#{prefix}:language></#{prefix}:publication>#{date_tag}#{title_tag}</#{prefix}:news></url>"
end

def sitemap(*urls, prefix: 'news')
  '<?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" ' \
    "xmlns:#{prefix}=\"http://www.google.com/schemas/sitemap-news/0.9\">#{urls.join}</urlset>"
end

FIRST = 'https://web.example/novinky/prvni.abc?a=1&amp;b=2'
result = posts(sitemap(article(FIRST, 'Nov&#xFD; &#x161;ampion &amp; pape&#x17E;', '2026-12-22T13:17:00+01:00'),
                       article('https://web.example/druhy', '<![CDATA[Druhý <článek>]]>', '2026-12-21')))
result = [] if result.is_a?(Exception) && puts("  #{result.class}: #{result.message}").nil?

test('oba články', 2, result.size)
test('titulek s entitami', 'Nový šampion & papež', result[0]&.title)
test('adresa článku', 'https://web.example/novinky/prvni.abc?a=1&b=2', result[0]&.url)
test('ID je adresa', result[0]&.url, result[0]&.id)
test('čas vydání i s pásmem', Time.utc(2026, 12, 22, 12, 17), result[0]&.published_at&.to_time&.utc)
test('text zůstane prázdný', '', result[0]&.text.to_s)
test('titulek v CDATA', 'Druhý <článek>', result[1]&.title)
test('datum bez času', [2026, 12, 21], result[1]&.published_at&.to_time&.then { |t| [t.year, t.month, t.day] })

test('jiná předpona jmenného prostoru', ['Titulek'],
     Array(posts(sitemap(article('https://web.example/a', 'Titulek', '2026-12-22', prefix: 'n'), prefix: 'n'))).map { |p| p.title if p.respond_to?(:title) })
test('stránka bez zprávy a zpráva bez titulku se vynechají', ['https://web.example/b'],
     Array(posts(sitemap('<url><loc>https://web.example/o-nas</loc></url>', article('https://web.example/a', nil, '2026-12-22'),
                         article('https://web.example/b', 'B', '2026-12-22')))).map { |p| p.url if p.respond_to?(:url) })
undated = posts(sitemap(article('https://web.example/a', 'A', nil), article('https://web.example/b', 'B', 'nesmysl')))
test('chybějící ani nečitelné datum nevadí', [true, true], Array(undated).map { |p| p.respond_to?(:raw) && p.raw[:undated] })
test('prázdná mapa není chyba', [], posts(sitemap))
test('obyčejná mapa webu se za feed nepovažuje', true,
     posts('<?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"><url><loc>https://web.example/</loc></url></urlset>').is_a?(StandardError))
rss = '<?xml version="1.0"?><rss version="2.0"><channel><title>T</title><link>https://web.example</link><description/>' \
      '<item><title>RSS</title><link>https://web.example/r</link></item></channel></rss>'
test('RSS funguje dál', ['RSS'], Array(posts(rss)).map { |p| p.title if p.respond_to?(:title) })

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
