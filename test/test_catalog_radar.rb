#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for Catalog::Radar (Words, Clusterer, Topics, Collector) + soubory pohledu Radar
# Usage: ruby test/test_catalog_radar.rb
#
# Izolovaný — žádná reálná DB ani síť. Zprávy jsou vymyšlené.

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'catalog/radar/collector'
require 'catalog/renderer'

$failures = 0
def check(label, expected, actual)
  ok = expected == actual
  puts "#{ok ? '✅' : '❌'} #{label}: expected=#{expected.inspect} actual=#{actual.inspect}"
  $failures += 1 unless ok
end

class StubConn
  attr_reader :sql, :params, :commands

  def initialize(rows)
    @rows = rows
    @commands = []
  end

  def exec(sql)
    @commands << sql
  end

  def exec_params(sql, params)
    @sql = sql
    @commands << :query
    raise @rows if @rows.is_a?(Exception)

    @params = params
    @rows
  end
end

NOW  = Time.utc(2027, 1, 8, 12).to_i
HOUR = 3600

def account(username, family: 'news', language: 'cs', type: 'media')
  { id: username, username: username, type: type, family: family, language: language }
end

RECORDS = [
  account('novinkycz'), account('seznamzpravy'), account('idnescz'), account('denikcz'), account('echo24cz'),
  account('aktualnecz'), account('forum24'), account('sportcz', family: 'sport'),
  account('pravdask', language: 'sk'), account('dennikn'), account('ministerstvo', type: 'government')
].freeze

$next_id = 0
def row(user, hours_ago, text, url: nil)
  $next_id += 1
  { 'id' => $next_id.to_s, 'username' => user, 'published' => (NOW - (hours_ago * HOUR)).to_i.to_s,
    'url' => url || "https://www.example.cz/#{user}/#{$next_id}", 'text' => text }
end

# Nesouvisející zprávy: bez nich by bylo každé slovo „všude“ a nemělo by váhu.
def noise
  words = %w[knihovna kaštan rybník tramvaj divadélko pekárna housle zahradník lyžař mlékárna hvězdárna keramika včelař
             papírna loutka kolovrat sklárna motorest trafika varhany]
  words.each_with_index.map do |w, i|
    row(%w[novinkycz idnescz denikcz echo24cz][i % 4], 1 + i,
        "Samostatná #{w} číslo #{i + 100} otevřela sezonu#{i} poblíž obce#{i}")
  end
end

def collect(rows, records: RECORDS)
  conn = StubConn.new(rows)
  [JSON.parse(JSON.generate(Catalog::Radar::Collector.new(conn: conn, records: records, now: Time.at(NOW)).collect)), conn]
end

BRIDGE = 'Most Zeleňák se zřítil do řeky Bystřičky, hasiči hledají řidiče'

puts '--- Slova: čeština a slovenština ---'
W = Catalog::Radar::Words
check('stejný kmen přes diakritiku a jazyk', W.stem(W.normalize('vojenské')), W.stem(W.normalize('vojenský')))
check('ou/ie se srovná', W.stem(W.normalize('zahraničie')), W.stem(W.normalize('zahraniče')))
check('číslo zůstává celé', '2027', W.stem('2027'))
check('jméno v různých pádech má stejný klíč', W.name_key('Bystřička'), W.name_key('Bystřičkou'))
{ 'Ficovej' => 'Fico', 'Ficových' => 'Fico', 'Trumpovu' => 'Trump', 'Karola' => 'Karel', 'Kubánské' => 'Kuba',
  'Pellegriniho' => 'Pellegrini' }.each { |form, name| check("#{form} je #{name}", W.name_key(name), W.name_key(form)) }
check('Milán a Milánský se s Kubou nepletou', false, [W.name_key('Milánský'), W.name_key('Milán')].include?('kub'))
{ 'zomrel' => 'zemřel', 'obmedzenia' => 'omezení', 'sprísnil' => 'zpřísnil', 'nepodpíše' => 'nepodepíše', 'vojna' => 'válka',
  'čipov' => 'čipů', 'minister' => 'ministr' }.each do |sk, cs|
  check("#{sk} = #{cs}", W.stem(W.normalize(cs)), W.stem(W.normalize(sk)))
end
check('krajina a země zůstávají různé', false, W.stem('krajina') == W.stem('zeme'))
check('první slovo věty má pořadí 0', 0, W.names('Kremnica hoří').first.last)
check('obecné slovo s velkým písmenem není jméno', [], W.names('Podle Policie'))

puts '--- Událost: aspoň 4 vydavatelé ---'
four = [row('novinkycz', 5, BRIDGE), row('idnescz', 4.5, BRIDGE), row('denikcz', 4, BRIDGE),
        row('pravdask', 3, 'Most Zeleňák sa zrútil do rieky Bystřičky, hasiči hľadajú vodiča')]
result, conn = collect(noise + four)
check('čtyři vydavatelé = jedna kauza', 1, result['stories'].size)
story = result['stories'].first || { 'e' => [{ 'p' => [] }] }
check('česká i slovenská zpráva spolu', %w[cs sk], story['e'].flat_map { |e| e['p'].map { |p| p['l'] } }.uniq.sort)
check('id kauzy = první zpráva', four.first['id'], story['id'])
check('zprávy jdou od nejstarší', %w[novinkycz idnescz denikcz pravdask], story['e'].first['p'].map { |p| p['u'] })
check('čas sestavení', NOW, result['generated_at'])
check('okno 7 dní', 7, result['days'])

three = [row('novinkycz', 5, BRIDGE), row('idnescz', 4.5, BRIDGE), row('denikcz', 4, BRIDGE)]
check('tři vydavatelé nestačí', 0, collect(noise + three)[0]['stories'].size)
same = three + [row('seznamzpravy', 3, BRIDGE), row('sportcz', 2, BRIDGE)]
check('weby jednoho vydavatele se počítají jednou', 0, collect(noise + same)[0]['stories'].size)
one = ->(user) { Catalog::Radar::Collector::PUBLISHERS[user] || user }
check('Echo a Hrot jsou jeden vydavatel, Hospodářky patří k Aktuálně.cz a Respekt už ne', [true, true, false],
      [%w[echo24cz hrot24cz], %w[aktualnecz hospodarky], %w[aktualnecz respekt_cz]].map { |a, b| one.(a) == one.(b) })
four = %w[novinkycz idnescz denikcz]
bridge = ->(last, text = BRIDGE) { noise + four.map { |u| row(u, 1, BRIDGE) } + [row(last, 1, text)] }
extra = [*RECORDS, *%w[z_nohy odemknuto vysoke_napeti].map { |u| account(u) }]
check('účet, který nepíše redakce, se nepočítá', [1, 0, 0, 0], %w[forum24 z_nohy odemknuto vysoke_napeti].map { |u| collect(bridge.(u), records: extra)[0]['stories'].size })
shared = ['Hokej.cz 𝕏🔁  :', 'Fotbalové přestupy 𝕏💬 svůj post:']
check('sdílený příspěvek z X se nepočítá', [0, 0], shared.map { |head| collect(bridge.('forum24', "#{head}\n#{BRIDGE}"))[0]['stories'].size })
late = [row('novinkycz', 80, BRIDGE), row('idnescz', 79, BRIDGE), row('denikcz', 78, BRIDGE), row('echo24cz', 40, BRIDGE)]
check('po 30 hodinách ticha začíná nová událost', 0, collect(noise + late)[0]['stories'].size)

puts '--- Kauzy: spojení událostí ---'
def events_of(result) = result['stories'].map { |s| s['e'].size }.sort
users = %w[novinkycz idnescz denikcz echo24cz]
def wave(users, hours_ago, text) = users.each_with_index.map { |u, i| row(u, hours_ago - (i * 0.1), text) }
other = wave(users, 3, 'Jeskyňáři objevili pod Pálavou podzemní jezero s neznámými korýši')
sequels = ['Trosky mostu Zeleňák odklidí jeřáb, silničáři slibují náhradní lávku',
           'Starosta kvůli tragédii na mostě Zeleňák rezignoval, radní hledají nástupce',
           'Vyšetřovatelé viní z pádu mostu Zeleňák korozi lan, znalec varoval předem',
           'Ministr dopravy přislíbil u mostu Zeleňák peníze, opozice žádá audit',
           'Kameraman natočil dronem Zeleňák z výšky, záběry obletěly internet',
           'Pojišťovna vyplatí rodinám Zeleňák odškodné do Velikonoc',
           'Potápěči vytáhli pod troskami Zeleňák nákladní vůz s dřevem',
           'Architekti kreslí nový Zeleňák, soutěž vypíše krajský úřad']
start = wave(users, 20, BRIDGE)
check('jméno ve dvou událostech samo nespojuje', [1, 1, 1],
      events_of(collect(noise + start + wave(users, 16, sequels[0]) + other)[0]))
after = ->(count) { sequels.first(count).each_with_index.flat_map { |text, i| wave(users, 17 - (i * 2), text) } }
check('jméno v osmi událostech spojí kauzu, cizí věc zůstane stranou', [1, 8], events_of(collect(noise + start + after[7] + other)[0]))
check('jméno v sedmi událostech ještě ne', [1] * 8, events_of(collect(noise + start + after[6] + other)[0]))
again = wave(users, 90, BRIDGE) + wave(users, 1, BRIDGE)
check('stejná věc se spojí i po dvou dnech ticha', [2], events_of(collect(noise + again)[0]))
check('po pěti dnech už ne', [1, 1], events_of(collect(noise + wave(users, 150, BRIDGE) + wave(users, 1, BRIDGE))[0]))
check('po dvou dnech ticha samotné jméno nestačí', [1, 8], events_of(collect(noise + wave(users, 90, BRIDGE) + after[8])[0]))

daily = ['Premiér Babiš podepsal smlouvu na nové vrtulníky pro záchranáře', 'Důchodci kritizují návrh, který Babiš poslal sněmovně',
         'Na dálnici u Humpolce uvázla kolona, kterou projížděl Babiš', 'Zemědělci přivezli Babiš dostal od nich koš jablek',
         'Koncert filharmonie navštívil Babiš s norským velvyslancem', 'Soud zamítl žalobu, kterou podal Babiš na vydavatele knihy',
         'Fotbalisté Teplic pozvali Babiš slíbil výkop zápasu', 'Archeologům v Mikulčicích přispěl Babiš na vykopávky']
check('jméno, které je ve zprávách pořád, kauzy nespojuje', [1] * 8,
      events_of(collect(noise + daily.each_with_index.flat_map { |text, i| wave(users, 20 - (i * 2), text) })[0]))

# Přímo na daných podobnostech: 0,3 stačí do 48 hodin, potom až 0,4 a společné jméno nepřidá nic
def linked(similarity, silence_hours, names = [])
  half = Math.sqrt(similarity / 2.0) # dvě různá společná slova, ať rozhoduje jen podobnost
  a = { centroid: { 'most' => half, 'reka' => half }, from: 0, to: 0, names: names, posts: [] }
  Catalog::Radar::Clusterer.new.send(:merge, [a, a.merge(from: silence_hours * HOUR, to: silence_hours * HOUR)]).size == 1
end
check('podobnost 0,3 do 48 hodin spojí', true, linked(0.3, 40))
check('podobnost 0,3 po 60 hodinách nespojí', false, linked(0.3, 60))
check('ani se společným jménem', false, linked(0.3, 60, ['zelenak']))
check('podobnost 0,45 po 60 hodinách spojí', true, linked(0.45, 60))

# Jediná společná věc nestačí, i když má dvě slova
def related(first, second, shared, names = [[], []])
  a, b = [first, second].zip(names).map do |titles, own|
    { centroid: shared, from: 0, to: 0, names: own, posts: titles.map { |t| { title: t, rest: '' } } }
  end
  Catalog::Radar::Clusterer.new.send(:merge, [a, b]).size == 1
end
heat = ['Rekordní horko zažil Tel Aviv', 'V Tel Aviv padl teplotní rekord']
protest = ['Protesty zaplnily Tel Aviv', 'Policie v Tel Aviv zatýkala demonstranty']
place = { 'tel' => 0.45, 'aviv' => 0.4 }
check('jedno společné slovo nespojí', false, related(['Medvěd napadl muže'], ['V Rusku loví medvěd'], { 'medved' => 0.6 }))
check('společné místo o dvou slovech nespojí', false, related(heat, protest, place))
check('místo a k němu ještě děj spojí', true, related(heat, protest, place.merge('rekord' => 0.25)))
check('slabá další shoda nestačí', false, related(heat, protest, place.merge('rekord' => 0.15)))
apart = [['Tel hlásí horko', 'Aviv hlásí horko'], ['Tel protestuje', 'Aviv protestuje']]
check('stejná slova, která vedle sebe nestojí, jsou dvě shody', true, related(*apart, place))
rarely = [['Tel Aviv hlásí horko', 'Tel hlásí Aviv'], ['Tel protestuje', 'Aviv protestuje, ale Tel ne']]
check('slovo, které vedle stojí jen občas, je další shoda', true, related(*rarely, place))
check('jméno jen ve dvou událostech výjimku nemá', false, related(heat, protest, place, [['aviv'], ['aviv']]))

puts '--- Výběr zpráv ---'
only_media = three + [row('ministerstvo', 3, BRIDGE)]
check('úřad není redakce', 0, collect(noise + only_media)[0]['stories'].size)
check('do dotazu jdou jen redakce', false, conn.params[1].split(',').include?('ministerstvo'))
check('dotaz začíná před 7 dny', NOW - (7 * 86_400), conn.params[0])
check('dotaz má časový limit a zase ho zruší', ["SET statement_timeout TO '30s'", :query, 'RESET statement_timeout'], conn.commands)
check('účty se připojují až k vybraným příspěvkům', 2, conn.sql[/\A.*accounts a/m].scan('AS MATERIALIZED').size)
broken = StubConn.new(RuntimeError.new('timeout'))
error = begin
  Catalog::Radar::Collector.new(conn: broken, records: RECORDS, now: Time.at(NOW)).collect
rescue RuntimeError => e
  e.message
end
check('chyba dotazu projde ven a limit se zruší', ['timeout', 'RESET statement_timeout'], [error, broken.commands.last])
check('dennikn je slovensky i s výchozí češtinou v katalogu', 'sk',
      collect(noise + three + [row('dennikn', 3, BRIDGE)])[0]['stories'].first&.dig('e', 0, 'p', -1, 'l'))
check('krátký titulek se vynechá', 0, collect(noise + three + [row('echo24cz', 3, 'Most spadl')])[0]['stories'].size)
twice = row('echo24cz', 3, BRIDGE)
check('stejný příspěvek dvakrát = jednou', 4, collect(noise + three + [twice, twice.dup])[0]['stories'].first&.dig('e', 0, 'p')&.size)
check('žádné zprávy = prázdný Radar', [], collect([])[0]['stories'])
check('žádné redakce = bez dotazu', [[], nil], collect(four, records: []).then { |r, c| [r['stories'], c.sql] })
begin
  Catalog::Radar::Collector.new(conn: nil, records: [], schema: 'x; DROP TABLE y')
  check('nevalidní schéma odmítnuto', true, false)
rescue ArgumentError
  check('nevalidní schéma odmítnuto', true, true)
end

puts '--- Titulek a odkaz ---'
dressed = [row('novinkycz', 5, "🚨 #{BRIDGE}\nhttps://example.cz/x", url: 'https://www.example.cz/a?utm_source=x&id=5&utm_medium=y#kotva'),
           row('idnescz', 4, BRIDGE), row('denikcz', 3, BRIDGE), row('echo24cz', 2, "ONLINE #{BRIDGE}")]
post = collect(noise + dressed)[0]['stories'].first['e'].first
check('emotikon z titulku zmizí', BRIDGE, post['p'].first['n'])
check('z odkazu zmizí měření a kotva, parametr zůstane', 'https://www.example.cz/a?id=5', post['p'].first['url'])
check('název události není přenos', BRIDGE, post['n'])
long = "#{BRIDGE} #{'a další podrobnosti ' * 12}"
name = collect(noise + users.map { |u| row(u, 3, long) })[0]['stories'].first['e'].first['n']
check('dlouhý titulek se zkrátí na celé slovo', true, name.length <= 150 && name.end_with?('…') && long.start_with?(name.chop))

main = ->(czech, slovak) { Catalog::Radar::Language.main((1..czech).map { |i| ["c#{i}", 'cs'] } + (1..slovak).map { |i| ["s#{i}", 'sk'] }) }
check('jazyk události: slovenština až při jasné převaze', %w[cs cs cs sk sk sk],
      [main.(6, 4), main.(5, 5), main.(6, 7), main.(4, 6), main.(3, 8), main.(0, 4)])
check('víc zpráv jednoho vydavatele se nepočítá', 'cs', Catalog::Radar::Language.main([%w[a cs], %w[b sk], %w[b sk], %w[b sk]]))
def headline_language(languages)
  posts = languages.each_with_index.map { |l, i| { publisher: "p#{i}", language: l, t: i, title: BRIDGE, vec: { 'most' => 1.0 } } }
  Catalog::Radar::Collector.new(conn: nil, records: []).send(:headline, { posts: posts, from: 0, to: 9, centroid: { 'most' => 1.0 } })[:language]
end
check('titulek české kauzy je česky, i když je slovenský novější', 'cs', headline_language(%w[cs cs cs cs sk sk]))
check('titulek slovenské kauzy slovensky, i když je český novější', 'sk', headline_language(%w[sk sk sk sk cs cs]))

shown = ->(title) { Catalog::Radar::Collector.new(conn: nil, records: []).send(:display_title, title) }
[' - FOTO', ' – VIDEO', ' - VIDEO, FOTO', ' (video)', ' (FOTO + VIDEO)', ' (video + text)', ' - FOTOGALÉRIA', ' - VIDEO 🎥'].each do |suffix|
  check("koncovka „#{suffix.strip}“ zmizí", BRIDGE, shown.("#{BRIDGE}#{suffix}"))
end
['Biskup o Vianociach (rozhovor)', 'Čo ak je pravda iná? – KOMENTÁR', 'Soud zakázal šířit video', 'Hasiči ukázali foto-video', 'Festival Praha-Foto'].each do |title|
  check("„#{title}“ zůstane celé", title, shown.(title))
end

page = ->(title) { Catalog::Radar::Collector.new(conn: nil, records: []).send(:match_page?, title) }
['Česko - Švýcarsko 0:0. Soupeř měl hned velkou šanci', 'Česko - Norsko. Obhájci vstoupí do MS v roli favoritů', '🏒 Česko – Lotyšsko, druhý zápas juniorů na MS',
 'Mladá Boleslav – České Budějovice v TV: kurzy', 'ONLINE: Česko - Norsko. Junioři hrají první zápas', 'NHL ONLINE: Minnesota - Vegas. Prosadí se Hertl?',
 'Tour de Ski 2027: Program etap a kde sledovat živě'].each { |title| check("stránka zápasu: #{title}", true, page.(title)) }
['Čeští hokejisté vyhráli i třetí zápas. Porazili Švýcarsko 4:1', 'Praha - Koruna před svátky oslabila k oběma měnám, k euru mírněji',
 "Londýn - Jmelí, pod kterým si lidé vyměňují polibky, #{'se může pochlubit prvenstvím ' * 4}", 'Kuba - ostrov, který Trump nezlomil',
 'Kometa vyhrála v Olomouci 2:1 po nájezdech', 'Rusko-ukrajinské příměří skončilo, Kyjev hlásí oběti', 'ON-LINE: USA udeřily na Kubu'].each do |title|
  check("zpráva: #{title[0, 70]}", false, page.(title))
end
check('stránka zápasu se nepočítá mezi zprávy', [1, 0], ['', 'Zeleňák - Bystřička 0:0. '].map { |head| collect(bridge.('forum24', "#{head}#{BRIDGE}"))[0]['stories'].size })
live = ['ŽIVĚ: ', 'ON-LINE: ', 'Kuba USA Online: '].map { |head| "#{head}#{BRIDGE}" } + ["#{BRIDGE}, sledujte přímý přenos"]
check('přenos se nehodí jako název', [true] * 4, live.map { |title| title.match?(Catalog::Radar::Collector::POOR_TITLE) })

puts '--- Titulek, který předběhly události ---'
missing = 'Po nehodě lodí na Bystřičce se pohřešuje kapitán Zeleňák'
dead = 'Kapitán Zeleňák po nehodě lodí na Bystřičce zemřel'
past = { publisher: 'p0', language: 'cs', t: 0, title: missing, vec: { a: 1.0 } }
fresh = lambda do |count, title = dead, hour: 5, **changes|
  (1..count).map { |i| { publisher: "p#{i}", language: 'cs', t: (hour * HOUR) + i, title: title, vec: { b: 1.0 } }.merge(changes) }
end
renewed = ->(posts, head = past) { Catalog::Radar::Overtaken.find([head, *posts], head, skip: Catalog::Radar::Collector::POOR_TITLE)&.dig(:post, :title) }
check('tři vydavatelé stačí, dva ne', [dead, nil], [renewed.(fresh.(3)), renewed.(fresh.(2))])
check('víc článků téhož vydavatele je jeden', nil, renewed.(fresh.(4, publisher: 'p1')))
check('mladší než 3 hodiny nestačí', nil, renewed.(fresh.(3, hour: 2.9)))
check('titulek o hotové věci zůstane', nil, renewed.(fresh.(3), past.merge(title: BRIDGE.sub('hledají', 'našli'))))
check('nedokončený se nenahradí nedokončeným', nil, renewed.(fresh.(3, 'Pátrání pokračuje, kapitán Zeleňák je nezvěstný')))
['Jak kapitán Zeleňák na Bystřičce zemřel', 'Nehoda na Bystřičce: Co víme o smrti kapitána', 'Zemřel kapitán Zeleňák?', "ONLINE #{dead}"].each do |title|
  check("nenahradí ho „#{title}“", nil, renewed.(fresh.(3, title)))
end
check('titulek beze slova společného s původním ho nenahradí', nil, renewed.(fresh.(3, 'Rybáři v šoku, tohle nepamatují')))
['Kapitán Zeleňák začne od příštího roku učit', 'Kapitán Zeleňák sa v najbližších týždňoch rozhodne'].each do |title|
  check("vzdálenou budoucnost nic nepředběhne: #{title}", nil, renewed.(fresh.(3), past.merge(title: title)))
end
alone = fresh.(3).each_with_index.map { |p, i| p.merge(vec: { "x#{i}": 1.0 }) }
check('novou zprávu musí mít i jiný vydavatel', nil, renewed.(alone))
ago = fresh.(3, 'Kapitána Zeleňáka našli živého', hour: 5) + fresh.(3, hour: 20)
check('vybírá se z posledních 12 hodin', [dead, 3], Catalog::Radar::Overtaken.find([past, *ago], past, skip: /\0/).then { |f| [f[:post][:title], f[:posts].size] })
echoes = fresh.(3) + fresh.(3, 'Rybáři v šoku, tohle nepamatují', hour: 20)
check('když jsou poslední jen ohlasy, vezme starší zprávu', dead, renewed.(echoes))
mixed_languages = fresh.(2, 'Kapitán Zeleňák zomrel pri nehode lodí', language: 'sk') + fresh.(1, publisher: 'p3')
check('přednost má jazyk události', dead, renewed.([*mixed_languages, past.merge(publisher: 'p9', t: 60)]))
words = ->(title) { title.match?(Catalog::Radar::Overtaken::UNFINISHED) }
check('co je nedokončené', [true] * 6, ['Fico míří do Moskvy', 'Závodem odstartuje Turné', 'Rusko chystá útok', 'Brankár je nezvestný', 'Trump podepíše zákon', 'Vláda bude jednat'].map(&words))
check('co není', [false] * 4, ['Závod odstartoval v pátek', 'Budějovice vyhrály', 'Hledání skončilo', 'Rozhodnutí padlo'].map(&words))

body = "\nZáchranáři ho vytáhli z Bystřičky až odpoledne, na palubě byl sám a záchrannou vestu neměl."
first_news = [*users, 'aktualnecz', 'forum24', 'pravdask'].map { |u| row(u, 20, missing) }
wreck = first_news + %w[novinkycz idnescz denikcz].map { |u| row(u, 10, "#{dead}#{body}") }
found = collect(noise + wreck)[0]['stories'].first['e'].first
check('do radar.json jde vedle původního titulku i nový s perexem', [missing, dead, true, true],
      [found['n'], found['o']['n'], found['o']['x'].start_with?('Záchranáři'), found['p'].map { |p| p['url'] }.include?(found['o']['from'])])
check('bez vývoje tam není', false, collect(noise + first_news)[0]['stories'].first['e'].first.key?('o'))

puts '--- Nejnovější vývoj ---'
def development(rows) = collect(noise + rows)[0]['stories'].first&.fetch('r')&.transform_values { |p| p['n'] }
start  = wave(users, 40, BRIDGE)
victim = ['Zřícený most Zeleňák má první oběť, hasiči vytáhli z Bystřičky řidiče',
          'Zřícený most Zeleňák má první oběť, potápěči vytáhli z Bystřičky řidiče']
update = [row('novinkycz', 30, victim[0]), row('pravdask', 28, victim[1])]
gossip = row('forum24', 27, 'Dojemný vzkaz: řidič z mostu Zeleňák prý miloval Bystřičku a houpačky')
check('vyhraje nejnovější zpráva, kterou mají dva vydavatelé', { '3' => victim[1], '7' => victim[1] }, development(start + update + [gossip]))
check('zpráva jediného vydavatele se neukáže', {}, development(start + [update[0], gossip]))
check('dva weby jednoho vydavatele nestačí', {}, development(start + [update[0], row('seznamzpravy', 28, victim[0])]))
check('opakovaný titulek není vývoj', {}, development(start + [row('forum24', 30, BRIDGE), row('aktualnecz', 28, BRIDGE)]))
check('do 3 hodin od titulku se nic neukáže', {},
      development(start + [row('novinkycz', 38, victim[0]), row('pravdask', 37.5, victim[1])]))
check('přenos se nevybere', { '3' => victim[1], '7' => victim[1] },
      development(start + update + [row('forum24', 27, "ONLINE #{victim[0]}")]))

# Prahy na předem daných podobnostech: osa a = titulek, ostatní osy = nové informace
L = Catalog::Radar::Latest
def item(publisher, hour, vec, title = 'x') = { publisher: publisher, t: hour * HOUR, vec: vec, title: title }
def pick(newer, head = item('p0', 0, { a: 1.0 })) = L.find([{ posts: [head, *newer], headline: head }], 0)&.fetch(:publisher)
half = Math.sqrt(0.5)
check('shoda pod prahem nepotvrzuje', nil, pick([item('p1', 5, { b: 1.0 }), item('p2', 6, { b: 0.35, c: 0.94 })]))
check('shoda nad prahem potvrzuje', 'p2', pick([item('p1', 5, { b: 1.0 }), item('p2', 6, { b: 0.45, c: 0.89 })]))
check('zpráva blízká titulku se přeskočí, vezme se starší s novinkou', 'p2',
      pick([item('p1', 5, { b: 1.0 }), item('p2', 6, { b: 1.0 }), item('p3', 7, { a: half, b: half })]))
check('titulek ze stejných slov není vývoj', nil,
      pick([item('p1', 5, { b: 1.0 }, 'Rusko chystá masivní útok, varuje Zelenskyj'),
            item('p2', 6, { b: 1.0 }, 'Zelenskyj: Rusko chystá masívny útok')],
           item('p0', 0, { a: 1.0 }, 'Rusko chystá další masivní útok na Ukrajinu, sdělil Zelenskyj')))
long = "Hasiči našli další oběť. #{'Zpráva dál pokračuje podrobnostmi ' * 4}"
check('krátký titulek má přednost před o něco novějším příspěvkem', 'p1',
      pick([item('p1', 5, { b: 1.0 }), item('p2', 7, { b: 1.0 }, long)]))
update = 'Zrútenie bytového domu v Leverkusene si vyžiadalo najmenej dve obete. Záchranári pátrajú po šiestich nezvestných'
check('běžný dvouvětý titulek není dlouhý příspěvek', 'p2',
      pick([item('p1', 5, { b: 1.0 }), item('p2', 7, { b: 1.0 }, update)]))
check('o hodně novější příspěvek vyhraje i dlouhý', 'p2',
      pick([item('p1', 5, { b: 1.0 }), item('p2', 9, { b: 1.0 }, long)]))
text = 'Vlhová se v Gosau propadla z pátého na 27. místo. V jedné bráně druhého kola udělala chybu a na dalších číslech ztratila skoro všechno, co měla.'
check('dlouhý příspěvek skončí celou větou, pořadí 27. ji neukončí', text[/\A.*?místo\./], L.whole_sentence(text))
check('krátký titulek zůstane celý', 'Nehoda na D1. Dálnice stojí', L.whole_sentence('Nehoda na D1. Dálnice stojí'))
check('potvrzení musí být taky novější než titulek', nil, pick([item('p1', 1, { b: 1.0 }), item('p2', 6, { b: 1.0 })]))

puts '--- Perex ---'
def excerpt(rest, title = 'Jiný titulek článku o mostě') = Catalog::Radar::Excerpt.text({ title: title, rest: rest })
first  = 'Hasiči v noci vytáhli z řeky Bystřičky nákladní auto, které spadlo z mostu Zeleňák.'
second = 'Podle starosty byl most v havarijním stavu.'
check('celé věty zůstanou', "#{first} #{second}", excerpt("\n #{first} #{second}"))
check('hashtagy, emotikony, fotograf a místo zmizí', first, excerpt("\n ➡️ Zlín (Česko) - #{first} 👉🏻 #most #zpravy | 📸 Reuters"))
check('víc měst před pomlčkou zmizí', first, excerpt("Brasília/Mexiko/Ottawa/Canberra - #{first}"))
check('jméno fotografa zmizí', first, excerpt("#{first} 📸 Snímek pořídil Karel Novák."))
check('krátký zbytek není perex', nil, excerpt('Správu aktualizujeme.'))
check('samé hashtagy nejsou perex', nil, excerpt('#domace #tnlive ' * 8))
check('perex neopakuje titulek', nil, excerpt(first, "#{first[0, 40]} a dál"))
check('dlouhý text skončí celou větou', "#{first} #{second}", excerpt("#{first} #{second} #{'Dál pokračuje jen samá vata ' * 8}"))
check('uříznutý konec se vynechá', first, excerpt("#{first} Šéf hasičů, který v únoru vydal…"))
check('výpustka za hotovou větou zmizí', first, excerpt("#{first}…"))
endless = excerpt('Dál pokračuje jen samá vata, ' * 12)
check('bez celé věty se zkrátí na slovo', [true, true, false], [endless.length <= 250, endless.end_with?('…'), endless.end_with?(',…')])
check('zkratka větu nekončí', true, excerpt("#{'Obce kolem řeky čekají na pomoc a chtějí peníze ' * 2}např. Zeleňák #{'a dál samá vata ' * 12}").length > 200)

# @param rest [Hash] účet => perex; hodiny ubývají, poslední účet je nejnovější
def excerpt_of(users, rest, titles = {})
  rows = users.each_with_index.map { |u, i| row(u, 5 - (i * 0.1), [titles[u] || BRIDGE, rest[u]].compact.join("\n")) }
  event = collect(noise + rows)[0]['stories'].first['e'].first
  [event['n'], event['p'].select { |p| p.key?('x') }.map { |p| p.values_at('u', 'x') }]
end
outlets = %w[novinkycz idnescz denikcz echo24cz aktualnecz forum24 dennikn pravdask]
third = 'Záchranáři ráno našli u mostu Zeleňák v řece Bystřičce ještě druhé auto.'
name, found = excerpt_of(outlets, outlets.to_h { |u| [u, u == 'forum24' ? third : first] })
check('perex je jen jeden a z článku v titulku, i když je jiný novější', [BRIDGE, [['aktualnecz', first]]], [name, found])
check('titulek bez perexu: nejnovější ve stejném jazyce', [['echo24cz', third]],
      excerpt_of(outlets, 'novinkycz' => first, 'echo24cz' => third, 'pravdask' => second * 2).last)
check('když perex v jazyce titulku není, vezme se jiný', [['dennikn', first]], excerpt_of(outlets, 'dennikn' => first).last)
check('událost bez perexu', [], excerpt_of(outlets, {}).last)

puts '--- Oblasti ---'
T = Catalog::Radar::Topics
{ 'https://www.idnes.cz/zpravy/zahranicni/clanek-x' => 'news',
  'https://www.lidovky.cz/byznys/banka.A26' => 'business',
  'https://www.novinky.cz/clanek/ekonomika-cnb-snizila-sazby-123' => 'business',
  'https://www.pravda.sk/spravy/kultura/clanok/1-film' => 'culture',
  'https://hnonline.sk/style/kultura/96320368-x' => 'culture',
  'https://isport.blesk.cz/clanek/fotbal/1/x.html' => 'sport',
  'https://denikn.cz/minuta/2533939/' => nil,
  'https://twitter.com/sport/status/1' => nil,
  'https://www.echo24.cz/sport' => nil,   # poslední část cesty je článek
  'nesmysl bez adresy' => nil, nil => nil }.each { |url, topic| check("rubrika #{url.inspect}", topic, T.section(url)) }
def topic(urls, family: 'news') = Catalog::Radar::Topics.story(urls.map { |u| { url: u, family: family } })
biz  = 'https://www.lidovky.cz/byznys/x'
def titled(titles, url: 'https://www.lidovky.cz/svet/x', family: 'news')
  Catalog::Radar::Topics.story(titles.map { |t| { url: url, family: family, title: t } })
end
plain = 'Vláda schválila rozpočet na příští rok'
check('věda z titulků, i když je rubrika svět', 'science_tech', titled(['Astronauti opravili čerpadlo', 'Oprava na ISS se povedla', plain, plain]))
check('méně než polovina titulků nestačí', 'news', titled(['Astronauti opravili čerpadlo', plain, plain]))
check('titulek má přednost před rubrikou', 'science_tech', titled(['Hackeři ukradli kód umělé inteligence'] * 2, url: 'https://www.lidovky.cz/byznys/x'))
check('sport má přednost před titulkem', 'sport', titled(['Film o fotbalistech Sparty'] * 2, family: 'sport'))
words = ->(title) { Catalog::Radar::Topics::WORDS.find { |_, re| title.match?(re) }&.first }
{ 'Vedci našli nový druh dinosaura' => 'science_tech', 'Zdražil i iPhone 18' => 'science_tech', 'Operačný tím zasahoval v horách' => nil,
  'Zomrel režisér Juraj Jakubisko' => 'culture', 'Zemřela herečka a zpěvačka' => 'culture', 'Romanovi hrozí vězení' => nil,
  'Sondáž veřejného mínění' => nil, 'Nová sonda míří k Marsu' => 'science_tech', 'AIDS se šíří v Africe' => nil,
  'Kosmetika podraží' => nil, 'Kosmická loď se vrátila' => 'science_tech', 'Trump omezí vývoz čipů' => nil,
  'Nová premiéra v opeře' => 'culture', 'Romány Milana Kundery' => 'culture', 'Operátor zdražuje' => nil, 'Novou Miss je studentka z Brna' => nil, 'Kapela Lucie končí' => 'culture', 'Kapelník dechovky' => nil }.each do |title, area|
  check("slova v „#{title}“", area, words.(title))
end
news = 'https://www.lidovky.cz/domov/x'
none = 'https://denikn.cz/minuta/1/'
check('polovina zpráv s rubrikou stačí', 'business', topic([biz, news, none, none]))
check('menšina nestačí', 'news', topic([biz, news, news]))
check('bez rubrik jsou to Zprávy', 'news', topic([none, none]))
check('sport od 35 %', 'sport', topic(['https://www.lidovky.cz/sport/x', news]))
check('sport pod 35 % ne', 'news', topic(['https://www.lidovky.cz/sport/x', news, news]))
check('sportovní účet je sport i bez rubriky', 'sport', topic([none], family: 'sport'))

puts '--- Pohled v katalogu ---'
Dir.mktmpdir do |dir|
  Catalog::Renderer.new.render([], output_dir: dir, account_stubs: false)
  html = File.read(File.join(dir, 'index.html'), encoding: 'UTF-8')
  build = File.read(File.expand_path('../bin/build_catalog.rb', __dir__), encoding: 'UTF-8')
  uploaded = build[/UPLOAD_FILES = %w\[(.*?)\]/m, 1].split
  scripts = html.scan(/<script src="([^"]+)"/).flatten
  check('radar.js se načítá před app.js', %w[radar.js app.js], scripts)
  scripts.each do |s|
    check("#{s} vznikne", true, File.exist?(File.join(dir, s)))
    check("#{s} se nahrává", true, uploaded.include?(s))
  end
  check('přepínač Radar v liště i v menu', 2, html.scan('data-view="radar"').size)
  # O katalogu: každé tlačítko má svou stránku a každý obrázek na ní vznikne a nahraje se
  buttons = html.scan(/data-about="([^"]+)"/).flatten.sort
  check('O katalogu má stránku o Radaru', true, buttons.include?('radar'))
  check('O katalogu: tlačítka a stránky sedí', buttons, html.scan(/data-about-section="([^"]+)"/).flatten.sort)
  images = html[/id="about-view".*?<footer/m].scan(/<img [^>]*src="([^"]+)"/).flatten.uniq
  check('O katalogu: chybějící obrázky', [], images.reject { |i| uploaded.include?(i) && File.exist?(File.join(dir, i)) })
  js = File.read(File.join(dir, 'app.js'), encoding: 'UTF-8') + File.read(File.join(dir, 'radar.js'), encoding: 'UTF-8')
  linkable = js[/case 'asec': if \(\S\^\(([a-z|]+)\)/, 1].to_s.split('|')
  check('O katalogu: na každou stránku vede odkaz', [], buttons - linkable)
  %w[radar-view radar-tabs radar-nav radar-list radar-msg radar-count family-invert].each do |id|
    check("prvek ##{id} je ve stránce i ve skriptu", [1, true], [html.scan(%(id="#{id}")).size, js.include?("'#{id}'")])
  end
end

puts '--- Sběr v buildu ---'
build_source = File.read(File.expand_path('../bin/build_catalog.rb', __dir__), encoding: 'UTF-8')
eval(build_source[/^def collect_radar_json.*?^end/m]) # rubocop:disable Security/Eval
def log(message) = ($log = message)
database = ->(rows) { Struct.new(:conn, :schema).new(StubConn.new(rows), 'zpravobot') }
check('prázdný Radar je chyba', [nil, true], [collect_radar_json(RECORDS, database.([])), $log.include?('žádná kauza')])
check('s kauzou projde', 1, collect_radar_json(RECORDS, database.(noise + four.map { |u| row(u, 0.1, BRIDGE) } + [row('forum24', 0.1, BRIDGE)]))&.fetch(:stories)&.size)
urls = build_source[/^titulka_url = .*?^die '--titulka.*?\n/m]
own = lambda do |url, target, flag|
  ENV['TITULKA_URL'] = url
  options = { target: target, titulka: flag }
  define_singleton_method(:die) { |*, **| throw :died, :konec }
  catch(:died) { eval("#{urls}\ntitulka_url", binding) } # rubocop:disable Security/Eval
ensure
  ENV.delete('TITULKA_URL')
end
check('vlastní web: ostro ano, test jen s --titulka', ['https://t', nil, 'https://t', nil, :konec],
      [own.('https://t', 'prod', false), own.('https://t', 'test', false), own.('https://t', 'test', true), own.('', 'prod', false), own.(nil, 'test', true)])

puts '--- Zkušební web ---'
Dir.mktmpdir do |dir|
  robots = [true, false].map do |noindex|
    Catalog::Renderer.new.render([], output_dir: dir, account_stubs: false, noindex: noindex)
    File.read(File.join(dir, 'index.html'), encoding: 'UTF-8').include?('content="noindex, nofollow"')
  end
  check('noindex má jen zkušební web', [true, false], robots)

  # --web-only a --upload-only nepotřebují databázi; síť zastoupí zapisovač požadavků
  fake = File.join(dir, 'fake_http.rb')
  File.write(fake, <<~'RUBY')
    require 'net/http'
    class Net::HTTP
      def request(req)
        puts "POST #{address}#{req.path[/[^?]+/]} #{req['Authorization'].to_s.split.first}"
        Struct.new(:code, :message).new('201', 'ok')
      end
    end
  RUBY
  config = File.join(dir, 'config')
  FileUtils.mkdir_p(config)
  File.write(File.join(config, 'global.yml'), "infrastructure:\n  catalog_prod_url: https://katalog.example\n")
  build = lambda do |env, *args|
    base = { 'ZBNW_CONFIG_DIR' => config, 'SURFER_URL' => nil, 'SURFER_TEST_URL' => 'https://katalog.example/',
             'SURFER_TEST_DIR' => nil, 'SURFER_TEST_USERNAME' => 'test', 'SURFER_TEST_PASSWORD' => 'test' }
    out, status = Open3.capture2e(base.merge(env), RbConfig.ruby, '-r', fake, File.expand_path('../bin/build_catalog.rb', __dir__),
                                  '--web-only', '--upload-test', '--output', dir, *args)
    [out.scan(/^POST (\S+) (\S*)/), status.exitstatus]
  end
  check('bez podsložky se na ostrou adresu nic nenahraje', [[], 2], build.call({}))
  posts, code = build.call('SURFER_TEST_DIR' => '/zkouska/')
  check('s podsložkou projde', 0, code)
  check('všechny soubory jdou do podsložky, jménem a heslem', [true, true],
        [posts.size > 5, posts.all? { |path, auth| path.start_with?('katalog.example/api/files/zkouska/') && auth == 'Basic' }])
  check('--titulka bez adresy skončí', [[], 2], build.call({ 'SURFER_TEST_DIR' => 'zkouska', 'TITULKA_URL' => nil }, '--titulka'))
  posts, = build.call('SURFER_TEST_DIR' => 'zkouska', 'SURFER_TEST_PASSWORD' => nil, 'SURFER_TEST_TOKEN' => 'x')
  check('bez hesla se použije token', ['Bearer'], posts.map(&:last).uniq)
end

puts
if $failures.zero?
  puts '=' * 50
  puts '✅ All Radar tests passed!'
  puts '=' * 50
  exit 0
else
  puts "❌ #{$failures} test(s) failed"
  exit 1
end
