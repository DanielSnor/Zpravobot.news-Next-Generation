#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Zpravobot: Založení nového bot účtu na zpravobot.news
# ============================================================
#
# CO SKRIPT DĚLÁ (v tomto pořadí):
#   1. Zkontroluje vstupy (username, e-mail, jazyk, type/family) a že
#      účet ani klíč v mastodon_accounts.yml ještě neexistují.
#   2. Založí v Mastodonu účet + uživatele stejně jako
#      `tootctl accounts create --confirmed --approve`:
#      e-mail potvrzený, účet schválený, heslo náhodné a ZAHOZENÉ
#      (nikdo ho nezná a nikde se nevypisuje; přihlašovat se do webu
#      bot nepotřebuje, publikuje přes token).
#   3. Nastaví účet jako ostatní boti (zjištěno z DB 8.12.2026,
#      587 z 590 místních účtů):
#        - actor_type 'Service' (odznak „bot“), discoverable, indexable,
#          nezamčený,
#        - zobrazované jméno končí „ :bot:“,
#        - locale + chosen_languages podle jazyka (cs / en / sk),
#        - nastavení: default_language, veřejné příspěvky,
#          show_application false, žádné notifikační e-maily,
#        - automatické mazání příspěvků starších než --retention dní,
#          bez výjimek (maže i média, připnuté, ankety, DM) — jako 600
#          ostatních botů (Nastavení → Automatické mazání příspěvků).
#   4. Vytvoří účtu vlastní OAuth aplikaci „zpravobot.news“
#      (tak to mají všichni boti: 549 aplikací, každá patří svému botovi,
#      redirect urn:ietf:wg:oauth:2.0:oob) a k ní access token se
#      scopes „read:accounts read:statuses write:accounts write:media
#      write:statuses“.
#   5. Zazálohuje mastodon_accounts.yml a připíše na konec nový záznam
#      i s tokenem. TOKEN SE NIKDY NEVYPISUJE — jen se zapíše do souboru.
#   5b. Nechá bota sledovat @zpravobot a @danielsnor@mamutovo.cz (na mamutovu
#       zůstane žádost čekat na schválení). Na Bluesky (bsky.brid.gy) ne.
#   6. S --profile PLATFORMA:HANDLE (např. twitter:hrzinap) hned spustí
#      počáteční synchronizaci profilu: avatar, hlavička, bio a 4 pole
#      (x:/web:/spravuje:/retence:). Dělá to scripts/initial_profile_sync.rb
#      v prostředí zbnw-ng (env.sh + bundle) — tentýž kód jako pravidelný
#      bin/sync_profiles.rb, jen bez souboru zdroje. Pozdější pravidelný
#      sync už jede podle zdroje a případné rozdíly (retence) srovná.
#      Když počáteční sync selže, účet i token zůstávají v pořádku;
#      zopakovat jde přes --only-profile (viz níže).
#
# CO SKRIPT NEDĚLÁ (a kdo to udělá):
#   - konfiguraci zdroje (config/sources/*.yml) → bin/create_source.rb
#     nebo ručně; zdroj na účet odkazuje přes target.mastodon_account,
#   - zařazení do sekcí family/type v mastodon_accounts.yml → záznam jde
#     na konec souboru (stejně jako u průvodce zdroji); přerovnání je
#     samostatný úklid.
#
# KDE A JAK SPUSTIT:
#   Skript potřebuje modely Mastodonu (Account, User, Doorkeeper), takže
#   běží přes `rails runner` aplikace Mastodon v kontejneru zpravobot.news.
#   Stačí ho spustit obyčejným `ruby` jako root v kontejneru — sám se
#   znovu spustí přes:
#     gosu cloudron:cloudron env HOME=/app/code /app/code/bin/rails runner <tento soubor> <argumenty>
#   (gosu = jako uživatel cloudron, aby zapsané soubory patřily jemu;
#   start Rails trvá ~17 s, to je normální.)
#
#   Ze serveru:
#     C=$(sudo docker ps --filter 'name=^b8ee5072-a44f-4209-8681-56b882968922$' -q)
#     sudo docker exec $C ruby /app/data/zbnw-ng/scripts/create_mastodon_account.rb \
#       --username novybot --name "Nový Bot" --lang cs \
#       --type media --family news --categories news,journalism \
#       --profile twitter:novybot
#
#   VÝCHOZÍ JE NANEČISTO: vypíše, co by vzniklo, a ověří validace
#   Mastodonu, ale nic neuloží. Ostrý běh jen s přepínačem --execute,
#   a to až po výslovném „ano“ Daniela pro konkrétní účet.
#
# PŘEPÍNAČE:
#   --username NAME     povinné; [a-z0-9_], max 30 znaků; zároveň klíč
#                       v mastodon_accounts.yml (konvence: shodné)
#   --name "Jméno"      povinné; zobrazované jméno, „ :bot:“ se doplní
#   --lang cs|en|sk     jazyk účtu (výchozí cs)
#   --email ADRESA      výchozí <username>@zpravobot.news (konvence;
#                       schránka nemusí existovat, e-mail se potvrdí
#                       rovnou; Mastodon tam za hodinu pošle uvítací mail)
#   --bio "text"        volitelné; jen pro účty bez --profile (sync bio přepíše)
#   --type T            povinné; person|media|institution|other|team
#   --family F          povinné; business|culture|government|humor|
#                       lifestyle|news|science_tech|sport
#   --categories a,b    volitelné; seznam kategorií do yml
#   --aggregator        účet sbírá víc zdrojů (aggregator: true)
#   --not-discoverable  nezobrazovat v adresáři (výchozí je zobrazovat)
#   --accounts-file P   kam zapsat token; lze opakovat (např. prod i
#                       test). Výchozí: prod
#                       /app/data/zbnw-ng/config/mastodon_accounts.yml
#   --profile P:H       počáteční sync profilu z platformy P (twitter |
#                       bluesky) a handle H; doporučeno vždy, když účet
#                       zrcadlí jeden zdroj
#   --retention N       retence ve dnech: 7|14|30|90|180 (výchozí 14 =
#                       nejčastější). Řídí DVĚ věci, které musí sedět:
#                       1) automatické mazání příspěvků v Mastodonu
#                          (account_statuses_cleanup_policies; má ho 603
#                          z 607 účtů, BEZ něj se příspěvky nemažou nikdy),
#                       2) pole „retence:“ v profilu (jen popisek).
#                       A má odpovídat budoucímu zdroji
#                       (profile_sync.retention_days).
#   --list-platform P   platformní seznam @zpravobot: twitter|facebook|instagram|
#                       youtube|bluesky|threads|rss. Výchozí je platforma z --profile;
#                       u RSS a Threads zdrojů zadat výslovně
#   --lists a,b         tématické seznamy (přesné názvy, např. "football,ice hockey";
#                       povolené jsou v lib/utils/account_lists.rb). Jazykový seznam
#                       (czech/english/slovak) se přidá vždy podle --lang
#   --only-lists        ZÁCHRANA: účet existuje, jen ho zařadit do seznamů podle
#                       --lang, --list-platform a --lists. Bez --execute náhled.
#   --execute           ostrý běh (bez něj nanečisto)
#   --only-retention    ZÁCHRANA: účet existuje, jen nastavit automatické
#                       mazání podle --retention. Bez --execute náhled.
#   --only-profile      ZÁCHRANA: účet existuje, jen (znovu) spustit
#                       počáteční sync profilu podle --profile. Bez
#                       --execute jen náhled (načte profil, nic nepošle).
#   --only-token        ZÁCHRANA: účet už v Mastodonu existuje (např.
#                       ostrý běh spadl po založení účtu, nebo je třeba
#                       token i do test souboru). Nic nezakládá kromě
#                       chybějící aplikace/tokenu a jen doplní záznam
#                       do souborů, kde ještě chybí. Také jen s --execute.
#
# CO DĚLAT, KDYŽ…
#   - „účet už existuje“: username je obsazený (i bez ohledu na velikost
#     písmen). Zvolit jiný, nebo ověřit, jestli to není starý bot.
#   - „klíč už je v mastodon_accounts.yml“: záznam existuje, nic se
#     nezakládá; zkontrolovat ručně (token NEvypisovat).
#   - ostrý běh spadl po vytvoření účtu (chyba při zápisu souboru):
#     spustit znovu se stejným --username a --only-token --execute;
#     najde účet, jeho aplikaci i token a záznam dopíše.
#   - „rezervované jméno“: Mastodon u botů (actor_type Service +
#     bypass_registration_checks) rezervovaná jména NEkontroluje
#     (ověřeno 8.12.2026: „admin“ prošlo), proto má skript vlastní
#     seznam RESERVED_USERNAMES; zvolit jiné jméno.
#   - kontrola po ostrém běhu: Rails vypíše zařazené úlohy „Enqueued
#     ActionMailer::MailDeliveryJob“. Správně je JEN „UserMailer welcome“
#     (za hodinu). Objeví-li se „confirmation_instructions“ nebo
#     „AdminMailer new_pending_account“, změnilo se chování Mastodonu
#     — viz komentář u approve! v kroku 4.
#   - chci účet smazat: ručně `tootctl accounts delete <username>`
#     (jen na Danielovo slovo) a odebrat záznam z yml ze zálohy.
#
# ZÁLOHY: tmp/backup_accounts/mastodon_accounts.yml.bak-<čas>-pred-<username>
#   vedle adresáře config (tj. /app/data/zbnw-ng/tmp/backup_accounts/).
# ============================================================

require 'optparse'
require 'yaml'
require 'fileutils'
require 'securerandom'
require_relative '../lib/utils/account_lists'

$stdout.sync = true # hlášky na stdout a stderr ve správném pořadí

# ------------------------------------------------------------
# Konstanty — konvence zjištěné z produkční DB (8.12.2026)
# ------------------------------------------------------------
MASTODON_ROOT      = '/app/code'
DEFAULT_ACCOUNTS   = '/app/data/zbnw-ng/config/mastodon_accounts.yml'
EMAIL_DOMAIN       = 'zpravobot.news'
BOT_SUFFIX         = ' :bot:'
APP_NAME           = 'zpravobot.news'
APP_REDIRECT_URI   = 'urn:ietf:wg:oauth:2.0:oob'
APP_SCOPES         = 'read:accounts read:statuses write:accounts write:media write:statuses'
LANGS              = %w[cs en sk].freeze
TYPES              = %w[person media institution other team].freeze
FAMILIES           = %w[business culture government humor lifestyle news science_tech sport].freeze
USERNAME_RE        = /\A[a-z0-9_]{1,30}\z/ # Mastodon povoluje i velká písmena, konvence botů je malými
# Jména, která by vypadala jako správa instance (Mastodon je u botů nehlídá).
# Platformy, pro které umí počáteční sync bez souboru zdroje
# (scripts/initial_profile_sync.rb), a povolené retence (ProfileFieldsBuilder).
PROFILE_PLATFORMS  = %w[twitter bluesky].freeze
RETENTION_DAYS     = [7, 14, 30, 90, 180].freeze

# Retence (dny) → min_status_age automatického mazání. Mastodon bere jen
# hodnoty z AccountStatusesCleanupPolicy::ALLOWED_MIN_STATUS_AGE (1.month
# = 2629746 s, ne 30 dní), proto přes ActiveSupport::Duration, ne dny*86400.
# Lambda: ActiveSupport je k dispozici až uvnitř rails runner.
RETENTION_TO_AGE   = lambda do |days|
  { 7 => 1.week, 14 => 2.weeks, 30 => 1.month, 90 => 3.months, 180 => 6.months }.fetch(days).to_i
end

# Výjimky z mazání: boti je mají všechny vypnuté (DB 8.12.2026, 600 z 603),
# tj. maže se všechno starší než retence. Výchozí hodnoty Mastodonu jsou
# jiné (keep_direct/pinned/self_fav/self_bookmark = true), proto výslovně.
CLEANUP_EXCEPTIONS = {
  keep_direct: false, keep_pinned: false, keep_polls: false, keep_media: false,
  keep_self_fav: false, keep_self_bookmark: false, min_favs: nil, min_reblogs: nil
}.freeze
RESERVED_USERNAMES =%w[admin administrator root support help abuse security postmaster webmaster
                        hostmaster mod moderator moderators staff mastodon zpravobot noreply no_reply].freeze

# Nastavení uživatele, která mají boti (nejčastější kombinace v DB).
# Klíče, které tato verze Mastodonu nezná, se přeskočí s varováním.
# Accounts every new bot follows. Following bsky.brid.gy (bridging to Bluesky)
# is deliberately not here, that is decided per bot.
FOLLOW_ACCOUNTS = [['zpravobot', nil], ['danielsnor', 'mamutovo.cz']].freeze

# A failed follow must not undo the account: report it and go on.
def follow_default_accounts(account)
  FOLLOW_ACCOUNTS.each do |name, domain|
    handle = [name, domain].compact.join('@')
    begin
      target = domain ? Account.find_remote(name, domain) : Account.find_local(name)
      next warn("  ⚠️  Sledování: @#{handle} server nezná, přeskočeno") unless target

      FollowService.new.call(account, target)
      puts "  ✅ Sleduje @#{handle}#{' (čeká na schválení)' if account.requested?(target)}"
    rescue StandardError => e
      warn "  ⚠️  Sledování @#{handle} selhalo: #{e.class}: #{e.message}"
    end
  end
end

# Lists of @zpravobot the bot belongs in (language, platform, topic; see
# AccountLists). Returns [lists found, titles @zpravobot does not have].
def resolve_lists(titles)
  owner = Account.find_local('zpravobot')
  return [[], titles] unless owner

  by_title = owner.owned_lists.to_a.to_h { |l| [AccountLists.normalize(l.title), l] }
  found = titles.filter_map { |t| by_title[t] }
  [found, titles.reject { |t| by_title.key?(t) }]
end

# A failed list assignment must not undo the account: report it and go on.
def add_to_lists(account, titles)
  lists, missing = resolve_lists(titles)
  # A list may only hold accounts its owner follows, and nothing makes
  # @zpravobot follow a brand-new bot until a later job (21.12.2026: all
  # list assignments of the first three new bots failed on that).
  owner = Account.find_local('zpravobot')
  if owner && !lists.empty? && !owner.following?(account)
    FollowService.new.call(owner, account)
    puts "  ✅ @zpravobot teď sleduje @#{account.username}"
  end
  missing.each { |t| warn "  ⚠️  Seznam „#{t}“ @zpravobot nemá, přeskočeno" }
  lists.each do |list|
    if list.accounts.exists?(account.id)
      puts "  ↷ Seznam „#{AccountLists.normalize(list.title)}“: už v něm je"
    else
      list.accounts << account
      puts "  ✅ Zařazen do seznamu „#{AccountLists.normalize(list.title)}“"
    end
  rescue StandardError => e
    warn "  ⚠️  Seznam „#{list.title.strip}“ selhal: #{e.class}: #{e.message}"
  end
end

def bot_user_settings(lang)
  {
    'default_language' => lang,
    'default_privacy' => 'public',
    'default_sensitive' => false,
    'show_application' => false,
    'noindex' => false,
    'always_send_emails' => false,
    'notification_emails.follow' => false,
    'notification_emails.reblog' => false,
    'notification_emails.favourite' => false,
    'notification_emails.mention' => false,
    'notification_emails.quote' => false,
    'notification_emails.follow_request' => false
  }
end

# ------------------------------------------------------------
# Krok 0: mimo Rails se znovu spustit přes rails runner
# ------------------------------------------------------------
# `defined?(Rails)` je pravda jen uvnitř `rails runner`. Když skript
# spustí člověk obyčejným ruby, předáme mu argumenty beze změny.
unless defined?(Rails)
  rails = File.join(MASTODON_ROOT, 'bin', 'rails')
  abort "❌ Nenalezen #{rails} — skript musí běžet v kontejneru Mastodonu (zpravobot.news)." unless File.exist?(rails)

  cmd = ['env', "HOME=#{MASTODON_ROOT}", 'RAILS_ENV=production', rails, 'runner', File.expand_path(__FILE__), *ARGV]
  # Jako root přepnout na cloudron (vlastník souborů aplikace i zbnw-ng).
  cmd = ['/usr/local/bin/gosu', 'cloudron:cloudron', *cmd] if Process.uid.zero?
  Dir.chdir(MASTODON_ROOT)
  puts '⏳ Spouštím přes rails runner Mastodonu (start trvá ~20 s)…'
  exec(*cmd)
end

# ------------------------------------------------------------
# Krok 1: argumenty
# ------------------------------------------------------------
opts = { lang: 'cs', categories: [], aggregator: false, discoverable: true,
         accounts_files: [], execute: false, only_token: false,
         only_profile: false, only_retention: false, retention: 14 }

OptionParser.new do |o|
  o.banner = 'Použití: ruby scripts/create_mastodon_account.rb --username X --name "Y" --type T --family F [--execute]'
  o.on('--username NAME') { |v| opts[:username] = v.strip }
  o.on('--name NAME') { |v| opts[:name] = v.strip }
  o.on('--lang LANG') { |v| opts[:lang] = v.strip }
  o.on('--email EMAIL') { |v| opts[:email] = v.strip }
  o.on('--bio TEXT') { |v| opts[:bio] = v.strip }
  o.on('--type TYPE') { |v| opts[:type] = v.strip }
  o.on('--family FAMILY') { |v| opts[:family] = v.strip }
  o.on('--categories LIST') { |v| opts[:categories] = v.split(',').map(&:strip).reject(&:empty?) }
  o.on('--aggregator') { opts[:aggregator] = true }
  o.on('--not-discoverable') { opts[:discoverable] = false }
  o.on('--accounts-file PATH') { |v| opts[:accounts_files] << v }
  o.on('--execute') { opts[:execute] = true }
  o.on('--only-token') { opts[:only_token] = true }
  o.on('--profile SPEC') do |v|
    platform, handle = v.strip.split(':', 2)
    opts[:profile] = { platform: platform.to_s, handle: handle.to_s.delete_prefix('@') }
  end
  o.on('--retention N', Integer) { |v| opts[:retention] = v }
  o.on('--only-profile') { opts[:only_profile] = true }
  o.on('--only-retention') { opts[:only_retention] = true }
  o.on('--list-platform P') { |v| opts[:list_platform] = v.strip }
  o.on('--lists LIST') { |v| opts[:lists] = v.split(',').map { |t| AccountLists.normalize(t) }.reject(&:empty?) }
  o.on('--only-lists') { opts[:only_lists] = true }
end.parse!(ARGV)

opts[:accounts_files] = [DEFAULT_ACCOUNTS] if opts[:accounts_files].empty?
opts[:email] ||= "#{opts[:username]}@#{EMAIL_DOMAIN}" if opts[:username]

MODE = opts[:execute] ? 'OSTRÝ BĚH' : 'NANEČISTO'

# ------------------------------------------------------------
# Pomocné funkce
# ------------------------------------------------------------
def fail!(msg)
  warn "❌ #{msg}"
  exit 1
end

# Klíče účtů v mastodon_accounts.yml (YAML se jen čte, tokeny se nikam nevypisují).
def accounts_in(path)
  data = YAML.safe_load(File.read(path, encoding: 'UTF-8'), aliases: true) || {}
  fail!("#{path}: kořen není mapa") unless data.is_a?(Hash)
  data
end

# Hodnota do YAML seznamu kategorií: jednoduché slovo nechat, jinak uvozovky.
def yaml_scalar(v)
  v.match?(/\A[a-z0-9_]+\z/i) ? v : v.inspect
end

# Text záznamu ve stejném tvaru, jaký mají ostatní účty v souboru
# (token, aggregator, type, family, categories; instance se vynechává,
# protože výchozí je zpravobot.news z global.yml).
def yaml_entry(username, token, opts)
  lines = []
  lines << ''
  lines << "# přidáno #{Time.now.strftime('%Y-%m-%d')} skriptem create_mastodon_account.rb"
  lines << "#{username}:"
  lines << "  token: #{token}"
  lines << "  aggregator: #{opts[:aggregator]}"
  lines << "  type: #{opts[:type]}" if opts[:type]
  lines << "  family: #{opts[:family]}" if opts[:family]
  lines << "  categories: [#{opts[:categories].map { |c| yaml_scalar(c) }.join(', ')}]" unless opts[:categories].empty?
  lines.join("\n") + "\n"
end

# Bezpečný zápis: záloha → nový obsah do dočasného souboru → kontrola,
# že YAML jde načíst a obsahuje nový klíč s tokenem → atomické přejmenování
# (runner, který soubor zrovna čte, nikdy neuvidí polovičatý zápis).
def append_entry!(path, username, token, opts)
  original = File.read(path, encoding: 'UTF-8')
  config_dir = File.dirname(File.expand_path(path))
  backup_dir = File.basename(config_dir) == 'config' ? File.join(File.dirname(config_dir), 'tmp', 'backup_accounts') : config_dir
  FileUtils.mkdir_p(backup_dir)
  backup = File.join(backup_dir, "#{File.basename(path)}.bak-#{Time.now.strftime('%Y%m%d-%H%M%S')}-pred-#{username}")
  FileUtils.cp(path, backup, preserve: true)

  content = original
  content += "\n" unless content.end_with?("\n")
  content += yaml_entry(username, token, opts)

  check = YAML.safe_load(content, aliases: true)
  fail!("#{path}: po doplnění nesedí YAML (soubor nezměněn, záloha #{backup})") unless check.is_a?(Hash) && check.dig(username, 'token') == token
  fail!("#{path}: po doplnění nesedí počet účtů — duplicitní klíč? (soubor nezměněn)") unless check.size == accounts_in(path).size + 1

  tmp = "#{path}.tmp-#{Process.pid}"
  File.write(tmp, content, encoding: 'UTF-8')
  File.chmod(File.stat(path).mode & 0o777, tmp)
  File.rename(tmp, path)
  puts "  ✅ #{path}: záznam doplněn (token zapsán, nevypisuji), záloha #{backup}"
end

# Aplikace „zpravobot.news“ patřící uživateli; když chybí, vytvoří se.
def ensure_app!(user)
  app = Doorkeeper::Application.where(owner: user, name: APP_NAME).order(:id).first
  return app if app

  user.applications.create!(name: APP_NAME, redirect_uri: APP_REDIRECT_URI, scopes: APP_SCOPES)
end

# Kořen zbnw-ng podle souboru s tokenem (…/zbnw-ng/config/mastodon_accounts.yml):
# sync musí číst token z téhož prostředí, kam jsme ho zapsali (prod/test).
def zbnw_root_for(accounts_file)
  File.dirname(File.dirname(File.expand_path(accounts_file)))
end

# Počáteční sync profilu přes scripts/initial_profile_sync.rb.
# Běží jako samostatný proces v prostředí zbnw-ng: vlastní Ruby/bundle
# (ne Mastodonu), env.sh kvůli NITTER_INSTANCE apod. Bundler.with_unbundled_env
# odstraní proměnné bundleru Mastodonu, jinak by `bundle exec` sáhl na
# jeho Gemfile. Vrací true/false; výstup syncu jde rovnou na obrazovku.
def run_initial_profile_sync(zbnw_root, opts, account_key, dry_run:)
  require 'shellwords'
  args = ['--platform', opts[:profile][:platform], '--handle', opts[:profile][:handle],
          '--account', account_key, '--lang', opts[:lang], '--retention', opts[:retention].to_s]
  args << '--dry-run' if dry_run
  cmd = "source #{Shellwords.escape(File.join(zbnw_root, 'env.sh'))} && cd #{Shellwords.escape(zbnw_root)} && " \
        "bundle exec ruby scripts/initial_profile_sync.rb #{Shellwords.join(args)}"
  puts "  ⏳ Počáteční sync profilu #{opts[:profile][:platform]}:@#{opts[:profile][:handle]}#{dry_run ? ' (náhled)' : ''}…"
  Bundler.with_unbundled_env { system('bash', '-c', cmd) }
end

# Automatické mazání příspěvků (Mastodon: Nastavení → Automatické mazání).
# Vrací [policy, změny] — policy je neuložená, uloží volající (save!).
# Ověří, že min_status_age patří mezi hodnoty, které Mastodon přijme.
def build_cleanup_policy(account, retention_days)
  age = RETENTION_TO_AGE.call(retention_days)
  unless AccountStatusesCleanupPolicy::ALLOWED_MIN_STATUS_AGE.include?(age)
    fail!("Retence #{retention_days} d (#{age} s) Mastodon nepovoluje")
  end

  policy = AccountStatusesCleanupPolicy.find_or_initialize_by(account_id: account.id)
  policy.assign_attributes(CLEANUP_EXCEPTIONS.merge(enabled: true, min_status_age: age))
  [policy, policy.changes]
end

def describe_cleanup(retention_days)
  "příspěvky starší než #{retention_days} dní, bez výjimek"
end

# ------------------------------------------------------------
# Krok 2: kontrola vstupů (před jakýmkoli zápisem)
# ------------------------------------------------------------
username = opts[:username]
fail!('Chybí --username') if username.nil? || username.empty?
fail!("Username '#{username}' nesplňuje [a-z0-9_], max 30 znaků") unless username.match?(USERNAME_RE)
fail!("Username '#{username}' je rezervované (RESERVED_USERNAMES)") if RESERVED_USERNAMES.include?(username)

opts[:accounts_files].each do |f|
  fail!("Soubor #{f} neexistuje") unless File.exist?(f)
  fail!("Soubor #{f} nejde zapisovat (běží skript jako cloudron?)") unless File.writable?(f)
end

if opts[:profile]
  fail!("--profile: platforma musí být #{PROFILE_PLATFORMS.join(' nebo ')} (zadáno '#{opts[:profile][:platform]}')") unless PROFILE_PLATFORMS.include?(opts[:profile][:platform])
  fail!('--profile: chybí handle (tvar twitter:handle)') if opts[:profile][:handle].empty?
end
fail!("--retention musí být jedno z: #{RETENTION_DAYS.join(', ')}") unless RETENTION_DAYS.include?(opts[:retention])
fail!('--only-profile potřebuje --profile PLATFORMA:HANDLE') if opts[:only_profile] && !opts[:profile]

# Seznamy @zpravobot: jazyk z --lang, platforma z --list-platform (jinak z
# --profile), téma z --lists. Překlep by bota potichu nechal bez seznamu.
opts[:lists] ||= []
list_platform = opts[:list_platform] || opts[:profile]&.fetch(:platform)
list_problems = AccountLists.problems(lang: opts[:lang], platform: list_platform, topics: opts[:lists])
fail!("Seznamy: #{list_problems.join('; ')}") unless list_problems.empty?
list_titles = AccountLists.titles(lang: opts[:lang], platform: list_platform, topics: opts[:lists])
fail!('--only-lists: zadej --list-platform a/nebo --lists') if opts[:only_lists] && list_platform.nil? && opts[:lists].empty?

mode_label = if opts[:only_token] then 'doplnění tokenu'
             elsif opts[:only_profile] then 'jen sync profilu'
             elsif opts[:only_retention] then 'jen automatické mazání'
             elsif opts[:only_lists] then 'jen zařazení do seznamů'
             else 'nový účet'
             end
puts "== #{MODE}: #{mode_label} @#{username}@#{EMAIL_DOMAIN} =="

# ------------------------------------------------------------
# Režim --only-retention (záchrana: nastavit automatické mazání)
# ------------------------------------------------------------
# Pro účet založený bez mazání (tak vznikl @hrzinap 8.12.2026, než to
# skript uměl) nebo pro změnu retence. Vypíše současný stav a změny.
if opts[:only_retention]
  account = Account.find_local(username)
  fail!("Účet @#{username} v Mastodonu neexistuje") unless account
  policy, changes = build_cleanup_policy(account, opts[:retention])
  puts "  současný stav:  #{policy.new_record? ? 'automatické mazání NENÍ nastavené' : "mazání #{policy.enabled_was ? 'zapnuté' : 'vypnuté'}, #{policy.min_status_age_was} s"}"
  puts "  nové:           #{describe_cleanup(opts[:retention])}"
  if changes.empty?
    puts '  Není co měnit.'
    exit 0
  end
  changes.each { |k, (from, to)| puts "    #{k}: #{from.inspect} → #{to.inspect}" }
  unless opts[:execute]
    puts "\nNanečisto — nic neuloženo. Ostře: přidej --execute."
    exit 0
  end
  policy.save!
  puts '  ✅ Automatické mazání nastaveno.'
  puts '     Pozor: pole „retence:“ v profilu srovná až sync profilu (--only-profile nebo pravidelný sync).'
  exit 0
end

# ------------------------------------------------------------
# Režim --only-profile (záchrana: zopakovat počáteční sync profilu)
# ------------------------------------------------------------
# Účet i token musí existovat (v prvním --accounts-file). Bez --execute
# jen náhled — načte profil ze zdrojové platformy, na Mastodon nic nepošle.
if opts[:only_profile]
  fail!("Účet @#{username} v Mastodonu neexistuje") unless Account.find_local(username)
  fail!("Klíč '#{username}' není v #{opts[:accounts_files].first}") unless accounts_in(opts[:accounts_files].first).key?(username)
  ok = run_initial_profile_sync(zbnw_root_for(opts[:accounts_files].first), opts, username, dry_run: !opts[:execute])
  fail!('Sync profilu selhal (podrobnosti výše)') unless ok
  puts "  ✅ Sync profilu #{opts[:execute] ? 'proveden' : 'nanečisto prošel'}."
  exit 0
end

# ------------------------------------------------------------
# Režim --only-lists (záchrana / doplnění: zařadit existující účet do seznamů)
# ------------------------------------------------------------
if opts[:only_lists]
  account = Account.find_local(username)
  fail!("Účet @#{username} v Mastodonu neexistuje") unless account
  lists, missing = resolve_lists(list_titles)
  fail!("@zpravobot nemá seznamy: #{missing.join(', ')}") unless missing.empty?
  lists.each do |l|
    puts "  #{l.accounts.exists?(account.id) ? '↷ už je v' : '→ zařadím do'} „#{AccountLists.normalize(l.title)}“"
  end
  unless opts[:execute]
    puts "\nNanečisto — nic nezařazeno. Ostře: přidej --execute."
    exit 0
  end
  add_to_lists(account, list_titles)
  exit 0
end

# ------------------------------------------------------------
# Režim --only-token (záchrana / doplnění do dalšího souboru)
# ------------------------------------------------------------
if opts[:only_token]
  account = Account.find_local(username)
  fail!("Účet @#{username} v Mastodonu neexistuje — pro nový účet spusť bez --only-token") unless account&.user

  targets = opts[:accounts_files].reject { |f| accounts_in(f).key?(username) }
  (opts[:accounts_files] - targets).each { |f| puts "  ↷ #{f}: klíč #{username} už je, přeskakuji" }
  if targets.empty?
    puts '  Není co doplnit.'
    exit 0
  end

  app = Doorkeeper::Application.where(owner: account.user, name: APP_NAME).order(:id).first
  puts "  aplikace #{APP_NAME}: #{app ? "existuje (id #{app.id})" : 'chybí → vytvořím'}"
  targets.each { |f| puts "  zapíšu token do: #{f}" }

  unless opts[:execute]
    puts "\nNanečisto — nic nezapsáno. Ostře: přidej --execute."
    exit 0
  end

  app ||= ensure_app!(account.user)
  token = account.user.token_for_app(app)&.token
  fail!('Token se nepodařilo získat ani vytvořit') if token.nil? || token.empty?
  targets.each { |f| append_entry!(f, username, token, opts) }
  exit 0
end

# Plný režim: zbylé povinné vstupy
fail!('Chybí --name') if opts[:name].nil? || opts[:name].empty?
fail!("--lang musí být jedno z: #{LANGS.join(', ')}") unless LANGS.include?(opts[:lang])
fail!("--type musí být jedno z: #{TYPES.join(', ')}") unless TYPES.include?(opts[:type])
fail!("--family musí být jedno z: #{FAMILIES.join(', ')}") unless FAMILIES.include?(opts[:family])
fail!("Neplatný e-mail: #{opts[:email]}") unless opts[:email].match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)

# Obsazenost: Mastodon (bez ohledu na velikost písmen), e-mail, klíč v yml.
fail!("Účet @#{username} už v Mastodonu existuje") if Account.find_local(username)
fail!("E-mail #{opts[:email]} už má jiný uživatel") if User.exists?(email: opts[:email].downcase)
opts[:accounts_files].each do |f|
  fail!("Klíč '#{username}' už je v #{f}") if accounts_in(f).key?(username)
end

display_name = opts[:name].end_with?(BOT_SUFFIX.strip) ? opts[:name] : "#{opts[:name]}#{BOT_SUFFIX}"
fail!("Zobrazované jméno je delší než #{Account::DISPLAY_NAME_LENGTH_LIMIT} znaků (#{display_name.length}): #{display_name}") if display_name.length > Account::DISPLAY_NAME_LENGTH_LIMIT

# ------------------------------------------------------------
# Krok 3: sestavit objekty (zatím neuložené) a nechat je ověřit Mastodonem
# ------------------------------------------------------------
# Stejné jako tootctl accounts create: náhodné heslo, které se nikde
# nevypisuje ani neukládá jinam než jako hash v DB.
account = Account.new(username: username)
account.display_name = display_name
account.note = opts[:bio] if opts[:bio]
account.bot = true # actor_type = 'Service'
account.discoverable = opts[:discoverable]
account.indexable = true
account.locked = false

user = User.new(
  email: opts[:email],
  password: SecureRandom.hex(32),
  agreement: true,
  locale: opts[:lang],
  chosen_languages: [opts[:lang]],
  bypass_registration_checks: true, # bez kontroly MX a registračních pravidel (jako tootctl)
  # Potvrzený už při vytvoření (jako tootctl --confirmed). Bez toho Devise
  # po uložení pošle na adresu účtu výzvu k potvrzení e-mailu
  # (stalo se u @hrzinap 8.12.2026).
  confirmed_at: Time.now.utc
)
user.account = account

skipped = []
bot_user_settings(opts[:lang]).each do |k, v|
  user.settings[k] = v
rescue UserSettings::KeyError
  skipped << k
end
warn "  ⚠️  Tato verze Mastodonu nezná nastavení: #{skipped.join(', ')} (přeskočeno)" unless skipped.empty?

errors = []
errors += account.errors.full_messages.map { |m| "účet: #{m}" } unless account.valid?
errors += user.errors.full_messages.map { |m| "uživatel: #{m}" } unless user.valid?

_, missing_lists = resolve_lists(list_titles)
errors << "@zpravobot nemá seznamy: #{missing_lists.join(', ')}" unless missing_lists.empty?

puts <<~PREVIEW
  username:        #{username}
  e-mail:          #{opts[:email]}
  zobrazované:     #{display_name}
  bio:             #{opts[:bio] || '(doplní profile sync)'}
  jazyk:           #{opts[:lang]} (locale, chosen_languages, default_language)
  bot / adresář:   Service / #{opts[:discoverable] ? 'discoverable' : 'NEdiscoverable'}, indexable
  aplikace:        #{APP_NAME} (#{APP_SCOPES})
  yml záznam:      aggregator: #{opts[:aggregator]}, type: #{opts[:type]}, family: #{opts[:family]}, categories: [#{opts[:categories].join(', ')}]
  zapíšu do:       #{opts[:accounts_files].join(', ')}
  mazání:          #{describe_cleanup(opts[:retention])}
  sleduje:         #{FOLLOW_ACCOUNTS.map { |a| '@' + a.compact.join('@') }.join(', ')}
  seznamy:         #{list_titles.join(' | ')}#{list_platform ? '' : '  (bez platformního: chybí --list-platform / --profile)'}#{opts[:lists].empty? ? '  (bez tématického: chybí --lists)' : ''}
  sync profilu:    #{opts[:profile] ? "#{opts[:profile][:platform]}:@#{opts[:profile][:handle]}, retence #{opts[:retention]} dní" : 'NE (bez --profile)'}
PREVIEW

unless errors.empty?
  errors.each { |e| warn "  ❌ #{e}" }
  fail!('Mastodon by účet nepřijal — nic nezaloženo.')
end
puts '  ✅ Validace Mastodonu prošly.'

unless opts[:execute]
  puts "\nNanečisto — nic nezaloženo ani nezapsáno. Ostře: stejný příkaz + --execute."
  exit 0
end

# ------------------------------------------------------------
# Krok 4: ostré založení
# ------------------------------------------------------------
# Účet, uživatel, aplikace a token v jedné transakci: když cokoli
# selže, v DB nezůstane polovičatý účet bez tokenu.
token = nil
ActiveRecord::Base.transaction do
  user.save!
  app = ensure_app!(user)
  token = user.token_for_app(app)&.token
  raise 'token se nevytvořil' if token.nil? || token.empty?
  # Automatické mazání příspěvků: bez něj by se příspěvky nemazaly nikdy.
  build_cleanup_policy(account, opts[:retention]).first.save!
end

# Schválení až po commitu. Server má registrace se schvalováním, takže
# Mastodon (before_create :set_approved) uloží účet jako neschválený bez
# ohledu na to, co mu předáme. approve! ho schválí, a protože je účet už
# potvrzený, rovnou spustí prepare_new_user!: BootstrapTimelineWorker
# (automatické sledování) a za hodinu uvítací e-mail na adresu účtu.
#
# POZOR, neměnit na postup z tootctl (confirmed_at = nil +
# mark_email_as_confirmed! a teprve pak approve!): potvrzení e-mailu
# u ještě neschváleného účtu spustí after_confirmation_tasks →
# notify_staff_about_pending_account! a všem adminům odejde
# „nový účet čeká na schválení“ (stalo se u @hrzinap 8.12.2026).
user.approve!
puts "  ✅ Účet @#{username} založen (id #{account.id}), potvrzen a schválen; heslo zahozeno."
follow_default_accounts(account)
add_to_lists(account, list_titles)

# ------------------------------------------------------------
# Krok 5: zápis tokenu do mastodon_accounts.yml
# ------------------------------------------------------------
begin
  opts[:accounts_files].each { |f| append_entry!(f, username, token, opts) }
rescue StandardError, SystemExit => e
  warn "  ❌ Zápis do souboru selhal (#{e.message}). Účet EXISTUJE."
  warn "     Oprava: stejný příkaz s --only-token --execute (doplní jen chybějící záznamy)."
  exit 1
end

# ------------------------------------------------------------
# Krok 6: počáteční sync profilu (jen s --profile)
# ------------------------------------------------------------
# Selhání syncu neruší založení: účet i token jsou hotové, sync jde
# zopakovat přes --only-profile.
profile_ok = nil
if opts[:profile]
  profile_ok = run_initial_profile_sync(zbnw_root_for(opts[:accounts_files].first), opts, username, dry_run: false)
  if profile_ok
    puts '  ✅ Profil synchronizován.'
  else
    warn '  ⚠️  Sync profilu selhal (podrobnosti výše). Účet a token jsou v pořádku.'
    warn "     Zopakovat: --username #{username} --profile #{opts[:profile][:platform]}:#{opts[:profile][:handle]} --retention #{opts[:retention]} --only-profile --execute"
  end
end

puts <<~NEXT

  Hotovo. Další kroky:
    - zdroj: config/sources/<id>.yml s target.mastodon_account: #{username}
      (profile_sync.retention_days: #{opts[:retention]}, ať sedí pole „retence:“)
    - profil: #{profile_ok ? 'hotový; dál ho udržuje pravidelný sync podle zdroje' : 'bez --profile / nepovedl se → --only-profile'}
    - test prostředí má vlastní mastodon_accounts.yml: pokud tam účet
      potřebuješ, --only-token --execute --accounts-file /app/data/zbnw-ng-test/config/mastodon_accounts.yml
NEXT
