#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Build Catalog — generuje statický katalog zdrojů a uploaduje na Surfer
# ============================================================
#
# 1. Načte config + DB + instanci
# 2. DataAggregator.aggregate → záznamy
# 3. Renderer.render → tmp/catalog/{index.html,data.json,app.js,app.css}
# 4. Upload na Surfer přes Surfer API (POST /api/files/<path>, Net::HTTP)
#
# Usage:
#   ruby bin/build_catalog.rb                 # plný build + upload na PRODUKCI (katalog.zpravobot.news)
#   ruby bin/build_catalog.rb --upload-test   # plný build + upload na TEST (katalog-test.zpravobot.news)
#   ruby bin/build_catalog.rb --posts-only    # JEN posts.json + radar.json z DB (účty z data.json) + jejich upload
#   ruby bin/build_catalog.rb --radar-only    # JEN radar.json z DB (účty z data.json) + upload radar.json
#   (s Radarem vzniká i Titulka. Na ostro jen s TITULKA_URL, na její vlastní web; s --upload-test do
#    podsložky titulka/ zkušebního katalogu, na vlastní web až s --titulka)
#   ruby bin/build_catalog.rb --web-only      # JEN frontend (index.html + app.js/css/obrázky), bez DB/data/postů/stubů
#   ruby bin/build_catalog.rb --no-upload     # jen build do tmp/catalog (lokální náhled)
#   ruby bin/build_catalog.rb --upload-only   # upload existujícího tmp/catalog (přeskočí build)
#   ruby bin/build_catalog.rb --no-stubs      # bez per-účet sdílecích stubů (zdroj/<id>.html)
#   ruby bin/build_catalog.rb --output DIR    # vlastní build adresář
#   ruby bin/build_catalog.rb --test          # zpravobot_test DB schema
#
# Surfer URL katalogu — v config/global.yml (infrastructure.catalog_prod_url /
# catalog_test_url). Přihlášení v env.sh:
#   SURFER_USERNAME + SURFER_PASSWORD  prod, Surfer 7: jméno z Cloudronu a heslo
#                     pro aplikace katalogu (HTTP Basic); mají přednost před tokenem
#   SURFER_TOKEN      prod access token -- jen Surfer 6 a starší, Surfer 7 ho odmítne 401
#   SURFER_TEST_USERNAME + SURFER_TEST_PASSWORD (nebo starší SURFER_TEST_TOKEN)  test
#   SURFER_TEST_DIR   podsložka, když test nemá vlastní web; na adresu ostrého katalogu
#                     se bez ní test nahrát nedá
#   SURFER_URL / SURFER_TEST_URL   volitelný env override URL z global.yml
#   TITULKA_URL + TITULKA_USERNAME + TITULKA_PASSWORD   vlastní web Titulky; bez adresy na ostro nevychází
#   TITULKA_INDEX=1   Titulku smí najít vyhledávače (jinak má noindex)
#
# Mastodon DB (pro posts.json) — ve stejné DB jako katalog (public schéma), takže
# se použije sdílené CLOUDRON_POSTGRESQL_URL spojení. Volitelné overridy:
#   MASTODON_DB_SCHEMA  schéma Mastodon tabulek (default 'public')
#   MASTODON_DB_URL     je-li Mastodon v jiné databázi clusteru (jinak netřeba)
#
# Cron (Cloudron):
#   # plný build (účty/web) — týdně po zpravobot_stats.rb
#   30 20 * * 0  cd /app/data/zbnw-ng && ruby bin/build_catalog.rb 2>&1 >> logs/catalog.log
#   # Radar — každou hodinu, ať je opravdu čerstvý
#   47 * * * *   cd /app/data/zbnw-ng && ruby bin/build_catalog.rb --radar-only 2>&1 >> logs/catalog_radar.log
#   # čerstvé posty — často (např. každou hodinu), levný SQL dotaz
#   17 * * * *   cd /app/data/zbnw-ng && ruby bin/build_catalog.rb --posts-only 2>&1 >> logs/catalog_posts.log
#
# ============================================================

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'optparse'
require 'uri'
require 'net/http'

require 'config/config_loader'
require 'state/database_connection'
require 'stats/mastodon_stats'
require 'stats/snapshot_store'
require 'json'
require 'fileutils'
require 'catalog/data_aggregator'
require 'catalog/posts_collector'
require 'catalog/radar/collector'
require 'catalog/renderer'
require 'catalog/titulka/page'
require 'catalog/whole_file'

options = {
  upload: true,
  upload_only: false,
  posts_only: false,
  radar_only: false,
  web_only:   false,
  output: File.expand_path('../tmp/catalog', __dir__),
  test:   false,
  titulka: false,  # i zkušební běh vydá Titulku na jejím vlastním webu
  target: 'prod',  # 'prod' = katalog.zpravobot.news, 'test' = katalog-test.zpravobot.news
  stubs:  true,    # generovat per-účet sdílecí HTML stuby (zdroj/<id>.html)
  posts:  true     # sbírat top příspěvky z Mastodon DB → posts.json
}

OptionParser.new do |opts|
  opts.banner = 'Usage: ruby bin/build_catalog.rb [options]'
  opts.on('--no-upload', 'Build only, do not upload to Surfer')          { options[:upload] = false }
  opts.on('--upload-only', 'Upload already-built tmp/catalog to Surfer (skip build)') { options[:upload_only] = true }
  opts.on('--posts-only', 'Jen posts.json + radar.json z DB (účty z existujícího data.json) + jejich upload') { options[:posts_only] = true }
  opts.on('--radar-only', 'Jen radar.json z DB (účty z existujícího data.json) + upload radar.json') { options[:radar_only] = true }
  opts.on('--web-only', 'Jen frontend: přerenderuj index.html + nahraj app.js/app.css/obrázky (bez DB, bez data/posts/stubů)') { options[:web_only] = true }
  opts.on('--no-stubs', 'Skip per-account share stubs (zdroj/<id>.html)') { options[:stubs] = false }
  opts.on('--no-posts', 'Skip Posty collection (no posts.json)')          { options[:posts] = false }
  opts.on('--output DIR', 'Build output directory')                      { |v| options[:output] = File.expand_path(v) }
  opts.on('--test', 'Use zpravobot_test DB schema')                      { options[:test] = true }
  opts.on('--upload-test', 'Upload to katalog-test instance (test token)') { options[:target] = 'test' }
  opts.on('--titulka', 'S --upload-test vydá Titulku na TITULKA_URL, ne do podsložky testu') { options[:titulka] = true }
  opts.on('-h', '--help', 'Show this help') { puts opts; exit 0 }
end.parse!
options[:posts] = true if options[:posts_only]   # posts-only vždy sbírá posty

def log(msg)
  $stdout.puts "[#{Time.now.strftime('%H:%M:%S')}] #{msg}"
  $stdout.flush
end

def die(msg, code: 3)
  $stderr.puts "ERROR: #{msg}"
  exit code
end

# Sběr top příspěvků z Mastodon DB → posts.json hash (nebo nil při chybě).
# Mastodon tabulky jsou ve stejné DB (public schéma) → reuse katalogového spojení;
# je-li Mastodon v jiné databázi clusteru, nastav MASTODON_DB_URL.
# Posty jsou doplněk — selhání vrací nil (volající rozhodne, zda fatální).
def collect_posts_json(records, instance, db)
  schema = ENV.fetch('MASTODON_DB_SCHEMA', 'public')
  db_url = ENV['MASTODON_DB_URL']
  conn   = db_url ? PG.connect(db_url) : db.conn
  log "Sbírám top příspěvky z Mastodon DB (schéma #{schema}#{db_url ? ', MASTODON_DB_URL' : ', sdílené spojení'})…"
  data = Catalog::PostsCollector.new(
    conn: conn, records: records, mastodon_schema: schema, instance_url: instance
  ).collect
  log "  posts.json: #{data['total_posts']} postů, " \
      "top engagement #{data['top_by_engagement'].first&.dig('engagement') || 0}"
  data
rescue StandardError => e
  log "  ⚠️  Sběr postů selhal (#{e.class}: #{e.message})"
  nil
ensure
  conn.close if db_url && conn
end

# Kauzy pro pohled Radar → radar.json hash (nebo nil při chybě). Potřebuje published_posts
# i Mastodon tabulky v jedné databázi; s MASTODON_DB_URL se proto vynechá.
def collect_radar_json(records, db)
  if ENV['MASTODON_DB_URL']
    log '  – Radar vynechán (MASTODON_DB_URL: Mastodon je v jiné databázi)'
    return nil
  end
  data = Catalog::Radar::Collector.new(
    conn: db.conn, records: records, schema: db.schema,
    mastodon_schema: ENV.fetch('MASTODON_DB_SCHEMA', 'public')
  ).collect
  # Prázdný Radar neznamená klid, ale chybu (databáze, účty). Na webu zůstane předchozí.
  raise 'žádná kauza' if data[:stories].empty?

  log "  radar.json: #{data[:stories].size} kauz"
  data
rescue StandardError => e
  log "  ⚠️  Radar selhal (#{e.class}: #{e.message})"
  nil
end

# Titulka: tatáž data jako titulní strana novin. Je to doplněk, chyba nesmí zastavit Radar ani katalog.
# @param url [String, nil] vlastní web Titulky; ostrý katalog ji bez něj nevydává
# @return [Array<String>] soubory k nahrání (prázdné při chybě, na webu zůstane předchozí vydání)
def write_titulka(radar_data, records, options, catalog_url, url = nil)
  return [] unless radar_data && (url || options[:target] == 'test')

  page = Catalog::Titulka::Page.new(radar_data, records, catalog_url: catalog_url, url: url,
                                                         noindex: options[:target] == 'test' || ENV['TITULKA_INDEX'] != '1')
  files = page.write(File.join(options[:output], 'titulka')).map { |name| "titulka/#{name}" }
  log "  → #{files.join(', ')}"
  files
rescue StandardError => e
  log "  ⚠️  Titulka selhala (#{e.class}: #{e.message})"
  []
end

# Titulka na vlastním webu, soubory jdou do jeho kořene. Stránka je poslední: když se cestou
# něco nenahraje, zůstane na webu celé předchozí vydání. Katalog ani bota chyba nezastaví.
# @param files [Array<String>] výsledek write_titulka
# @return [Boolean] jestli vyšlo nové vydání
def upload_titulka(files, dir, env)
  url, user, password = env.values_at('TITULKA_URL', 'TITULKA_USERNAME', 'TITULKA_PASSWORD').map(&:to_s)
  raise 'chybí TITULKA_USERNAME nebo TITULKA_PASSWORD' if user.empty? || password.empty?

  files.each do |name|
    remote = name.delete_prefix('titulka/')
    code, message = put_file(url.chomp('/'), { user: user, password: password }, File.join(dir, name), remote)
    raise "#{remote}: HTTP #{code} #{message}" unless (200..299).cover?(code)
  end
  log "  ✓ Titulka (#{files.size} souborů) → #{url}"
  true
rescue StandardError => e
  log "  ⚠️  Titulka se nenahrála (#{e.message}), na webu zůstává předchozí vydání"
  false
end

def write_json(dir, name, data)
  path = Catalog.write_whole(File.join(dir, name), JSON.generate(data))
  log "  → #{name} (#{File.size(path)} B)"
end

# Soubory, které se uploadují (pořadí: data → assety → HTML jako poslední,
# aby stránka nikdy nereferencovala data.json, který ještě neexistuje).
UPLOAD_FILES = %w[
  data.json app.css radar.js app.js
  header.jpg oscloud.png maskot.png favicon.png
  card-account.png card-account-detail.png card-post.png card-radar.png card-titulka.png daniel.jpg qr.jpg search-results.png
  sitemap.xml robots.txt index.html
].freeze

# Volitelné soubory — když chybí v build adresáři, jen se přeskočí (ne fail uploadu).
# Obrázky se kopírují jen pokud existují v šablonách (viz Renderer::IMAGE_ASSETS).
OPTIONAL_UPLOAD_FILES = %w[posts.json radar.json maskot.png].freeze

# Datové soubory, které vznikly v tomhle běhu. Když sběr selže, starý soubor se nenahrává
# znovu a na webu zůstává předchozí verze.
fresh_data = []

# ============================================================
# Step 1 — Config + DB
# ============================================================
config_dir = ENV.fetch('ZBNW_CONFIG_DIR',
               ENV['ZBNW_DIR'] ? "#{ENV['ZBNW_DIR']}/config" : 'config')
loader = Config::ConfigLoader.new(config_dir)
global = loader.load_global_config
instance = global.dig(:mastodon, :instance) || 'https://zpravobot.news'

# Veřejná URL katalogu (pro SEO/OG/canonical i jako cíl uploadu). Z global.yml
# (infrastructure.catalog_*_url), env SURFER_URL/SURFER_TEST_URL má přednost.
infra = global[:infrastructure] || {}
catalog_url = (if options[:target] == 'test'
                 ENV['SURFER_TEST_URL'] || infra[:catalog_test_url]
               else
                 ENV['SURFER_URL'] || infra[:catalog_prod_url]
               end).to_s.chomp('/')
surfer_dir = (options[:target] == 'test' ? ENV.fetch('SURFER_TEST_DIR', '') : '').gsub(%r{^/+|/+$}, '')
# Test nesmí přepsat ostrý web, když má stejnou adresu a chybí podsložka
prod_urls = [ENV['SURFER_URL'], infra[:catalog_prod_url]].map { |url| url.to_s.chomp('/') }
if options[:target] == 'test' && surfer_dir.empty? && prod_urls.include?(catalog_url)
  die "Test míří na ostrý katalog #{catalog_url} a chybí SURFER_TEST_DIR. Nic se nenahrává.", code: 2
end
catalog_url = "#{catalog_url}/#{surfer_dir}" unless surfer_dir.empty?
# Titulka s vlastním webem odkazuje na ostrý katalog, ne na zkušební
# Adresa v env.sh sama nestačí: ruční --upload-test by jinak přepsal ostrou Titulku
titulka_url = ENV['TITULKA_URL'].to_s
titulka_url = nil if titulka_url.empty? || (options[:target] == 'test' && !options[:titulka])
die '--titulka potřebuje TITULKA_URL', code: 2 if options[:titulka] && titulka_url.nil?
titulka_catalog = titulka_url ? infra[:catalog_prod_url] : catalog_url
log "Config: #{config_dir} | Instance: #{instance} | Katalog: #{catalog_url}"

if options[:upload_only]
  die "tmp/catalog neexistuje — nejdřív spusť build (bez --upload-only)." unless Dir.exist?(options[:output])
  log "--upload-only: přeskakuji build, nahrávám #{options[:output]} → #{catalog_url}"
end

unless options[:upload_only]
if options[:web_only]
  # ============================================================
  # Web-only — jen frontend (index.html + assety), bez DB/agregace/postů/stubů
  # ============================================================
  data_json = File.join(options[:output], 'data.json')
  unless File.exist?(data_json)
    die "--web-only: chybí #{data_json} — nejdřív spusť plný build.", code: 4
  end
  records = JSON.parse(File.read(data_json, encoding: 'UTF-8'), symbolize_names: true)
  log "--web-only: načteno #{records.size} účtů z data.json (bez DB)"
  Catalog::Renderer.new.render(
    records, output_dir: options[:output], site_url: catalog_url,
    account_stubs: false, posts: nil, noindex: options[:target] == 'test'
  )
  log '  → index.html + sitemap + robots + app.js/app.css/obrázky přerenderovány'
else
db = State::DatabaseConnection.new(schema: options[:test] ? 'zpravobot_test' : nil)
begin
  db.connect
rescue StandardError => e
  die "DB connection failed: #{e.message}"
end
log "Connected to DB (schema: #{db.schema})"

if options[:posts_only] || options[:radar_only]
  # ============================================================
  # Posts-only / radar-only — jen data z DB (účty z existujícího data.json, častý cron)
  # ============================================================
  mode = options[:radar_only] ? '--radar-only' : '--posts-only'
  data_json = File.join(options[:output], 'data.json')
  unless File.exist?(data_json)
    db.disconnect
    die "#{mode}: chybí #{data_json} — nejdřív spusť plný build.", code: 4
  end
  records = JSON.parse(File.read(data_json, encoding: 'UTF-8'), symbolize_names: true)
  log "#{mode}: načteno #{records.size} účtů z data.json"

  posts_data = options[:radar_only] ? nil : collect_posts_json(records, instance, db)
  radar_data = collect_radar_json(records, db)
  db.disconnect
  die 'Sběr postů selhal — posts.json nevznikl, upload zrušen.', code: 5 if posts_data.nil? && !options[:radar_only]
  die 'Radar selhal — radar.json nevznikl, upload zrušen.', code: 5 if radar_data.nil? && options[:radar_only]

  { 'posts.json' => posts_data, 'radar.json' => radar_data }.compact.each do |name, data|
    write_json(options[:output], name, data)
    fresh_data << name
  end
  fresh_data.concat(write_titulka(radar_data, records, options, titulka_catalog, titulka_url))
else
  # ============================================================
  # Step 2 — Aggregate
  # ============================================================
  log 'Agreguji data ze tří zdrojů…'
  agg = Catalog::DataAggregator.new(
    config_loader: loader,
    db: db,
    mastodon_instance: instance
  )
  records = agg.aggregate

  if records.empty?
    db.disconnect
    die 'Agregace vrátila 0 záznamů — kontrola configu (family vyplněna?). Upload zrušen.', code: 4
  end
  if agg.problems.any?
    if options[:upload]
      db.disconnect
      die "Neúplná data (#{agg.problems.join('; ')}). Upload zrušen, na webu zůstává předchozí verze.", code: 4
    end
    log "  ⚠️  Neúplná data: #{agg.problems.join('; ')}"
  end
  log "Záznamů: #{records.size}"

  # Step 2b — Posty: top příspěvky z Mastodon DB → posts.json
  posts_data = options[:posts] ? collect_posts_json(records, instance, db) : nil
  radar_data = options[:posts] ? collect_radar_json(records, db) : nil

  db.disconnect

  # ============================================================
  # Step 3 — Render
  # ============================================================
  log "Renderuji do #{options[:output]}…"
  written = Catalog::Renderer.new.render(
    records, output_dir: options[:output], site_url: catalog_url,
    account_stubs: options[:stubs], posts: posts_data, noindex: options[:target] == 'test'
  )
  written.each do |path|
    next if path.include?('/zdroj/')   # stuby logujeme souhrnně
    log "  → #{File.basename(path)} (#{File.size(path)} B)"
  end
  stub_count = written.count { |p| p.include?('/zdroj/') }
  log "  → zdroj/ (#{stub_count} per-účet stubů)" if stub_count.positive?
  if radar_data
    write_json(options[:output], 'radar.json', radar_data)
    fresh_data << 'radar.json'
  end
  fresh_data.concat(write_titulka(radar_data, records, options, titulka_catalog, titulka_url))
end
end # if web_only / else (DB build)

unless options[:upload]
  log 'Build hotový. --no-upload, končím.'
  log "Lokální náhled: cd #{options[:output]} && python3 -m http.server"
  exit 0
end

end # unless upload_only

# ============================================================
# Step 4 — Upload na Surfer (HTTP API)
# ============================================================
# Surfer 7 (od 26. 9. 2026 všechny naše) bere jen HTTP Basic: jméno z Cloudronu
# + heslo pro aplikace. Access token (`?access_token=` / `Bearer`) odmítne 401;
# ten zůstává jen pro Surfer 6 a starší.
#
# Prod:                 SURFER_USERNAME + SURFER_PASSWORD (jinak SURFER_TOKEN)
#                       + infrastructure.catalog_prod_url
# Test (--upload-test): SURFER_TEST_USERNAME + SURFER_TEST_PASSWORD (jinak SURFER_TEST_TOKEN)
#                       + infrastructure.catalog_test_url
# surfer_base = Surfer API host (bez subdir).
prefix      = options[:target] == 'test' ? 'SURFER_TEST' : 'SURFER'
user        = ENV["#{prefix}_USERNAME"].to_s
pass        = ENV["#{prefix}_PASSWORD"].to_s
surfer_auth = user.empty? || pass.empty? ? { token: ENV["#{prefix}_TOKEN"].to_s } : { user: user, password: pass }
auth_vars   = "#{prefix}_USERNAME + #{prefix}_PASSWORD (nebo #{prefix}_TOKEN)"
url_key     = "infrastructure.catalog_#{options[:target] == 'test' ? 'test' : 'prod'}_url"
surfer_base = surfer_dir.empty? ? catalog_url : catalog_url.delete_suffix("/#{surfer_dir}")
die "Chybí URL katalogu (global.yml #{url_key} nebo env override).", code: 2 if catalog_url.empty?
die "Chybí #{auth_vars} v prostředí (env.sh). Upload nelze provést.", code: 2 if surfer_auth[:token] && surfer_auth[:token].empty?

log "Upload na #{catalog_url} (#{options[:target]}) …"

CONTENT_TYPES = {
  '.html' => 'text/html; charset=utf-8',
  '.json' => 'application/json; charset=utf-8',
  '.js'   => 'application/javascript; charset=utf-8',
  '.css'  => 'text/css; charset=utf-8',
  '.jpg'  => 'image/jpeg',
  '.jpeg' => 'image/jpeg',
  '.png'  => 'image/png'
}.freeze

# Surfer API očekává multipart/form-data s polem `file`. Cesta v URL určuje cíl,
# `overwrite=true` povolí přepis existujícího souboru.
def put_file(base, auth, file_path, remote_name)
  uri = URI("#{base}/api/files/#{remote_name}")
  params = { newFilePath: remote_name }
  params = { access_token: auth[:token] }.merge(params) if auth[:token]
  uri.query = URI.encode_www_form(params)
  ext = File.extname(remote_name)

  boundary = "----ZbnwCatalog#{Time.now.to_i}#{rand(1_000_000)}"
  body = +''.dup.force_encoding('BINARY')
  body << "--#{boundary}\r\n"
  body << %(Content-Disposition: form-data; name="file"; filename="#{remote_name}"\r\n)
  body << "Content-Type: #{CONTENT_TYPES.fetch(ext, 'application/octet-stream')}\r\n\r\n"
  body << File.binread(file_path)
  body << "\r\n--#{boundary}--\r\n"

  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = (uri.scheme == 'https')
  http.open_timeout = 10
  http.read_timeout = 30

  req = Net::HTTP::Post.new(uri)
  if auth[:token]
    req['Authorization'] = "Bearer #{auth[:token]}"
  else
    req.basic_auth(auth[:user], auth[:password])
  end
  req['Content-Type']  = "multipart/form-data; boundary=#{boundary}"
  req.body = body

  res = http.request(req)
  [res.code.to_i, res.message]
end

failures = []

if titulka_url
  titulka_files, fresh_data = fresh_data.partition { |name| name.start_with?('titulka/') }
  upload_titulka(titulka_files, options[:output], ENV) if titulka_files.any?
end

# --posts-only a --radar-only nahrávají jen čerstvá data (rychlý častý cron). Jinak vše;
# posts.json se přidá za data.json, jen když vznikl (lazy-fetch ve frontendu).
upload_files =
  if options[:posts_only] || options[:radar_only]
    fresh_data
  elsif options[:web_only]
    # Jen statický frontend — bez data.json (data se nemění) a bez posts.json.
    UPLOAD_FILES.reject { |f| f == 'data.json' }
  else
    list = UPLOAD_FILES.dup
    if File.exist?(File.join(options[:output], 'posts.json'))
      list.insert(list.index('data.json') + 1, 'posts.json')
    end
    if fresh_data.include?('radar.json') || (options[:upload_only] && File.exist?(File.join(options[:output], 'radar.json')))
      list.insert(list.index('data.json') + 1, 'radar.json')
    end
    list + fresh_data.grep(%r{\Atitulka/})
  end

# Core soubory — logované jednotlivě.
upload_files.each do |name|
  path = File.join(options[:output], name)
  unless File.exist?(path)
    # Volitelné soubory (posts.json, maskot.png) — chybí-li, jen přeskoč, nefailuj.
    if OPTIONAL_UPLOAD_FILES.include?(name)
      log "  – #{name} (přeskočeno, není v build adresáři)"
    else
      failures << "#{name}: lokální soubor chybí"
    end
    next
  end

  begin
    remote = surfer_dir.empty? ? name : "#{surfer_dir}/#{name}"
    code, message = put_file(surfer_base, surfer_auth, path, remote)
    if (200..299).include?(code)
      log "  ✓ #{name} (HTTP #{code})"
    else
      failures << "#{name}: HTTP #{code} #{message}"
      log "  ✗ #{name} (HTTP #{code} #{message})"
    end
  rescue StandardError => e
    failures << "#{name}: #{e.class} #{e.message}"
    log "  ✗ #{name} (#{e.class} #{e.message})"
  end
end

# Per-účet stuby (zdroj/*.html) — můžou jich být stovky, logujeme souhrnně.
# V --posts-only / --radar-only / --web-only stuby nenahráváme (měníme jen posts.json / frontend).
stub_paths = (options[:posts_only] || options[:radar_only] || options[:web_only]) ? [] : Dir.glob(File.join(options[:output], 'zdroj', '*.html')).sort
if stub_paths.any?
  stub_ok = 0
  stub_paths.each do |path|
    remote = "#{surfer_dir.empty? ? '' : "#{surfer_dir}/"}zdroj/#{File.basename(path)}"
    begin
      code, message = put_file(surfer_base, surfer_auth, path, remote)
      if (200..299).include?(code)
        stub_ok += 1
      else
        failures << "#{remote}: HTTP #{code} #{message}"
      end
    rescue StandardError => e
      failures << "#{remote}: #{e.class} #{e.message}"
    end
  end
  log "  ✓ per-účet stuby: #{stub_ok}/#{stub_paths.size} nahráno"
end

if failures.empty?
  log "Hotovo. Katalog dostupný na #{catalog_url}/"
  exit 0
else
  $stderr.puts "ERROR: Upload selhal pro #{failures.size} souborů:"
  failures.each { |f| $stderr.puts "  - #{f}" }
  exit 1
end
