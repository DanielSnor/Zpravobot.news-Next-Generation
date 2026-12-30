#!/usr/bin/env ruby
# frozen_string_literal: true

# Radbot: co a kdy ohlásí (Announcer) a že zkušebně píše jen přes @titulka sledujícím (BetaSender)
#
# Usage: ruby test/test_catalog_radbot.rb

ENV['TZ'] = 'Europe/Prague'
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'json'
require 'open3'
require 'socket'
require 'tmpdir'
require 'catalog/radar/announcer'
require 'catalog/titulka/cards'
require 'catalog/radar/beta_sender'

$failures = 0
def check(name, expected, actual)
  ok = expected == actual
  $failures += 1 unless ok
  puts "#{ok ? '✅' : '❌'} #{name}#{": expected=#{expected.inspect} actual=#{actual.inspect}" unless ok}"
end

HOUR = 3600
NOON = Time.new(2026, 12, 28, 12, 0, 0)
TITLE = 'Most přes řeku se zřítil, hasiči hledají řidiče'

def item(id, publisher, time, title: TITLE, lang: 'cs', url: nil)
  { 'u' => publisher, 'v' => publisher, 'l' => lang, 't' => time.to_i, 'n' => title, 'url' => url || "https://#{publisher}.example/#{id}" }
end

# Událost: `count` vydavatelů po `gap` minutách, poslední v čase `last`
def event(id, count, last, gap: 10, title: TITLE)
  posts = Array.new(count) { |i| item(id, "web#{i}", last - ((count - 1 - i) * gap * 60), title: title) }
  { 'n' => title, 'l' => 'cs', 'url' => posts[0]['url'], 'p' => posts }
end

def radar(*stories) = { 'stories' => stories.map { |events| { 'id' => '1', 'f' => 'news', 'e' => events } } }

def run(radar, now, state = {}, **options)
  announcer = Catalog::Radar::Announcer.new(radar: radar, names: { 'web0' => ':bot: Web Nula' }, state: JSON.parse(JSON.generate(state)), now: now, **options)
  [announcer.call, JSON.parse(JSON.generate(announcer.state))]
end
def kinds(found) = found.map { |d| [d['what'], d['why']].compact.join(' ') }

puts '--- Hranice ---'
check('10 vydavatelů za 6 hodin se ohlásí', ['post'], kinds(run(radar([event('a', 10, NOON)]), NOON)[0]))
check('9 nestačí', [], kinds(run(radar([event('a', 9, NOON)]), NOON)[0]))
check('10 rozložených do 9 hodin nestačí', [], kinds(run(radar([event('a', 10, NOON, gap: 60)]), NOON)[0]))
same = event('a', 10, NOON)
same['p'].each { |p| p['v'] = 'jeden' }
check('víc účtů téhož vydavatele je jeden', [], kinds(run(radar([same]), NOON)[0]))
halves = [event('a', 6, NOON), event('b', 6, NOON, title: 'Starosta kvůli mostu rezignoval na funkci')]
check('počítá se událost, ne celá kauza', [], kinds(run(radar(halves), NOON)[0]))
check('hranici jde změnit', ['post'], kinds(run(radar([event('a', 8, NOON, gap: 120)]), NOON, publishers: 8, hours: 24)[0]))

puts '--- Kdy ---'
check('co je hotové přes 3 hodiny, už se neohlásí', ['skip pozdě'], kinds(run(radar([event('a', 10, NOON)]), NOON + (3 * HOUR) + 60)[0]))
check('do 3 hodin ano', ['post'], kinds(run(radar([event('a', 10, NOON)]), NOON + (3 * HOUR) - 60)[0]))
night = Time.new(2026, 12, 28, 23, 30)
check('v noci nic', [], kinds(run(radar([event('a', 10, night)]), night)[0]))
check('v noci se nic neoznačí za hotové', [], run(radar([event('a', 10, night)]), night)[1]['done'])
check('večerní událost počká do rána', ['post'], kinds(run(radar([event('a', 10, night)]), Time.new(2026, 12, 29, 7, 47))[0]))
dawn = Time.new(2026, 12, 29, 3, 0)
check('noční taky', ['post'], kinds(run(radar([event('a', 10, dawn)]), Time.new(2026, 12, 29, 7, 47))[0]))
check('v 21:47 ještě píše', ['post'], kinds(run(radar([event('a', 10, Time.new(2026, 12, 28, 21, 40))]), Time.new(2026, 12, 28, 21, 47))[0]))

morning = Time.new(2026, 12, 29, 7, 47)
evening = ->(hour, minute) { radar([event('a', 10, Time.new(2026, 12, 28, hour, minute))]) }
check('po posledním večerním běhu počká do rána', [['post']] * 3, [[21, 50], [21, 59], [21, 10]].map { |t| kinds(run(evening.(*t), morning)[0]) })
check('dřívější večerní už ne', ['skip pozdě'], kinds(run(evening.(20, 50), morning)[0]))

puts '--- Podruhé ---'
_, state = run(radar([event('a', 10, NOON)]), NOON)
check('totéž se neohlásí znovu', [], kinds(run(radar([event('a', 10, NOON)]), NOON + HOUR, state)[0]))
grown = event('a', 10, NOON)
grown['p'] += event('nove', 20, NOON + HOUR, gap: 1)['p']
grown_state = run(radar([grown]), NOON + HOUR, state)
check('ani když mezitím narostlo', [], kinds(grown_state[0]))
check('nové články se k události zapamatují', 30, grown_state[1]['done'][0]['urls'].size)
follow = event('b', 10, NOON + (7 * HOUR), title: 'Starosta kvůli mostu rezignoval na funkci')
found, = run(radar([event('a', 10, NOON), follow]), NOON + (7 * HOUR), state)
check('další událost kauzy je odpověď', [['reply'], TITLE], [kinds(found), found[0]['under']])
early = event('b', 10, NOON + (5 * HOUR), title: 'Starosta kvůli mostu rezignoval na funkci')
both = radar([event('a', 10, NOON), early])
found, waiting = run(both, NOON + (5 * HOUR), state)
check('do 6 hodin čeká a nic se nezapíše jako hotové', [['wait krátce po předchozím'], 1], [kinds(found), waiting['done'].size])
check('po 6 hodinách odejde', ['reply'], kinds(run(both, NOON + (6 * HOUR), waiting)[0]))
soon = event('b', 10, NOON + (30 * 60), title: 'Starosta kvůli mostu rezignoval na funkci')
check('i když na pauzu čekala přes 3 hodiny', ['reply'], kinds(run(radar([event('a', 10, NOON), soon]), NOON + (6 * HOUR), state)[0]))
check('ale ne donekonečna', ['skip pozdě'], kinds(run(radar([event('a', 10, NOON), soon]), NOON + (9.5 * HOUR), state)[0]))
newer = event('c', 10, NOON + (2 * HOUR), title: 'Počet obětí zříceného mostu stoupl na osm')
found, = run(radar([event('a', 10, NOON), soon, newer]), NOON + (6 * HOUR), state)
check('z čekajících vyhraje nejnovější', [['skip má novější pokračování', 'reply'], 'Počet obětí zříceného mostu stoupl na osm'], [kinds(found), found[1]['title']])
# Událost, kterou Radar složil až po dni, se pauzou neomlazuje
shifted = state.merge('done' => state['done'].map { |d| d.merge('at' => d['at'] + (18 * HOUR)) })
check('pauza neomladí starou událost', ['skip pozdě'], kinds(run(radar([event('a', 10, NOON), soon]), NOON + (25 * HOUR), shifted)[0]))
check('jiná kauza je nový příspěvek', ['post'], kinds(run(radar([event('a', 10, NOON)], [follow]), NOON + (7 * HOUR), state)[0]))
_, late = run(radar([event('a', 10, NOON)]), NOON + (4 * HOUR))
check('pod neohlášenou událost se neodpovídá', ['post'], kinds(run(radar([event('a', 10, NOON), follow]), NOON + (7 * HOUR), late)[0]))
old = JSON.parse(JSON.generate(state)).tap { |s| s['done'][0]['at'] -= 6 * 86_400 }
check('pod příspěvek starší 6 dní taky ne', ['post'], kinds(run(radar([event('a', 10, NOON), follow]), NOON + (7 * HOUR), old)[0]))

puts '--- Druhá vlna téže události ---'
toll = 'Počet obětí zříceného mostu stoupl na osm, policie má podezřelého'
wave = lambda do |hours, count = 10|
  event('a', 14, NOON).tap { |e| e['p'] += event("vlna#{hours}", count, NOON + (hours * HOUR), title: toll)['p'] }
end
later = NOON + (20 * HOUR)
found, second = run(radar([wave.(20)]), later, state)
check('ohlásí se jako odpověď a s novým titulkem', [['reply'], TITLE, toll], [kinds(found), found[0]['under'], found[0]['title']])
check('odkaz a počet jen z nové vlny', [true, 10], [found[0]['text'][%r{https?://\S+}].end_with?('/vlna20'), found[0]['publishers']])
check('a jen jednou', [], kinds(run(radar([wave.(20)]), later + HOUR, second)[0]))
check('s 9 vydavateli ne', [], kinds(run(radar([wave.(20, 9)]), later, state)[0]))
check('po čtyřech hodinách pod hranicí ještě ne', [], kinds(run(radar([wave.(5.8)]), NOON + (5.8 * HOUR), state)[0]))
unsent = JSON.parse(JSON.generate(state)).tap { |s| s['done'][0]['sent'] = false }
check('když se první vlna neohlásila, je to nový příspěvek', ['post'], kinds(run(radar([wave.(20)]), later, unsent)[0]))
legacy = JSON.parse(JSON.generate(state)).tap { |s| s['done'][0].delete('wave') }
check('starší záznam bez času vlny stačí', [['reply'], []],
      [kinds(run(radar([wave.(20)]), later, legacy)[0]), kinds(run(radar([event('a', 10, NOON)]), NOON + HOUR, legacy)[0])])
steady = (0..5).map { |i| NOON + (i * 4 * HOUR) }
long = event('a', 10, NOON).tap { |e| e['p'] = steady.flat_map { |t| event("v#{t.to_i}", 10, t)['p'] } }
walked = steady.reduce({}) { |s, t| run(radar([long.merge('p' => long['p'].select { |p| p['t'] <= t.to_i })]), t, s)[1] }
check('událost, která hranici drží pořád, se ohlásí jednou', 1, walked['done'].size)
trimmed = long.merge('p' => long['p'].last(20))
check('ani když její začátek z Radaru zmizí', [], kinds(run(radar([trimmed]), steady.last + HOUR, walked)[0]))

puts '--- Text ---'
text = run(radar([event('a', 12, NOON)]), NOON)[0][0]['text']
article, story = text.scan(%r{https?://\S+})
check('první odkaz je článek, druhý kauza v Radaru', [true, "https://katalog.zpravobot.news/#view=radar&story=#{Catalog::Radar::Announcer.mark(article)}"],
      [article.include?('.example/'), story])
script = File.read(File.expand_path('../lib/catalog/templates/radar.js', __dir__), encoding: 'UTF-8')[/  function mark\(url\) \{.*?\n  \}/m]
address = 'https://web.example/článek?a=1&b=ž'
if system('which node > /dev/null 2>&1')
  computed, = Open3.capture2('node', '-e', "#{script}\nprocess.stdout.write(mark(process.argv[1]))", address)
  check('stránka počítá stejnou značku', computed, Catalog::Radar::Announcer.mark(address))
end
check('značka FNV-1a', 'e40c292c', Catalog::Radar::Announcer.mark('a'))
check('počet dalších', true, text.include?("a\u00A08 dalších."))
check('do pěti „další“', true, run(radar([event('a', 7, NOON)]), NOON, publishers: 7)[0][0]['text'].include?("a\u00A03 další."))
check('beze zbytku bez počtu', true, run(radar([event('a', 4, NOON)]), NOON, publishers: 4)[0][0]['text'].match?(/i\u00A0web\d, web\d, web\d\.$|i\u00A0Web Nula, web\d, web\d\.$/))
check('jméno bez zkratek emoji', true, text.include?('Web Nula'))
titulka = run(radar([event('a', 12, NOON)]), NOON, story_url: 'https://x.example/titulka/#zprava-')[0][0]['text']
check('odkaz může vést na detail v Titulce', "https://x.example/titulka/#zprava-#{Catalog::Radar::Announcer.mark(article)}", titulka.lines.last)
def chosen(*titles, **changes)
  e = event('a', 10, NOON)
  titles.each_with_index { |t, i| e['p'][i]['n'] = t }
  yield e['p'] if block_given?
  run(radar([e]), NOON, **changes)[0][0]
end
odd = chosen(*(['ONLINE: Most přes řeku se zřítil, sledujte s námi'] * 9))
check('přenos se jako titulek nevybere', TITLE, odd['title'])
check('ani otázka', TITLE, chosen(*(['Proč se most přes řeku zřítil tak rychle?'] * 9))['title'])
check('ani useknutý text', TITLE, chosen(*(["#{TITLE} a potápěči…"] * 9))['title'])
social = chosen { |posts| posts.last(9).each { |p| p['url'] = "https://www.facebook.com/#{p['u']}" } }
check('odkaz vede na web, ne na síť', true, social['text'].include?('https://web0.example/a'))
def picked(...) = chosen(...)['text'][%r{https?://\S+}]
slovak = ->(posts, users) { posts.each { |p| p['l'] = 'sk' if users.include?(p['u']) } }
check('česká událost má český článek, i když je slovenský novější', 'https://web7.example/a', picked { |posts| slovak.(posts, %w[web8 web9]) })
check('slovenská událost má slovenský', 'https://web8.example/a', picked { |posts| slovak.(posts, (0..8).map { |i| "web#{i}" }) })
own = ['Starosta přerušil dovolenou', 'Kraj svolal krizový štáb', 'Řeka tu stoupá od rána', 'Silničáři chystají objížďku přes les',
       'Svědek popsal děsivý rachot', 'Historie jedné dřevěné lávky'].map { |t| "#{t} kvůli neštěstí" }
check('okrajový článek ve správném jazyce nevyhraje', TITLE, chosen(*own) { |posts| slovak.(posts, %w[web6 web7 web8 web9]) }['title'])
cardless = %w[www.novinky.cz www.sport.cz www.seznamzpravy.cz dennikn.sk www.irozhlas.cz news.refresher.cz hrot24.cz domov.sme.sk]
check('web bez náhledové karty se nevybere', 'https://web1.example/a',
      picked { |posts| posts.last(8).zip(cardless) { |p, host| p['url'] = "https://#{host}/clanek/#{p['u']}" } })
check('když jiný není, vybere se i ten', true, picked { |posts| posts.each { |p| p['url'] = "https://www.novinky.cz/clanek/#{p['u']}" } }.include?('novinky.cz'))
check('agenturní město se vynechá', TITLE, chosen(*(["Praha - #{TITLE}"] * 10))['title'])
check('ani výpustka za hotovou větou', "#{TITLE}.", chosen(*(["#{TITLE}. …"] * 10))['title'])
_, used = run(radar([event('a', 10, NOON)]), NOON)
first = used['done'][0]['publisher']
again, = run(radar([event('c', 10, NOON + HOUR, title: 'Vláda schválila rozpočet na příští rok')]), NOON + HOUR, used)
check('dvakrát za sebou nepíše z téhož webu', false, again[0]['text'].include?("https://#{first}.example"))

puts '--- Odesílání ---'
sent = []
sender = ->(*args) { sent << args; "id#{sent.size}" }
_, state = run(radar([event('a', 10, NOON)]), NOON, sender: sender)
run(radar([event('a', 10, NOON), follow]), NOON + (7 * HOUR), state, sender: sender)
check('odpověď zná id předchozího příspěvku', [nil, 'id1'], sent.map { |s| s[1] })
broken = ->(*) { raise 'výpadek' }
failed, after = run(radar([event('a', 10, NOON)]), NOON, sender: broken)
check('výpadek se zapíše', ['failed výpadek'], kinds(failed))
check('a příště se zkusí znovu', ['post'], kinds(run(radar([event('a', 10, NOON)]), NOON + HOUR, after, sender: sender)[0]))
sent.clear
run(radar([event('a', 10, NOON)]), NOON + (4 * HOUR), sender: sender)
check('přeskočené se neodesílá', [], sent)

# Pád uprostřed běhu: co odešlo, je ve stavu uložené
kept = []
crash = ->(*) { sent.size == 1 ? raise(Interrupt) : (sent << 1; 'id1') }
pair = [event('a', 10, NOON - 600)], [event('c', 10, NOON, title: 'Vláda schválila rozpočet na příští rok')]
begin
  run(radar(*pair), NOON, sender: crash, saved: ->(current) { kept << JSON.parse(JSON.generate(current)) })
rescue Interrupt
  nil
end
check('stav se uloží po každém příspěvku', [1, ['id1']], [kept.size, kept.last['done'].map { |d| d['id'] }])
check('po pádu odejde jen ten druhý', ['post'], kinds(run(radar(*pair), NOON + HOUR, kept.last)[0]))

class StubPublisher
  attr_reader :calls

  def initialize(username) = (@username = username; @calls = [])
  def verify_credentials = { 'username' => @username }
  def publish(text, **options) = (@calls << [text, options]; { 'id' => '42' })
end
publisher = StubPublisher.new('titulka')
check('vrací id', '42', Catalog::Radar::BetaSender.new(publisher).call('text', 'id1', 'https://x.example/1', 'sk'))
check('jen sledujícím, jako odpověď a s klíčem', { visibility: 'private', in_reply_to_id: 'id1', idempotency_key: 'radbot-https://x.example/1', language: 'sk' },
      publisher.calls[0][1])
other = StubPublisher.new('betabot')
refused = begin
  Catalog::Radar::BetaSender.new(other).call('text', nil, 'k', 'cs')
rescue RuntimeError => e
  e.message
end
check('přes jiný účet neodešle', [true, []], [refused.include?('betabot'), other.calls])

# Předchozí příspěvek někdo smazal
picky = Class.new(StubPublisher) do
  attr_accessor :code

  def publish(text, **options)
    super
    raise Zpravobot::PublishError.new('chyba', status_code: code) if options[:in_reply_to_id]

    { 'id' => '43' }
  end
end.new('titulka')
picky.code = 404
check('odpověď na smazaný příspěvek odejde samostatně', ['43', ['id1', nil]],
      [Catalog::Radar::BetaSender.new(picky).call('text', 'id1', 'k', 'cs'), picky.calls.map { |c| c[1][:in_reply_to_id] }])
picky.code = 422
picky.calls.clear
other_error = begin
  Catalog::Radar::BetaSender.new(picky).call('text', 'id1', 'k', 'cs')
rescue Zpravobot::PublishError => e
  e.status_code
end
check('po jiné chybě se nic neposílá podruhé', [422, 1], [other_error, picky.calls.size])

puts '--- Karta z Titulky ---'
# Web, který drží nahrané soubory. $broken: :upload = odmítne nahrání, :page = stránku neukáže, :old = ukáže starou
$files = {}
$requests = []
$broken = nil
web = TCPServer.new('127.0.0.1', 0)
Thread.new do
  loop do
    client = web.accept
    method, path = client.gets.split
    headers = {}
    while (line = client.gets.strip) != ''
      key, value = line.split(': ', 2)
      headers[key.downcase] = value
    end
    body = client.read(headers['content-length'].to_i).to_s.force_encoding('UTF-8')
    $requests << [method, path, headers['authorization']]
    file = path[%r{\A/api/files/([^?]+)}, 1]
    code, answer = case method
                   when 'POST' then $broken == :upload ? [401, ''] : ($files[file] = body[/\r\n\r\n(.*)\r\n--/m, 1]; [201, ''])
                   when 'DELETE' then $broken == :upload ? [500, ''] : [$files.delete(file) ? 200 : 404, '']
                   when 'GET' then $broken == :old ? [200, 'stará verze'] : ($files[path.delete_prefix('/')] && $broken != :page ? [200, $files[path.delete_prefix('/')]] : [404, ''])
                   end
    client.write "HTTP/1.1 #{code} X\r\nContent-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}"
    client.close
  end
end
home = "http://127.0.0.1:#{web.addr[1]}/zkouska/titulka/"
cards = Catalog::Titulka::Cards.new(home, user: 'jmeno', password: 'heslo')
MARK = ->(url) { Catalog::Radar::Announcer.mark(url) }
sent.clear
with_excerpt = event('a', 12, NOON)
with_excerpt['p'][2]['x'] = 'Perex <s> „uvozovkami“ & znaky.'
found, state = run(radar([with_excerpt]), NOON, sender: sender, cards: cards)
text = sent[0][0]
links = text.scan(%r{https?://\S+})
mark = links[0][/(\h{8})\.html\z/, 1]
check('jediný odkaz vede na stránku s kartou', ["#{home}z/#{mark}.html"], links)
check('značka patří článku z titulku', true, with_excerpt['p'].any? { |p| MARK.(p['url']) == mark })
check('text: titulek, kdo píše, odkaz', [TITLE, '', "a\u00A09 dalších."], [*text.lines(chomp: true).first(2), text.lines(chomp: true)[2][/a\u00A0\d+ .*/]])
check('první je redakce, od které je titulek', MARK.("https://#{text[/Píše o\u00A0tom (web\d+|Web Nula),/, 1].sub('Web Nula', 'web0')}.example/a"), mark)
page = $files["zkouska/titulka/z/#{mark}.html"]
meta = ->(name, html = page) { CGI.unescapeHTML(html[/property="og:#{name}" content="([^"]*)"/, 1]) }
check('karta', ["Titulka …\u00A0jen to hlavní", 'Co o tom píše 12 redakcí', 'Perex <s> „uvozovkami“ & znaky.', "#{home}karta.png"], %w[site_name title description image].map(&meta))
short = event('a', 12, NOON, title: 'Trump mluvil s Putinem. „V Kyjevě“ hoří a v USA sněží')
check('předložka nezůstane na konci řádku', "Trump mluvil s\u00A0Putinem. „V\u00A0Kyjevě“ hoří a\u00A0v\u00A0USA sněží",
      run(radar([short]), NOON, cards: cards)[0][0]['text'].lines(chomp: true).first)
check('odstavec po jednopísmenném slově zůstane', "vitamin A\n\nX", Catalog::Radar::Announcer.allocate.send(:no_orphans, "vitamin A\n\nX"))
check('cizí text je ošetřený', false, page.include?('<s>'))
check('stránka čtenáře přesune na detail', [true, true], [page.include?("location.replace('../#zprava-#{mark}')"), page.include?(%(<a href="../#zprava-#{mark}">))])
check('nejdřív nahrát, pak ověřit', %w[POST GET], $requests.map(&:first))
check('heslo jen k nahrání', ["Basic #{['jmeno:heslo'].pack('m0')}", nil], $requests.map(&:last))
check('karta se povedla', nil, found[0]['card_failed'])
card = ->(posts, source = posts[0]) { cards.card(source, posts) }
check('čtyři redakce', 'Co o tom píšou 4 redakce', meta.('title', cards.render(card.(with_excerpt['p'].first(4)))))
check('bez perexu obecná věta', Catalog::Titulka::Cards::DEFAULT, meta.('description', cards.render(card.(event('a', 4, NOON)['p']))))
mixed = event('a', 4, NOON)['p']
mixed[1]['x'] = 'Český perex'
mixed[3].merge!('l' => 'sk', 'x' => 'Slovenský perex')
check('perex radši v jazyce titulku', 'Český perex', card.(mixed)[:excerpt])
check('a nejradši z téhož článku', 'Slovenský perex', card.(mixed, mixed[3])[:excerpt])
odd_title = event('a', 10, NOON, title: "Praha - #{TITLE}")
run(radar([odd_title]), NOON, sender: sender, cards: cards)
check('stránka má stejný titulek jako příspěvek', true, $files.values.last.include?("<title>#{TITLE} · Titulka"))
$files.delete($files.keys.last) if $files.size > 1
stale = event('a', 4, NOON, gap: 50)['p']
stale[0]['x'] = 'Teprve se to stane.'
check('perex o víc než 2 hodiny starší se nepoužije', [nil, 'Teprve se to stane.'], [card.(stale, stale[3])[:excerpt], card.(stale, stale[2])[:excerpt]])
%i[upload page old].each do |kind|
  $broken = kind
  sent.clear
  found, broken_state = run(radar([with_excerpt]), NOON, sender: sender, cards: cards)
  check("když karta nevyjde (#{kind}), odejde odkaz na článek", [1, true, true],
        [sent.size, sent[0][0].scan(%r{https?://\S+})[0].include?('.example/a'), !found[0]['card_failed'].nil?])
  check("i nepovedená stránka se časem smaže (#{kind})", 1, broken_state['cards'].size)
end
$broken = nil
$requests.clear
dry, = run(radar([with_excerpt]), NOON, cards: cards)
check('nanečisto se nic nenahrává, ale text je s kartou', [[], true], [$requests, dry[0]['text'].include?("#{home}z/")])
_, kept = run(radar, NOON + (7 * 24 * HOUR), state, sender: sender, cards: cards)
check('po 7 dnech stránka zůstává', [1, 1], [kept['cards'].size, $files.size])
$broken = :upload
_, stuck = run(radar, NOON + (9 * 24 * HOUR), state, sender: sender, cards: cards)
check('nepovedené mazání se zkusí příště', 1, stuck['cards'].size)
$broken = nil
aged = stuck.merge('cards' => { '00000001' => 0, '00000002' => 0, '00000003' => 0 })
order = []
hanging = Object.new
hanging.define_singleton_method(:url) { |mark| "https://x.example/z/#{mark}.html" }
hanging.define_singleton_method(:card) { |source, _| { mark: MARK.(source['url']) } }
hanging.define_singleton_method(:publish) { |_| order << 'karta' }
hanging.define_singleton_method(:remove) { |_| order << 'mazání'; raise 'web visí' }
_, stuck_again = run(radar([event('a', 10, NOON)]), NOON, aged.merge('done' => []), sender: ->(*) { order << 'příspěvek'; 'id' }, cards: hanging)
check('visící web psaní nezdrží: maže se až potom a jen jednou', [%w[karta příspěvek mazání], 4], [order, stuck_again['cards'].size])
_, clean = run(radar, NOON + (9 * 24 * HOUR), stuck, sender: sender, cards: cards)
check('po 8 dnech se smaže', [{}, {}], [clean['cards'], $files])
_, gone = run(radar, NOON + (9 * 24 * HOUR), stuck, sender: sender, cards: cards)
check('už smazaná nevadí', {}, gone['cards'])
refused = begin
  cards.remove('../index')
rescue ArgumentError
  'odmítnuto'
end
check('mazat jde jen stránka s kartou', 'odmítnuto', refused)
novinky = event('a', 10, NOON)
novinky['p'].last['url'] = 'https://www.novinky.cz/clanek/1'
check('bez karty se web bez náhledu nevybere, s kartou nevadí', [false, true],
      [{}, { cards: cards }].map { |o| run(radar([novinky]), NOON, **o)[1]['done'][0]['publisher'] == 'web9' })

puts '--- Skript ---'
Dir.mktmpdir('radbot_') do |dir|
  now = Time.now
  data = radar([event('a', 12, now)]).merge('generated_at' => now.to_i)
  File.write("#{dir}/data.json", JSON.generate([{ 'username' => 'web0', 'display_name' => 'Web Nula' }]))
  script = lambda do |generated_at|
    File.write("#{dir}/radar.json", JSON.generate(data.merge('generated_at' => generated_at)))
    # Neplatná složka s konfigurací: bez --send se token ani nesmí hledat
    Open3.capture2e({ 'ZBNW_CONFIG_DIR' => "#{dir}/neni" }, 'ruby', File.expand_path('../bin/radbot.rb', __dir__), '--catalog', dir, '--out', "#{dir}/out")
  end
  output, status = script.call(now.to_i)
  check('bez --send projde i bez tokenu', [true, 2], [status.success?, output.lines.size])
  check('stav je pro obě varianty', %w[10-za-6h 8-za-24h], JSON.parse(File.read("#{dir}/out/stav.json")).keys)

  wrong, status = Open3.capture2e('ruby', File.expand_path('../bin/radbot.rb', __dir__), '--catalog', dir, '--out', "#{dir}/out", '--cards')
  check('--cards bez adresy Titulky skončí', [false, true], [status.success?, wrong.include?('--story-url')])

  # Přihlášení ke kartám podle webu, na který míří
  File.write("#{dir}/cards.rb", <<~RUBY)
    require 'catalog/titulka/cards'
    def (Catalog::Titulka::Cards).new(url, user:, password:) = (puts("KARTY \#{url} \#{user} \#{password}"); exit)
  RUBY
  login = lambda do |url|
    env = { 'SURFER_TEST_URL' => 'https://k.example', 'TITULKA_URL' => 'https://t.example', 'TITULKA_USERNAME' => 'tu', 'TITULKA_PASSWORD' => 'tp',
            'SURFER_TEST_USERNAME' => 'su', 'SURFER_TEST_PASSWORD' => 'sp' }
    Open3.capture2e(env, 'ruby', '-I', File.expand_path('../lib', __dir__), '-r', "#{dir}/cards.rb",
                    File.expand_path('../bin/radbot.rb', __dir__), '--catalog', dir, '--out', "#{dir}/out", '--cards', '--story-url', "#{url}#zprava-").first[/KARTY.*/]
  end
  check('Titulka na vlastním webu', 'KARTY https://t.example/ tu tp', login.call('https://t.example/'))
  check('Titulka v podsložce katalogu', 'KARTY https://k.example/titulka/ su sp', login.call('https://k.example/titulka/'))
  check('jinam heslo nejde', [nil, nil], [login.call('https://cizi.example/'), login.call('https://t.example.cizi.cz/')])

  # Odesílač nahrazený zápisem do souboru; pásmo tak, aby bylo poledne a test prošel i v noci
  File.write("#{dir}/stub.rb", <<~RUBY)
    require 'catalog/radar/beta_sender'
    def (Catalog::Radar::BetaSender).from_config = ->(*) { File.write('#{dir}/sent', 'x', mode: 'a'); 'id1' }
  RUBY
  midday = now.utc.hour - 12
  send = lambda do |*args|
    Open3.capture2e({ 'TZ' => "TST#{midday}" }, 'ruby', '-I', File.expand_path('../lib', __dir__), '-r', "#{dir}/stub.rb",
                    File.expand_path('../bin/radbot.rb', __dir__), '--catalog', dir, '--out', "#{dir}/sending", '--send', *args)
  end
  output, status = send.call
  check('bez stavu neodesílá', [false, true, false], [status.success?, output.include?('nevím, co už bylo ohlášeno'), File.exist?("#{dir}/sent")])
  send.call('--first-run')
  decided = %w[10-za-6h 8-za-24h].map { |v| File.read("#{dir}/sending/#{v}.jsonl").lines.size }
  check('rozhodují obě varianty, odesílá jen první', [[1, 1], 'x'], [decided, File.read("#{dir}/sent")])
  send.call
  check('podruhé už stav má a nic neopakuje', 'x', File.read("#{dir}/sent"))

  output, status = script.call(now.to_i - (3 * HOUR))
  check('ze starého Radaru nerozhoduje', [false, true], [status.success?, output.include?('nerozhoduji')])
end

puts($failures.zero? ? "\n✅ All Radbot tests passed!" : "\n❌ #{$failures} test(s) failed")
exit($failures.zero? ? 0 : 1)
