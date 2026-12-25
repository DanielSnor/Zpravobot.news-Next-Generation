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
check('jiná velikost téhož obrázku', 'Josef Chuchma.') { alt("<media:content url=\"https://web.cz/up/chuchma-scaled.jpg?w=5\" medium=\"image\"/>#{format(IN_HTML, 'chuchma-1200x800.jpg')}") }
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

puts "\nKterá fotka na stránce je ta z postu"
PAGE = 'https://web.cz/foto/'
def found(html, picture = "#{PAGE}parlament.jpg") = Utils::ArticleCaptions.find(html, picture)
def img(src, alt = PERSON, name: 'src') = "<img class=\"x\" #{name}=\"#{src}\" alt=\"#{alt}\">"
{
  'rozměr na konci' => ['7792619.jpg', 'o_7792619_1024.jpg'], 'ořez WordPressu' => ['Koala-1024x576.png', 'Koala-1440x810-c.png'],
  'rozměr za vykřičníkem' => ['e6ffb6c50bc1424ab10ecf09e063cd63/kocka_6.jpg', 'mC/e6ffb6c50bc1424ab10ecf09e063cd63/kocka_6.jpg!w=666.jpg'],
  'kód ve složce' => ['6b2a5d68e912e548a94b40b1/350/197?_sig=a', '6b2a5d68e912e548a94b40b1/1048/590/CROP?_sig=b']
}.each { |name, (feed, page)| check(name, [PERSON]) { found(img("/img/#{page}"), PAGE + feed) } }
check('adresa schovaná v parametru', [PERSON]) { found(img('/_next/image?url=https%3A%2F%2Fweb.cz%2Ffoto%2Fparlament.jpg&amp;w=16 16w', name: 'srcSet')) }
check('obrázek načítaný až později', [PERSON]) { found(img('/top/parlament.jpg', name: 'data-src')) }
{
  'jiná fotka z téže série' => ['profimedia-1.jpg', 'profimedia-1065788650.jpg'], 'jiné číslo' => ['defence.jpg', 'defence-2.jpg'],
  'jiný kód' => ['6b2a5d68e912e548a94b40b1/350/197', '6b2aa62de912e548a94b4510/350/197'], 'delší jméno' => ['bourka.jpg', 'bourka-praha.jpg'],
  'jméno, které nic neříká' => ['crop', 'crop'], 'společná složka všech fotek' => ['e6ffb6c50bc1424ab10ecf09e063cd63/kocka_6.jpg', 'e6ffb6c50bc1424ab10ecf09e063cd63/pes_9.jpg!w=212!h=79.jpg']
}.each { |name, (feed, page)| check(name, []) { found(img("/img/#{page}"), PAGE + feed) } }

puts "\nKrátké jméno souboru"
def main(path) = "<meta property=\"og:image\" content=\"https://web.cz/up/2026/12/#{path}\" />"
SHORT = 'https://web.cz/up/2026/12/1-5-1024x576.jpg'
check('hlavní fotka článku', [PERSON]) { found(main('1-5.jpg') + img('/fly/77/1-5-1440x810-c.jpg'), SHORT) }
check('stránka hlavní fotku neuvádí', []) { found(img('/fly/77/1-5-1440x810-c.jpg'), SHORT) }
check('hlavní je jiná fotka téhož jména', []) { found(main('1-5.jpg').sub('/12/', '/11/') + img('/fly/77/1-5-1440x810-c.jpg'), SHORT) }
check('na stránce jsou dvě fotky téhož jména', []) { found(main('1-5.jpg') + img('/fly/77/1-5-1440x810-c.jpg') + img('/fly/12/1-5-180x100-c.jpg', 'Jiný článek'), SHORT) }
check('podobné krátké jméno', []) { found(main('1-5.jpg') + img('/fly/77/1-52.jpg') + img('/fly/77/1-5-2.jpg'), SHORT) }

puts "\nPopisek pod fotkou a ve strukturovaných datech"
BELOW = 'Loď v přístavu v Oděse'
def figure(alt, *others) = "<figure>#{img('/foto/parlament.jpg', alt)}#{others.join}<figcaption><p>#{BELOW}</p></figcaption></figure>"
def json_ld(url, extra = '') = "<script type=\"application/ld+json\">{\"@graph\":[{\"@type\":\"ImageObject\",\"url\":\"#{url}\",\"caption\":\"#{PERSON}\"}]}#{extra}</script>"
check('pod fotkou bez alt', [BELOW, 1]) { from_article(figure('').b) }
check('alt je jen výplň', [BELOW, 1]) { from_article(figure('Ilustrační foto').b) }
check('fotka má vlastní alt', ['Zasedání parlamentu', 1]) { from_article(figure('Zasedání parlamentu').b) }
check('anglický popisek agentury ustoupí', [BELOW, 1]) { from_article(figure('FILE PHOTO: A cargo vessel leaves a port in the Black Sea in Odesa').b) }
check('anglický popisek je lepší než žádný', ['A cargo vessel leaves a port in the Black Sea in Odesa', 1]) do
  from_article(img('/foto/parlament.jpg', 'A cargo vessel leaves a port in the Black Sea in Odesa').b)
end
check('popisek pod galerií nepatří jedné fotce', ['', 1]) { from_article(figure('', img('/foto/jina.jpg', '')).b) }
check('strukturovaná data', [PERSON, 1]) { from_article(json_ld('https:\/\/web.cz\/foto\/parlament.jpg').b) }
check('data o jiné fotce', ['', 1]) { from_article(json_ld('https://web.cz/foto/logo-webu.jpg').b) }
check('popisek v zápisu seznamu ve stránce', [PERSON, 1]) { from_article(img('/foto/parlament.jpg', "[&quot;#{PERSON}&quot;]").b) }
check('rozbitá data', ['', 1]) { from_article(json_ld('https://web.cz/foto/parlament.jpg', '}').b) }

puts "\nCo popisek není"
{
  'titulek' => 'Srbsko má kandidáta na premiéra', 'titulek s názvem webu' => 'Srbsko má kandidáta na premiéra | Web',
  'výplň' => 'Ilustrační foto.', 'jméno souboru' => 'IMG 2041 final.jpg', 'klíčová slova' => 'dárce klokánek nadílka',
  'citace' => '„Ukrajina je připravena zajistit vše potřebné pro toto příměří,“ uvedl Zelenskyj.',
  'jen autor fotky' => 'Foto: Pastoral Brothers', 'výplň s autorem' => 'Ilustračné foto: Shutterstock', 'výplň a dvakrát autor' => 'Ilustrační foto FOTO: Freepik FOTO: Freepik',
  'výplň ze šablony' => 'Obrázek článku', 'výplň k příspěvku' => 'Úvodní foto k příspěvku', 'anglická výplň' => 'Featured image',
  'titulek s autorem' => 'Srbsko má kandidáta na premiéra Foto: ČTK',
  'jedno slovo' => 'parlament', 'začátek textu i s datem' => 'Vládu povede bankéř. (23. prosince 2026)'
}.each { |name, caption| check(name, '') { Utils::ImageCaption.clean(caption, title: 'Srbsko má kandidáta na premiéra', text: 'Vládu povede bankéř.') } }
check('jméno z titulku říká, kdo na snímku je', 'Lance Henriksen') { Utils::ImageCaption.clean('Lance Henriksen', title: 'Zemřel Lance Henriksen, legendární herec a hlas generála') }
check('název díla v uvozovkách', '„Hej, mistře!“ na hlavním nádraží') { Utils::ImageCaption.clean('„Hej, mistře!“ na hlavním nádraží') }
{
  'autor za popiskem' => ['Matúš Šutaj Eštok. FOTO: TASR/Roman Hanc', 'Matúš Šutaj Eštok.'],
  'autor dvakrát' => ['Volodymyr Zelenskyj FOTO: Kancelář prezidenta / se souhlasem FOTO: Kancelář prezidenta / se souhlasem', 'Volodymyr Zelenskyj'],
  'autor v závorce' => ['Budova parlamentu (Zdroj: ČTK)', 'Budova parlamentu'], 'autor za značkou' => ['Budova parlamentu, © Reuters', 'Budova parlamentu'],
  'autor za zavináčem v závorce' => ['Guy Den Ouden musí podstoupit operaci srdce (@ ČTK / imago sportfotodienst / Marleen Fouchie)', 'Guy Den Ouden musí podstoupit operaci srdce'],
  'zmínka v závorce není autor' => ['Zpěvačka na pódiu (@lucie)', 'Zpěvačka na pódiu (@lucie)'],
  'závorka uprostřed zůstane' => ['Zpěvačka a kapela (@ Lucerna) na pódiu', 'Zpěvačka a kapela (@ Lucerna) na pódiu'],
  'popisek v zápisu seznamu' => ['["Female surgeon at operating room. Young woman doctor."]', 'Female surgeon at operating room. Young woman doctor.'],
  'víc popisků v seznamu' => ['["Budova parlamentu.", "Vchod do budovy."]', 'Budova parlamentu. Vchod do budovy.'],
  'výplň v seznamu' => ['["Ilustrační foto"]', ''],
  'rozbitý seznam zůstane' => ['["Budova "nového" parlamentu"]', '["Budova "nového" parlamentu"]'],
  'obyčejná hranatá závorka' => ['[Archivní] Budova parlamentu', '[Archivní] Budova parlamentu'],
  'zmínka není autor' => ['Zpěvačka a kapela @lucie na pódiu', 'Zpěvačka a kapela @lucie na pódiu'],
  'obrázek něčeho určitého' => ['Obrázek článku ze starých novin', 'Obrázek článku ze starých novin']
}.each { |name, (caption, clean)| check(name, clean) { Utils::ImageCaption.clean(caption) } }
check('slovo autor popisek nezruší', 'Autor knihy na křtu') { Utils::ImageCaption.clean('Autor knihy na křtu') }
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
