#!/usr/bin/env ruby
# frozen_string_literal: true

# Titulka: výběr do vydání (Edition), stránka (Page) a hlídání (TitulkaCheck)
# Usage: ruby test/test_catalog_titulka.rb
#
# Izolovaný, bez databáze a internetu. Zprávy jsou vymyšlené.

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'open3'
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
{ 'zpravy' => ['news', 5, 24], 'byznys' => ['business', 4, 48], 'sport' => ['sport', 4, 24], 'kultura' => ['culture', 4, 72], 'veda' => ['science_tech', 4, 96] }.each do |id, (area, min, hours)|
  has = ->(count, age) { !section(id, story(same('Sonda přistála na Měsíci', count, age: age), area: area))[:lead].nil? }
  check("#{id}: #{min} vydavatelů za #{hours} h", [true, false, false], [has.(min, hours - 1), has.(min - 1, 1), has.(min, hours + 1)])
end
check('věda není v kultuře', [nil, true], %w[kultura veda].map { |id| section(id, story(same('Sonda přistála na Měsíci', 9), area: 'science_tech'))[:lead] && true })
check('životní styl je v kultuře', true, !section('kultura', story(same('V zoo se narodilo mládě', 9), area: 'lifestyle'))[:lead].nil?)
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
check('hlavní: 9 zpráv v mřížce', 9, main[:grid].size)
check('zbytek jde do Krátce', 10, main[:brief].size)
check('Krátce má nejvýš 12', 12, section('zpravy', *many)[:brief].size)
check('nic se neopakuje', 20, titles([main[:lead], *main[:grid], *main[:brief]]).uniq.size)
check('jen plné řady', [0, 3, 3, 6], [3, 4, 6, 7].map { |n| section('hlavni', *many.first(n))[:grid].size })
poor = story(event(['Vláda schválila rozpočet na příští rok'] * 7 + ['ONLINE: Sledujte jednání vlády']))
check('přenos nahradí jiný titulek', ['Vláda schválila rozpočet na příští rok'], titles(section('zpravy', *many.first(3), poor)[:grid].last(1)))
check('přenos nejde do Krátce', [], section('hlavni', story(same('ONLINE: Sledujte jednání vlády', 7)))[:brief])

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
check('odkaz, kterým Mastodon ověří web v profilu', true, html[/<head>.*<\/head>/m].include?('<link rel="me" href="https://zpravobot.news/@titulka">'))
check('návštěvnost se měří jen na titulka.online a tiráž to říká', [true, true],
      [html.match?(/<script defer src="[^"]+" data-website-id="[^"]+" data-domains="titulka\.online">/), html.include?('Návštěvy počítá')])
check('hlásí se i otevření rubriky a zprávy', [true, true], [html.include?("count('Rubrika'"), html.include?("count('Zpráva'")])
check('zkušební web se neukládá do vyhledávačů', [true, false], [html, page.render].map { |t| t.include?('noindex') })
order = html[/Odkazy<.*/m].scan(/href="([^"]+)"/).flatten
check('odkazy v tiráži', ['https://zpravobot.news/', 'https://katalog.example/zkouska/', 'https://zpravobot.news/@titulka', 'https://oscloud.cz'], order)
check('období v tiráži', true, html.include?("Věda a technika: aspoň 4\u00A0vydavatelé za 4 dny") && html.include?("Kultura: aspoň 4\u00A0vydavatelé za 72 hodin"))
check('prázdná rubrika to řekne', 6, page.render.scan('se teď na ničem neshodl').size)
check('pořadí rubrik v menu', ['Hlavní', 'Zprávy', 'Byznys', 'Věda a technika', 'Kultura', 'Sport'], html[/<nav.*?<\/nav>/m].scan(/>([^<>\n]+)<\/a>/).flatten)
check('jen hlavní rubrika je vidět', %w[hlavni], html.scan(/<main data-page="(\w+)" class="page">/).flatten)
Dir.mktmpdir do |dir|
  files = page(story(same('Vláda schválila rozpočet', 9))).write("#{dir}/titulka")
  check('stránka se nahrává až po stylu a archivu', %w[titulka.css karta.png favicon.png ikona.png oscloud.png archiv.html index.html], files)
  base = File.read("#{dir}/titulka/index.html", encoding: 'UTF-8')[%r{<div class="base">.*?</div>}m]
  check('dole je datum vydání a vedle podpora OSCLOUD', true,
        base.match?(%r{vydavatelům\.<br>Vydání z [^<]+</span>\s*<a class="osc" href="https://oscloud\.cz">.*podpoře.*<img src="oscloud\.png"}m))
  check('logo OSCLOUD je stejné jako v katalogu', true,
        FileUtils.identical?("#{dir}/titulka/oscloud.png", File.expand_path('../lib/catalog/templates/oscloud.png', __dir__)))
  linked = File.read("#{dir}/titulka/index.html", encoding: 'UTF-8').scan(/<link rel="(?:icon|apple-touch-icon)"[^>]*href="([^"]+)"/).flatten
  check('ikony ze stránky existují', [%w[favicon.png ikona.png], true], [linked, linked.all? { |f| File.size?("#{dir}/titulka/#{f}") }])
  check('obrázek karty je čtvercový, jinak by ji Mastodon ukázal velkou', [400, 400], File.binread("#{dir}/titulka/karta.png")[16, 8].unpack('N2'))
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

puts "\n--- Detail zprávy ---"
mark = ->(post) { Catalog::Radar::Announcer.mark(post[:url]) }
big = same('Kuba žádá zasedání OSN', 9, publisher: 'a', excerpt: 'Perex Kuby')
older = same('Kanada se postavila proti útoku', 5, publisher: 'b', age: 3)
newer = same('Trump hledá důvod k útoku', 4, publisher: 'c', age: 0.5)
saga = story(big, older, newer)
html = page(saga, story(same('Vláda schválila rozpočet', 8))).render
details = html.scan(/<main class="page story".*?<\/main>/m)
kuba = details.find { |d| d.include?('Perex Kuby') }
check('každá zpráva má jeden detail, i když je ve dvou rubrikách', 2, details.size)
check('detaily jsou schované', true, details.all? { |d| d.lines.first.include?(' hidden>') })
targets = html.scan(/data-detail="(\h+)"/).flatten.uniq
listed = [big, older, newer].map { |e| mark.(e) }
check('titulky mají značku článku', true, (listed - targets).empty?)
check('značka detailu', mark.(big), kuba[/data-story="(\h+)"/, 1])
check('bez skriptu vede titulek na článek', true, html.include?(%(<a href="#{big[:url]}" lang="cs" data-detail="#{mark.(big)}">)))
check('v detailu vedou odkazy na články', 0, kuba.scan('data-detail').size)
main_event, events = kuba.split('V téže kauze')
check('všechny články události', big[:p].map { |p| p[:url] }.reverse, main_event[/Kdo o tom píše.*/m].scan(/href="([^"]+)"/).flatten)
check('ostatní události od nejnovější', ["Trump hledá důvod k\u00A0útoku", 'Kanada se postavila proti útoku'], events.scan(/<span class="t"[^>]*>([^<]+)/).flatten)
check('počty za událost i za kauzu', true, kuba.include?("Píše o tom 9\u00A0vydavatelů</b> · o celé kauze 18 ·"))
check('naposledy patří k události', true, kuba.include?('naposledy 12.00'))
check('jediná událost má jen jeden počet', false, details.any? { |d| d != kuba && d.include?('o celé kauze') })
check('kde číst', true, kuba.include?('>Číst na a8</a>'))
foreign = same('Kuba žádá zasedání OSN', 9)
foreign[:p][0][:x] = 'Perex odjinud'
check('perex z jiného článku má svůj zdroj', true, page(story(foreign)).render.include?('Perex odjinud <span class="small">(Deník &lt;X&gt;)</span>'))
wide = story(same('Sonda přistála na Měsíci', 5, age: 60), same('Sonda poslala první snímky', 9, age: 1), area: 'science_tech')
wide_details = page(wide).render.scan(/<main class="page story".*?<\/main>/m)
check('detail má celou kauzu, i starší události', [14], wide_details.map { |d| d.scan('<li>').size })
aged = event([['Vláda jedná o rozpočtu', 90]] * 6 + [['Vláda schválila rozpočet', 1]] * 9)
renewed = page(story(aged), story(same('Vláda padla', 12, age: 100), same('Prezident jmenoval premiéra', 8)))
check('počet a články za celých 7 dní', [true, 15], renewed.render.scan(/<main class="page story".*?<\/main>/m).find { |d| d.include?('Vláda schválila') }.then { |d| [d.include?("Píše o tom 15\u00A0vydavatelů"), d.scan('<li>').size] })
check('titulek detailu je ten z vydání, ne z větší starší události', true, renewed.render.match?(/<main class="page story"[^>]*>(?:(?!<\/main>).)*<h2><a[^>]*>Prezident jmenoval/m))

check('a vypisuje články téže události', true, renewed.render.match?(/Kdo o tom píše<\/h3><ul><li>(?:(?!<\/li>).)*Prezident jmenoval/m))

puts "\n--- Karta v rubrice ---"
# Kauza: velká událost včera, menší dnes. Titulek je z té velké, počet a čas také.
split = story(same('Pavel napsal dopis kubánské vládě', 9, age: 17, publisher: 'a'), same('Kuba žádá zasedání OSN', 6, publisher: 'b'))
news = section('zpravy', *many.first(1), split, *many.first(2))
check('o zařazení rozhoduje celá kauza', 15, news[:grid].find { |s| s[:events].size == 2 }[:publishers])
split_html = page(*many.first(1), split, *many.first(2)).render
cards = split_html.scan(%r{<article class="art">.*?</article>}m).select { |a| a.include?('Pavel napsal') }
check('karta má počet události a kauzu zvlášť', [2, true], [cards.size, cards.all? { |a| a.include?("9\u00A0vydavatelů · o celé kauze 15") }])
check('a čas události, ne kauzy', [true, false], [cards.all? { |a| a.include?('včera 20.00') }, cards.any? { |a| a.include?('12.00') }])
check('zpráva s jednou událostí má jen jeden počet', false, split_html.scan(%r{<article class="art">.*?</article>}m).any? { |a| !a.include?('Pavel napsal') && a.include?('kauze') })
weeks = story(event([['Sonda letí k Měsíci', 100]] * 3 + [['Sonda přistála na Měsíci', 1]] * 9))
counts = page(weeks).render.scan(/Píše o tom (\d+)/).flatten.uniq
check('otvírák a detail mají stejný počet', %w[12], counts)
odd = lambda do |hours|
  e = same('Vláda schválila rozpočet', 9)
  e[:p][0].merge!(x: 'Vláda dnes rozhodne.', t: NOW - (hours * HOUR))
  page(*many.first(3), story(e)).render
end
grid = ->(text) { text.scan(%r{<article class="art">.*?</article>}m).find { |a| a.include?('Vláda schválila') } }
check('perex z jiného článku má i na kartě zdroj', true, grid.(odd.(2)).include?('Vláda dnes rozhodne. <span class="small">(Deník &lt;X&gt;)</span></p>'))
check('o víc než 2 h starší se nepoužije nikde', false, odd.(3.5).include?('Vláda dnes rozhodne.'))
own = same('Vláda schválila rozpočet', 9, excerpt: 'Rozhodla dnes.')
check('vlastní perex je bez zdroje', true, grid.(page(*many.first(3), story(own)).render).include?('Rozhodla dnes.</p>'))

puts "\n--- Titulek, který předběhly události ---"
sea = event([['Kapitán se pohřešuje', 9]] * 6 + [['Kapitán zemřel', 1]] * 3, headline: 'Kapitán se pohřešuje')
sea[:p][5][:x] = 'Pátrání pokračuje.'
update = sea[:p].last
overtaken = ->(o) { page(story(sea.merge(o: o))).render }
sea_html = overtaken.({ n: update[:n], l: 'cs', url: update[:url], x: 'Našli ho odpoledne.', from: sea[:p][7][:url] })
check('otvírák i detail mají nový titulek', ['Kapitán zemřel'] * 2, sea_html.scan(%r{<h2><a[^>]*>([^<]+)</a></h2>}).flatten.first(2))
check('a perex z nových článků', [true, false], ['Našli ho odpoledne.', 'Pátrání pokračuje.'].map { |t| sea_html.include?(t) })
check('původní článek zůstane v detailu i se značkou', true, sea_html[/<main class="page story".*?<\/main>/m].include?(%(href="#{sea[:p][5][:url]}")))
check('bez nového perexu není žádný', false, overtaken.({ n: update[:n], l: 'cs', url: update[:url] }).include?('Pátrání pokračuje.'))
lesser = story(same('Vláda schválila rozpočet', 9), sea.merge(o: { n: update[:n], l: 'cs', url: update[:url] }))
check('mění se i u vedlejší události kauzy', [true, false], page(lesser).render[/<section class="events">.*?<\/summary>/m].then { |t| ['Kapitán zemřel', 'pohřešuje'].map { |w| t.include?(w) } })

puts "\n--- Cizí text ---"
evil = %q{"><script>alert(1)</script><img src=x onerror='alert(1)'> & „text“ zprávy}
dirty = same("Vláda #{evil}", 9)
dirty[:p].each { |p| p.merge!(u: "u#{evil}", l: "cs#{evil}", x: "Perex #{evil}", url: "#{p[:url]}/\"onclick=\"alert(1)") }
dirty.merge!(l: "cs#{evil}", url: dirty[:p].last[:url])
second = same("Prezident #{evil}", 4, publisher: 'z')
second.merge!(l: "sk#{evil}")
dirty_page = lambda do |*around|
  Catalog::Titulka::Page.new({ generated_at: NOW, days: 7, stories: [story(dirty, second), *around] },
                             [{ username: "u#{evil}".downcase, display_name: "Jméno #{evil}" }], catalog_url: 'https://k.example')
end
require 'catalog/titulka/cards'
mark_card = Catalog::Titulka::Cards.new('https://t.example/')
shown_card = mark_card.render(mark_card.card(dirty[:p].last.transform_keys(&:to_s), dirty[:p].map { |p| p.transform_keys(&:to_s) }))
{ 'otvírák' => dirty_page.().render, 'mřížka' => dirty_page.(*many.first(1), *many.last(2)).render, 'Krátce' => dirty_page.(*many.first(4)).render,
  'archiv' => dirty_page.().send(:archive_html), 'karta' => shown_card }.each do |place, text|
  check("#{place}: cizí text nic nespustí", [true, []], [text.include?('&lt;script&gt;alert'), text.scan(/<script>alert|<img src=x|"onclick="|" onclick=/).uniq])
end
hidden_url = same('Vláda schválila rozpočet', 9)
hidden_url[:p].each { |p| p[:url] = 'javascript:alert(1)//https://x.example' }
hidden_url[:url] = hidden_url[:p].last[:url]
check('skript v adrese se neschová za odkaz na web', false, page(story(hidden_url)).render.include?('href="javascript:'))

puts "\n--- Archiv ---"
gone = story(same('Zemětřesení zasáhlo ostrov', 9, age: 160))
small = story(same('V zoo se narodilo mládě', 4, age: 30))
lost = story(same('Zpráva z minulého týdne', 9, age: 200))
paper = page(saga, gone, small, lost)
archive = paper.send(:archive_html)
check('archiv má i to, co z vydání vypadlo nebo se nevešlo', [true, true], ['Zemětřesení', 'narodilo mládě'].map { |t| archive.include?(t) })
check('ve vydání to není', [false, false], ['Zemětřesení', 'narodilo mládě'].map { |t| paper.render.include?(t) })
check('starší než 7 dní v archivu není', false, archive.include?('minulého týdne'))
check('archiv nepatří do vyhledávačů', true, archive.include?('noindex'))
check('stránka archiv čte s časem vydání', true, html.include?("fetch('archiv.html?#{NOW}')"))
check('čtenář se o Radaru nedozví', [false] * 3, [html, archive, paper.send(:css)].map { |t| t.match?(/radar/i) })
twice = same('Kuba žádá zasedání OSN', 9)
twice[:p] << twice[:p][0].merge(url: 'https://example.org/podruhe')
check('druhý článek s týmž titulkem je vypsaný jednou, ale detail ho zná', [9, twice[:p][0][:url]],
      page(story(twice)).render[/<main class="page story".*?<\/main>/m].then { |d| [d.scan('<li>').size, twice[:p].find { |p| mark.(p) == d[/data-also="(\h+)"/, 1] }&.fetch(:url)] })

if system('which node > /dev/null 2>&1')
  # Skript stránky nad náhradním prohlížečem: přepínání, návrat na místo a staré odkazy
  script = html[%r{</div><script>(.*)</script>}m, 1]
  fake = <<~JS
    const fs = require('fs'), vm = require('vm'), [script, spec] = JSON.parse(fs.readFileSync(0, 'utf8'));
    const link = (href, box) => ({ href, getAttribute: () => href, closest: () => box });
    const pages = spec.pages.map(id => ({ dataset: { page: id }, hidden: id !== 'hlavni' }));
    const makeStory = s => {
      const boxes = s.events.map(urls => { const b = { open: false, scrollIntoView: () => log.push('doprostřed seznamu'), querySelector: q => q === 'summary' && { scrollIntoView: () => log.push('na událost') } }; b.links = urls.map(u => link(u, b)); b.contains = l => b.links.includes(l); return b; });
      const all = s.main.map(u => link(u, null)).concat(...boxes.map(b => b.links)), back = {};
      return { boxes, back, dataset: { story: s.id, also: s.also }, hidden: true, querySelector: q => q === '.back' ? back : { textContent: s.title }, querySelectorAll: q => q === 'details' ? boxes : all };
    };
    const stories = spec.stories.map(makeStory);
    const log = [], every = pages.concat(stories), nav = spec.pages.map(id => ({ hash: '#' + id, textContent: id, on: false, offsetLeft: 10 + 100 * spec.pages.indexOf(id), offsetWidth: 80, setAttribute() { this.on = true; }, removeAttribute() { this.on = false; } }));
    const titles = [{ dataset: { detail: 'abc' }, setAttribute(k, v) { this[k] = v; } }];
    const notice = { hidden: true, textContent: '' }, wrap = { insertBefore: p => { every.push(p); return p; } };
    let fetched = 0, online = false;
    const menu = { offsetLeft: 10, clientWidth: 200 }, stored = Object.assign({}, spec.stored), theme = {};
    const storage = data => ({ getItem: k => data[k] === undefined ? null : data[k], setItem: (k, v) => { data[k] = v; } });
    const document = { title: '', querySelector: q => q === '.notice' ? notice : q === 'nav' ? menu : q === 'nav a[aria-current]' ? nav.find(n => n.on) : wrap, documentElement: { dataset: {} }, getElementById: () => theme, querySelectorAll: q => q === '.page' ? every : q === 'nav a' ? nav : titles };
    const location = { hash: spec.hash || '' };
    const counted = []; const on = {}; const box = { sessionStorage: storage(stored), localStorage: storage(stored), performance: { getEntriesByType: () => [{ type: spec.type || 'navigate' }] }, window: { umami: { track: (name, data) => counted.push([name, ...Object.values(data)].join('|')) } }, document, location, history: { scrollRestoration: 'auto' }, scrollY: 0, TextEncoder, Error, fetch: async () => { fetched++; return { ok: online, status: 404, text: async () => '' }; }, DOMParser: function () { this.parseFromString = () => ({ querySelectorAll: () => spec.archive.map(makeStory) }); }, matchMedia: () => ({}), addEventListener: (name, f) => { on[name] = f; } };
    box.scrollTo = (x, y) => { box.scrollY = y; }; vm.createContext(box); vm.runInContext(script, box);
    (async () => {
    await new Promise(setImmediate);
    const out = [], start = [every.filter(p => !p.hidden).map(p => p.dataset.page || p.dataset.story).join(), box.scrollY, nav.filter(n => n.on).map(n => n.hash).join(), menu.scrollLeft, counted.length];
    for (const [hash, scroll, net, leave] of spec.steps) {
      if (net !== undefined) online = net;
      if (scroll !== undefined) box.scrollY = scroll;
      log.length = 0; location.hash = hash; on.hashchange();
      const during = every.filter(p => !p.hidden).length + notice.textContent;
      if (leave) { location.hash = leave; on.hashchange(); }
      await new Promise(setImmediate);
      const v = every.filter(p => !p.hidden);
      out.push([v.map(p => p.dataset.page || p.dataset.story).join(), box.scrollY, nav.filter(n => n.on).map(n => n.hash).join(), v[0].back ? v[0].back.hash : '', v[0].boxes ? v[0].boxes.map(b => +b.open).join('') : '', log.join(), notice.hidden ? '' : notice.textContent, during, fetched]);
    }
    on.pagehide(); theme.onclick();
    console.log(JSON.stringify({ start, menu: menu.scrollLeft, stored, out, titul: titles[0].href, historie: box.history.scrollRestoration, pocty: counted }));
    })();
  JS
  spec = { pages: %w[hlavni zpravy sport],
           stories: [{ id: mark.(big), title: 'Kuba', main: big[:p].map { |p| p[:url] }, events: [newer, older].map { |e| e[:p].map { |p| p[:url] } }, also: 'aaaaaaaa bbbbbbbb' }],
           archive: [{ id: '0000cafe', title: 'Zemětřesení', main: ['https://example.org/stary'], events: [] }] }
  spec[:steps] = [['#sport', 0], ["#zprava-#{mark.(big)}", 640], ['#sport', 50], ['#zpravy', 300],
                  ["#zprava-#{mark.(older[:p][1])}", 10], ["#zprava-#{mark.(big[:p][2])}", 0], ['#zprava-deadbeef', 5], ['#nesmysl', 0], ['#sport', 0],
                  ['#zprava-bbbbbbbb', 0], ['#sport', 70], ['#zprava-0000cafe', 70, true], ['#sport', 0], ['#zprava-0000cafe', 0], ['#zprava-deadbeef', 0], ['#zpravy', 0],
                  ['#zprava-deadbee2', 0, true, '#sport']]
  out, = Open3.capture2e('node', '-e', fake, stdin_data: JSON.generate([script, spec]))
  begin
    result = JSON.parse(out)
  rescue JSON::ParserError
    puts out
    result = { 'out' => [] }
  end
  steps = result['out']
  # Totéž po obnovení stránky: spec[:type] je způsob příchodu, 'misto' to, co se uložilo při odchodu
  arrive = lambda do |type, hash, y: 700, from: hash|
    place = JSON.generate({ hash: from, y: y, section: 'sport', places: { 'sport' => 300 } })
    answer, = Open3.capture2e('node', '-e', fake, stdin_data: JSON.generate([script, spec.merge(type: type, hash: hash, stored: { misto: place }, steps: [['#sport', 0, true]])]))
    JSON.parse(answer)
  end
  story_hash = "#zprava-#{mark.(big)}"
  reloaded = arrive.('reload', story_hash)
  check('po obnovení zůstane na místě i rubrika a nepočítá se znovu', [mark.(big), 700, '#sport', 0], reloaded['start'].values_at(0, 1, 2, 4))
  check('zpět z detailu na uložené místo', ['sport', 300], reloaded['out'][0].first(2))
  check('návrat z článku', ['sport', 700], arrive.('back_forward', '#sport')['start'].first(2))
  check('nový příchod začíná nahoře a počítá se', [mark.(big), 0, 1], arrive.('navigate', story_hash)['start'].values_at(0, 1, 4))
  check('jiná adresa začíná nahoře', 0, arrive.('reload', '#sport', from: '#zpravy')['start'][1])
  check('odchod uloží místo', { 'hash' => '#sport', 'section' => 'sport' }, JSON.parse(reloaded['stored']['misto']).slice('hash', 'section'))
  check('menu ukáže otevřenou rubriku', 140, reloaded['menu'])
  check('vzhled se pamatuje', 'dark', reloaded['stored']['vzhled'])
  id = mark.(big)
  check('titulek vede na detail', '#zprava-abc', result['titul'])
  check('návrat neřídí prohlížeč', 'manual', result['historie'])
  check('počítá se rubrika i zpráva, návrat do téže rubriky ne',
        ['Rubrika|sport', 'Zpráva|Kuba|z titulky', 'Rubrika|zpravy', 'Zpráva|Kuba|z titulky'], result['pocty']&.first(4))
  check('zpráva z archivu se počítá také', true, result['pocty']&.include?('Zpráva|Zemětřesení|z titulky'))
  check('rubrika', ['sport', 0, '#sport', '', '', ''], steps[0].first(6))
  check('detail začíná nahoře a pamatuje si rubriku', [id, 0, '#sport', 'sport', '00', ''], steps[1].first(6))
  check('zpět na totéž místo', ['sport', 640, '#sport', '', '', ''], steps[2].first(6))
  check('jiná rubrika začíná nahoře', ['zpravy', 0, '#zpravy', '', '', ''], steps[3].first(6))
  check('článek jiné události ji rozbalí', [id, 10, '#zpravy', 'zpravy', '01', 'na událost'], steps[4].first(6))
  check('kterýkoli článek hlavní události', [id, 0, '#zpravy', 'zpravy', '00', ''], steps[5].first(6))
  check('bez spojení ukáže dnešní vydání a řekne to', ['hlavni', true], [steps[6][0], steps[6][6].include?('nepodařilo načíst')])
  check('během hledání nesvítí dnešní vydání', '0Hledám zprávu ve starších vydáních…', steps[6][7])
  check('druhý článek s týmž titulkem', [id, ''], steps[9].values_at(0, 6))
  check('starší zpráva se najde v archivu', ['0000cafe', 0, '', 2], steps[11].values_at(0, 1, 6, 8))
  check('a zpět na totéž místo', ['sport', 70], steps[12].first(2))
  check('podruhé se archiv nestahuje', ['0000cafe', 2], steps[13].values_at(0, 8))
  check('co není ani v archivu, v novinách už není', ['hlavni', true, 2], [steps[14][0], steps[14][6].include?('už v novinách není'), steps[14][8]])
  check('kdo mezitím odejde jinam, hlášku nedostane', ['sport', ''], steps[16].values_at(0, 6))
  check('hláška s další stránkou zmizí', ['zpravy', ''], steps[15].values_at(0, 6))
  check('návrat na místo platí jen z detailu', ['sport', 0], steps[8]&.first(2))
  check('neznámá adresa ukáže hlavní stranu', 'hlavni', steps[7]&.first)
end

shared = Catalog::Titulka::Page.new({ generated_at: NOW, days: 7, stories: [] }, RECORDS, catalog_url: 'https://k.example', url: 'https://t.example').render
check('při sdílení má adresa kartu', ['https://t.example/', "Titulka …&nbsp;jen to hlavní", 'https://t.example/karta.png'], %w[url title image].map { |n| shared[/property="og:#{n}" content="([^"]+)"/, 1] })
check('bez adresy webu karta není', false, page.render.include?('og:'))
check('uložený vzhled se nastaví dřív než styl', true, shared.index("getItem('vzhled')") < shared.index('titulka.css'))
check('v záhlaví je adresa webu', 'Titulka.online', page.render[%r{<h1>(.*?)</h1>}, 1].gsub(/<[^>]+>/, ''))

puts "\n--- Build ---"
source = File.read(File.expand_path('../bin/build_catalog.rb', __dir__), encoding: 'UTF-8')
eval(source[/^def write_titulka.*?^end/m]) # rubocop:disable Security/Eval
def log(message) = ($log = message)
Dir.mktmpdir do |dir|
  data = { generated_at: NOW, stories: [story(same('Vláda schválila rozpočet', 9))] }
  out = "#{dir}/titulka"
  run = lambda do |radar, target, url = nil|
    FileUtils.rm_rf(out)
    write_titulka(radar, RECORDS, { output: dir, target: target }, 'https://k.example', url)
  end
  all = %w[titulka/titulka.css titulka/karta.png titulka/favicon.png titulka/ikona.png titulka/oscloud.png titulka/archiv.html titulka/index.html]
  hidden = -> { File.read("#{out}/index.html", encoding: 'UTF-8').include?('content="noindex"') }
  check('ostrý katalog ji bez vlastního webu nevydá', [[], false], [run.(data, 'prod'), Dir.exist?(out)])
  check('s vlastním webem ano, vyhledávače zatím ne', [all, true], [run.(data, 'prod', 'https://t.example'), hidden.call])
  ENV['TITULKA_INDEX'] = '1'
  check('TITULKA_INDEX=1 ji vyhledávačům pustí, zkušební nikdy', [false, true],
        [%w[prod test].map { |target| run.(data, target, 'https://t.example') && hidden.call }].flatten)
  ENV.delete('TITULKA_INDEX')
  check('na test ano', all, run.(data, 'test'))
  check('po zápisu nezůstane rozepsaný soubor', [], Dir.glob("#{dir}/**/*.tmp"))
  check('bez Radaru nic', [], run.(nil, 'test'))
  check('chyba nezastaví build', [[], true], [run.({ generated_at: NOW }, 'test'), $log.include?('Titulka selhala')])
  check('prázdné vydání nevyjde', [[], true, false], [run.({ generated_at: NOW, stories: [] }, 'test'), $log.include?('prázdné vydání'), Dir.exist?(out)])
end

puts "\n--- Vlastní web ---"
eval(source[/^def upload_titulka.*?^end/m]) # rubocop:disable Security/Eval
$put = []
$codes = {}
def put_file(base, auth, path, remote)
  $put << [base, auth, path, remote]
  [$codes.fetch(remote, 201), 'x']
end
env = { 'TITULKA_URL' => 'https://t.example/', 'TITULKA_USERNAME' => 'u', 'TITULKA_PASSWORD' => 'p', 'SURFER_TEST_PASSWORD' => 'cizi' }
files = %w[titulka/titulka.css titulka/karta.png titulka/archiv.html titulka/index.html]
check('nahraje se', true, upload_titulka(files, '/build', env))
check('do kořene, stránka poslední', %w[titulka.css karta.png archiv.html index.html], $put.map(&:last))
check('vlastním přihlášením', [['https://t.example', { user: 'u', password: 'p' }, '/build/titulka/titulka.css']], $put.map { |p| p.first(3) }.first(1))
$put = []
$codes = { 'archiv.html' => 401 }
check('po chybě se stránka nevymění', [false, %w[titulka.css karta.png archiv.html]], [upload_titulka(files, '/build', env), $put.map(&:last)])
check('chyba je v logu', true, $log.include?('archiv.html: HTTP 401'))
$put = []
check('bez hesla se nenahrává nic', [false, []], [upload_titulka(files, '/build', env.merge('TITULKA_PASSWORD' => '')), $put])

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
