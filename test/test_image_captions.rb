#!/usr/bin/env ruby
# frozen_string_literal: true

# Popisky obrázků, které má web ve feedu
# Run: ruby test/test_image_captions.rb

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
require 'stringio'
require_relative '../lib/orchestrator'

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

class OfflineRss < Adapters::RssAdapter
  def initialize(xml) = (@xml = xml; super(feed_url: 'https://web.cz/rss'))
  def fetch_url(_url) = yield(StringIO.new(@xml))
end

def rss_post(item, title: 'Srbsko má kandidáta na premiéra')
  OfflineRss.new(<<~XML).fetch_posts.first
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/" xmlns:content="http://purl.org/rss/1.0/modules/content/">
    <channel><title>Web</title><link>https://web.cz</link><description>x</description>
    <item><title>#{title}</title><link>https://web.cz/clanek</link><guid>c1</guid>
    <pubDate>Wed, 23 Dec 2026 19:52:00 GMT</pubDate>#{item}</item></channel></rss>
  XML
end

def alt(item, **options) = rss_post(item, **options).media.first&.alt_text

CONTENT = '<media:content url="https://web.cz/foto/parlament.jpg" type="image/jpeg"'
PERSON = 'Volodymyr Zelenskyj (19. listopadu 2026)'

puts "\nPopisek ve feedu"
check('uvnitř media:content', PERSON) { alt("#{CONTENT}><media:description>#{PERSON}</media:description></media:content>") }
check('vedle media:content', PERSON) { alt("#{CONTENT}/><media:description>#{PERSON}</media:description>") }
check('obrázek v enclosure', PERSON) do
  alt("<enclosure url=\"https://web.cz/foto/parlament.jpg\" length=\"0\" type=\"image/jpeg\"/>#{CONTENT}><media:description>#{PERSON}</media:description></media:content>")
end
check('prázdný popisek nahradí titulek obrázku', 'Název vychází ze slov spojených s bydlením.') do
  alt("#{CONTENT}><media:title>Název vychází ze slov spojených s bydlením.</media:title><media:description></media:description></media:content>")
end
check('samotný titulek obrázku popiskem není', '') { alt("#{CONTENT}><media:title>Vládu povede bankéř</media:title></media:content>") }
check('bez popisku', '') { alt("#{CONTENT}/>") }
check('popisek jiného obrázku se nepoužije', '') do
  alt("#{CONTENT}/><description><![CDATA[<img src=\"https://web.cz/foto/reklama.jpg\" alt=\"Nový vůz na náměstí\"> Text]]></description>")
end

puts "\nObrázek v textu článku"
IN_HTML = '<content:encoded><![CDATA[<p><img class="x" src="https://web.cz/up/%s" alt="Josef Chuchma. Foto: &#268;T"> Text</p>]]></content:encoded>'
check('jiná velikost téhož obrázku', 'Josef Chuchma. Foto: ČT') { alt("<media:content url=\"https://web.cz/up/chuchma-scaled.jpg?w=5\" medium=\"image\"/>#{format(IN_HTML, 'chuchma-1200x800.jpg')}") }
check('jiný obrázek', '') { alt("<media:content url=\"https://web.cz/up/budova.jpg\" medium=\"image\"/>#{format(IN_HTML, 'chuchma.jpg')}") }
check('v postu obrázek není', nil) { alt(format(IN_HTML, 'chuchma.jpg')) }

puts "\nPopisek jen v článku"
class ArticleFetcher < Utils::OgpFetcher
  attr_reader :urls
  def initialize(html) = (@html = html; @urls = [])
  def fetch_html_partial(url, **) = (@urls << url; @html.is_a?(Exception) ? raise(@html) : @html)
end

ARTICLE = "<html><head><meta charset=\"utf-8\"></head><img src=\"/foto/parlament-800x600.jpg\" alt=\"#{PERSON}\"></html>".b

# @return [Array(String, Integer)] popisek a počet stažených stránek
def from_article(html, item: "#{CONTENT}/>", on: true, dry_run: false)
  fetcher = ArticleFetcher.new(html)
  step = Processors::MediaEnrichmentStep.new(nil, dry_run: dry_run)
  step.define_singleton_method(:article_fetcher) { fetcher }
  post = rss_post(item)
  step.add_previews(post, 'x', '', { processing: { caption_from_article: on } })
  [post.media.first&.alt_text, fetcher.urls.size]
end
check('stejný obrázek v jiné velikosti', [PERSON, 1]) { from_article(ARTICLE) }
check('stránka ve windows-1250', ['Příliš žluťoučký kůň', 1]) do
  from_article('<meta http-equiv="Content-Type" content="text/html; charset=windows-1250"><img src="parlament.jpg" alt="Příliš žluťoučký kůň">'.encode('Windows-1250').b)
end
check('v článku je jiný obrázek', ['', 1]) { from_article(ARTICLE.sub('parlament', 'budova')) }
check('stránka se nestáhla', ['', 1]) { from_article(nil) }
check('web neodpovídá', ['', 1]) { from_article(Net::ReadTimeout.new) }
check('vypnuto: nic se nestahuje', ['', 0]) { from_article(ARTICLE, on: nil) }
check('zkouška nanečisto nic nestahuje', ['', 0]) { from_article(ARTICLE, dry_run: true) }
check('popisek z feedu stačí', ['Zasedání parlamentu', 0]) { from_article(ARTICLE, item: "#{CONTENT}/><media:description>Zasedání parlamentu</media:description>") }
check('bez obrázku se nestahuje', [nil, 0]) { from_article(ARTICLE, item: '') }

puts "\nCo popisek není"
{
  'titulek' => 'Srbsko má kandidáta na premiéra', 'titulek s názvem webu' => 'Srbsko má kandidáta na premiéra | Web',
  'výplň' => 'Ilustrační foto.', 'jméno souboru' => 'IMG 2041 final.jpg', 'klíčová slova' => 'dárce klokánek nadílka',
  'citace' => '„Ukrajina je připravena zajistit vše potřebné pro toto příměří,“ uvedl Zelenskyj.',
  'jedno slovo' => 'parlament', 'začátek textu i s datem' => 'Vládu povede bankéř. (23. prosince 2026)'
}.each { |name, caption| check(name, '') { Utils::ImageCaption.clean(caption, title: 'Srbsko má kandidáta na premiéra', text: 'Vládu povede bankéř.') } }
check('jméno z titulku říká, kdo na snímku je', 'Lance Henriksen') { Utils::ImageCaption.clean('Lance Henriksen', title: 'Zemřel Lance Henriksen, legendární herec a hlas generála') }
check('název díla v uvozovkách', '„Hej, mistře!“ na hlavním nádraží') { Utils::ImageCaption.clean('„Hej, mistře!“ na hlavním nádraží') }
check('značka s malým písmenem', 'iPhone Duo na stole') { Utils::ImageCaption.clean('iPhone Duo na stole') }

puts "\nYouTube"
def thumbnail(language, title = 'Rozhovor s guvernérem')
  source = Config::SourceConfig.new({ id: 'x', platform: 'youtube', language: language, source: { channel_id: 'UC1' } })
  Adapters::Factory.build(source).send(:build_media, 'abc', { thumbnail_width: '480', thumbnail_height: '360' }, title).first.alt_text
end
check('česky', 'Náhled videa: Rozhovor s guvernérem') { thumbnail(nil) }
check('slovensky', 'Náhľad videa: Rozhovor s guvernérem') { thumbnail('sk') }
check('anglicky', 'Video thumbnail: Rozhovor s guvernérem') { thumbnail('en') }
check('jen první řádek titulku', 'Náhled videa: Rozhovor') { thumbnail('cs', "Rozhovor\n\n#hashtag") }
check('bez titulku', 'Náhled videa') { thumbnail('cs', nil) }

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
