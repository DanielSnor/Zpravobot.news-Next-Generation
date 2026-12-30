#!/usr/bin/env ruby
# frozen_string_literal: true

# Titulka: výběr do vydání (Edition), stránka (Page) a hlídání (TitulkaCheck)
# Usage: ruby test/test_catalog_titulka.rb
#
# Izolovaný, bez databáze a internetu. Zprávy jsou vymyšlené.

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'socket'
require 'tmpdir'
require 'catalog/titulka/page'
require 'health/health_config'
require 'health/health_monitor'

$failures = 0
def check(label, expected, actual)
  ok = expected == actual
  puts "#{ok ? '✅' : '❌'} #{label}: expected=#{expected.inspect} actual=#{actual.inspect}"
  $failures += 1 unless ok
end

NOW  = Time.utc(2027, 1, 8, 12).to_i
HOUR = 3600

$serial = 0
# Událost: titulky postupně od nejstaršího, každý od jiného vydavatele
def event(titles, age: 1, language: 'cs', headline: nil, excerpt: nil, publisher: 'v')
  posts = titles.each_with_index.map do |title, i|
    title, hours = title if title.is_a?(Array)
    $serial += 1
    { u: "#{publisher}#{i}", v: "#{publisher}#{i}", l: language, t: NOW - ((hours || age) * HOUR).to_i, n: title, url: "https://example.org/#{$serial}" }
  end
  posts.last[:x] = excerpt if excerpt
  main = headline ? posts.find { |p| p[:n] == headline } : posts.last
  { n: main[:n], l: main[:l], url: main[:url], p: posts }
end

def same(title, count, **options) = event([title] * count, **options)
def story(*events, area: 'news') = { id: '1', f: area, e: events, r: {} }
def edition(*stories, now: NOW) = Catalog::Titulka::Edition.new({ generated_at: now, days: 7, stories: stories })
def section(id, *stories) = edition(*stories).sections.find { |s| s[:id] == id }
def titles(list) = list.map { |s| s[:head]['n'] }
def lead(*stories) = section('hlavni', *stories)[:lead]&.dig(:head, 'n')

puts '--- Kritéria rubrik ---'
check('hlavní: 8 vydavatelů je otvírák', 'Vláda schválila rozpočet', lead(story(same('Vláda schválila rozpočet', 8))))
check('hlavní: 7 vydavatelů nestačí', nil, lead(story(same('Vláda schválila rozpočet', 7))))
check('hlavní: 7 jde do Krátce', ['Vláda schválila rozpočet'], titles(section('hlavni', story(same('Vláda schválila rozpočet', 7)))[:brief]))
check('hlavní: 5 ani do Krátce', [], section('hlavni', story(same('Vláda schválila rozpočet', 5)))[:brief])
{ 'zpravy' => ['news', 5, 24], 'byznys' => ['business', 4, 48], 'sport' => ['sport', 4, 24], 'kultura' => ['science_tech', 4, 72] }.each do |id, (area, min, hours)|
  has = ->(count, age) { !section(id, story(same('Sonda přistála na Měsíci', count, age: age), area: area))[:lead].nil? }
  check("#{id}: #{min} vydavatelů za #{hours} h", [true, false, false], [has.(min, hours - 1), has.(min - 1, 1), has.(min, hours + 1)])
end
check('sport nepatří do zpráv', nil, section('zpravy', story(same('Sparta vyhrála derby', 9), area: 'sport'))[:lead])
two_accounts = same('Vláda schválila rozpočet', 8)
two_accounts[:p][0][:v] = two_accounts[:p][1][:v]
check('dva účty téhož vydavatele se počítají jednou', nil, lead(story(two_accounts)))
check('prázdný Radar', [nil, [], []], section('hlavni').values_at(:lead, :grid, :brief))

puts "\n--- Otvírák ---"
long = story(same('Kuba žádá zasedání OSN', 9, publisher: 'a'), same('Kanada se postavila proti útoku', 9, publisher: 'b'))
single = story(same('Výbuch v Leverkusenu má osm obětí', 11))
check('vede největší událost, ne nejdelší kauza', 'Výbuch v Leverkusenu má osm obětí', lead(long, single))
check('kauza zůstane první v pořadí pod ním', 1, section('hlavni', long, *[single] * 3)[:grid].count { |s| s[:events].size == 2 })
check('čerstvá vede před starou', 'Nová událost se právě stala', lead(story(same('Stará událost ze včerejška', 10, age: 20)), story(same('Nová událost se právě stala', 9))))
check('výroky mají menší váhu', 'Vláda schválila rozpočet', lead(story(same('Putin: Jednání pokračují dobře', 12)), story(same('Vláda schválila rozpočet', 8))))
check('údajně má menší váhu', 'Vláda schválila rozpočet', lead(story(same('Castro údajně nařídil rodině útěk', 12)), story(same('Vláda schválila rozpočet', 8))))
half = event(['Putin: Jednání pokračují dobře'] * 5 + ['Jednání v Moskvě pokračují'] * 5)
check('stačí polovina citátů', 'Vláda schválila rozpočet', lead(story(half), story(same('Vláda schválila rozpočet', 8))))

puts "\n--- Titulek otvíráku ---"
fact = 'Američané zaútočili na vojenskou základnu v Havaně'
def swapped(quote, others) = lead(story(event([*others, quote], headline: quote)))
quote = 'Američané zaútočili na vojenskou základnu, potvrdil Trump'
check('citát se vymění za to, co se stalo', fact, swapped(quote, [fact] * 8))
check('ne za titulek o víc než 2 h starší', quote, swapped(quote, [[fact, 3.5]] * 8))
check('o hodinu starší nevadí', fact, swapped(quote, [[fact, 2]] * 8))
check('ne za netypický titulek', quote, swapped(quote, [quote] * 7 + ['Babiš pojede příští týden do Bratislavy']))
hearsay = 'Trump: Američané údajně zaútočili na vojenskou základnu v Havaně'
check('z údajně se nestane jistota', hearsay, swapped(hearsay, [fact] * 8))
slovak = event([quote], headline: quote)
slovak[:p] = same('Američané zaútočili na vojenskú základňu v Havane', 8, language: 'sk')[:p] + slovak[:p]
check('ne za titulek v jiném jazyce', quote, lead(story(slovak)))
said = ->(title) { title.match?(Catalog::Titulka::Edition::SAID) }
check('co je citát', [true] * 4, ['„Dobré hovory“ s Kubou', 'Putin: Příměří platí', 'Pavel ke Kubě: Osud zemí závisí na právu', 'Raketa byla ruská, řekl prezident Stubb'].map(&said))
check('co citát není', [false] * 3, ['Srbské prezidentské volby: Vítězem je Saičić', 'Tragédie ve Vysokých Tatrách: Lyžař zahynul', 'Vláda schválila rozpočet'].map(&said))

puts "\n--- Mřížka a Krátce ---"
many = (1..24).map { |i| story(same("Událost číslo #{i} se stala dnes", 30 - i)) }
main = section('hlavni', *many.first(20))
check('hlavní: 8 zpráv + Radar', 8, main[:grid].size)
check('zbytek jde do Krátce', 11, main[:brief].size)
check('Krátce má nejvýš 12', 12, section('zpravy', *many)[:brief].size)
check('nic se neopakuje', 20, titles([main[:lead], *main[:grid], *main[:brief]]).uniq.size)
check('jen plné řady', [2, 2, 5, 3], [section('hlavni', *many.first(4)), section('hlavni', *many.first(5)), section('hlavni', *many.first(6)), section('zpravy', *many.first(5))].map { |s| s[:grid].size })
poor = story(event(['Vláda schválila rozpočet na příští rok'] * 7 + ['ONLINE: Sledujte jednání vlády']))
check('přenos nahradí jiný titulek', ['Vláda schválila rozpočet na příští rok'], titles(section('zpravy', *many.first(3), poor)[:grid].last(1)))
check('přenos nejde do Krátce', [], section('hlavni', story(same('ONLINE: Sledujte jednání vlády', 7)))[:brief])
check('Radar počítá kauzy od 4 vydavatelů za 24 h', 2, edition(story(same('První událost dneška', 4)), story(same('Druhá událost dneška', 9)), story(same('Třetí událost dneška', 3)), story(same('Čtvrtá událost minulosti', 9, age: 30))).radar_count)

puts "\n--- Stránka ---"
RECORDS = [{ username: 'V0', display_name: 'Deník <X> :verified:' }].freeze
def page(*stories, now: NOW, noindex: false)
  Catalog::Titulka::Page.new({ generated_at: now, days: 7, stories: stories }, RECORDS, catalog_url: 'https://katalog.example/zkouska/', noindex: noindex)
end
html = page(story(same('Vláda <b>schválila</b> rozpočet v Praze.', 9, excerpt: 'Perex & text')), noindex: true).render
check('pražský čas v zimě', true, html.include?('Uzávěrka 13.00') && html.include?('Pátek 8. ledna 2027'))
check('letní čas', true, page(now: Time.utc(2027, 7, 1, 22, 30).to_i).render.include?('Pátek 2. července 2027'))
zones = [[2027, 3, 28, 0, 59], [2027, 3, 28, 1, 0], [2027, 10, 31, 0, 59], [2027, 10, 31, 1, 0]].map { |t| page(now: Time.utc(*t).to_i).render[/Uzávěrka ([\d.]+)/, 1] }
check('přechody času', ['1.59', '3.00', '2.59', '2.00'], zones)
check('cizí text se ošetří', [true, false], [html.include?('&lt;b&gt;schválila'), html.include?('<b>schválila')])
check('tečka na konci titulku zmizí a předložka se drží slova', true, html.include?("rozpočet v\u00A0Praze</a>"))
check('perex i se zdrojem', true, html.include?('Perex &amp; text'))
check('jméno účtu bez ohledu na velikost písmen a bez emoji', true, html.include?('Deník &lt;X&gt; ·'))
bad = same('Vláda schválila rozpočet', 9)
bad[:url] = 'javascript:alert(1)'
bad[:p].each { |p| p[:url] = 'javascript:alert(1)' }
check('odkaz jen na web', false, page(story(bad)).render.include?('javascript:'))
check('zkušební web se neukládá do vyhledávačů', [true, false], [html, page.render].map { |t| t.include?('noindex') })
order = html[/Odkazy<.*/m].scan(/href="([^"]+)"/).flatten.first(3)
check('odkazy v tiráži', ['https://zpravobot.news/', 'https://katalog.example/zkouska/', 'https://katalog.example/zkouska/#view=radar'], order)
check('prázdná rubrika to řekne', 5, page.render.scan('se teď na ničem neshodl').size)
check('jen hlavní rubrika je vidět', %w[hlavni], html.scan(/<main data-page="(\w+)" class="page">/).flatten)
Dir.mktmpdir do |dir|
  files = page.write("#{dir}/titulka")
  check('stránka se nahrává až po stylu', %w[titulka.css index.html], files)
  written = File.read("#{dir}/titulka/index.html", encoding: 'UTF-8')
  version = Digest::SHA256.file("#{dir}/titulka/titulka.css").hexdigest[0, 8]
  check('styl má v adrese otisk obsahu', true, written.include?("titulka.css?#{version}"))
  broken = page(story(same('Vláda schválila rozpočet', 9)))
  def broken.lead_html(*) = raise('chyba')
  begin
    broken.write("#{dir}/titulka")
  rescue RuntimeError
    nil
  end
  check('po chybě zůstane předchozí vydání', written, File.read("#{dir}/titulka/index.html", encoding: 'UTF-8'))
end

puts "\n--- Build ---"
source = File.read(File.expand_path('../bin/build_catalog.rb', __dir__), encoding: 'UTF-8')
eval(source[/^def write_titulka.*?^end/m]) # rubocop:disable Security/Eval
def log(message) = ($log = message)
Dir.mktmpdir do |dir|
  data = { generated_at: NOW, stories: [] }
  run = ->(radar, target) { write_titulka(radar, RECORDS, { output: dir, target: target }, 'https://k.example') }
  check('na ostrý web nejde', [[], false], [run.(data, 'prod'), Dir.exist?("#{dir}/titulka")])
  check('na test ano', %w[titulka/titulka.css titulka/index.html], run.(data, 'test'))
  check('bez Radaru nic', [], run.(nil, 'test'))
  check('chyba nezastaví build', [[], true], [run.({ generated_at: NOW }, 'test'), $log.include?('Titulka selhala')])
end

puts "\n--- Údržbot ---"
def config(**values) = HealthConfig.new.tap { |c| c.instance_variable_get(:@config).merge!(values) }
$age = 0
$code = 200
server = TCPServer.new('127.0.0.1', 0)
Thread.new do
  loop do
    client = server.accept
    nil until client.gets.to_s.strip.empty?
    body = page(now: Time.now.to_i - ($age * 60)).render
    client.write "HTTP/1.1 #{$code} X\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    client.close
  end
end
titulka = -> { HealthChecks::TitulkaCheck.new(config(titulka_url: "http://127.0.0.1:#{server.addr[1]}/")).run }
$age = 40
check('čerstvé vydání', [:ok, 'vydání před 40 min'], [titulka.call.level, titulka.call.message])
$age = 125
check('staré vydání', [:warning, true], [titulka.call.level, titulka.call.transient])
$code = 404
check('nedostupná', :critical, titulka.call.level)
names = ->(c) { HealthMonitor.new(c).instance_variable_get(:@checks).map(&:class) }
check('hlídá se, jen když má adresu', [false, true], [names.(config(titulka_url: nil)), names.(config(titulka_url: 'https://t.example/'))].map { |n| n.include?(HealthChecks::TitulkaCheck) })

puts "\n#{$failures.zero? ? 'Vše prošlo' : "Selhalo: #{$failures}"}"
exit($failures.zero? ? 0 : 1)
