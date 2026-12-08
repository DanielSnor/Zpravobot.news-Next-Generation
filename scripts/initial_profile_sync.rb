#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Zpravobot: Počáteční synchronizace profilu nového bota
# ============================================================
#
# K ČEMU:
#   Pravidelná synchronizace profilů (bin/sync_profiles.rb) jede jen podle
#   konfigurace zdroje (config/sources/<id>.yml). Nový účet ale zdroj
#   ještě nemá, a přesto má hned po založení dostat avatar, hlavičku, bio
#   a pole profilu (x:/web:/spravuje:/retence:). Tenhle skript sestaví
#   konfiguraci zdroje jen v paměti (global → platforma → zdroj, stejně
#   jako ConfigLoader#load_source) a pustí na ni TENTÝŽ kód jako
#   pravidelná synchronizace (ProfileSyncRunner#sync_source). Žádný
#   soubor zdroje nevzniká.
#
# KDO HO VOLÁ:
#   Normálně scripts/create_mastodon_account.rb s --profile, hned po
#   založení účtu. Ručně jde pustit i samostatně, třeba když počáteční
#   synchronizace selhala (Nitter nedostupný apod.).
#
# JAK SPUSTIT (v kontejneru, jako cloudron, s env.sh kvůli NITTER_INSTANCE):
#   cd /app/data/zbnw-ng && source env.sh && \
#     bundle exec ruby scripts/initial_profile_sync.rb \
#       --platform twitter --handle hrzinap --account hrzinap \
#       --lang cs --retention 14 [--dry-run]
#
# PŘEPÍNAČE:
#   --platform P     twitter | bluesky (ostatní platformy potřebují
#                    cookies/browserless a zdroj — přes bin/sync_profiles.rb)
#   --handle H       handle na zdrojové platformě (bez @)
#   --account A      klíč účtu v config/mastodon_accounts.yml (token se
#                    čte odtud, nikdy se nevypisuje)
#   --lang L         jazyk popisků polí: cs | en | sk (výchozí cs)
#   --retention N    dní do pole „retence:“; MUSÍ odpovídat budoucímu
#                    zdroji (profile_sync.retention_days). Twitter zdroje
#                    mají nejčastěji 14 (242×), pak 30 (62×) a 7 (55×).
#                    Kdyby se lišilo, srovná to první pravidelný sync.
#   --dry-run        jen náhled (načte profil, nic na Mastodon nepošle)
#
# NÁVRATOVÝ KÓD: 0 = synchronizováno (nebo náhled), 1 = chyba.
# Log: logs/initial_profile_sync_YYYYMMDD.log (+ stdout).
# ============================================================

require 'optparse'

# bin/sync_profiles.rb má hlavní běh za `if $0 == __FILE__`, takže
# require jen načte třídu ProfileSyncRunner (a bundler/setup, syncery,
# ConfigLoader, Logging) — nic nespustí.
require_relative '../bin/sync_profiles'

SUPPORTED = %w[twitter bluesky].freeze
ZBNW_ROOT = File.expand_path('..', __dir__)

opts = { lang: 'cs', dry_run: false }
OptionParser.new do |o|
  o.banner = 'Použití: bundle exec ruby scripts/initial_profile_sync.rb --platform twitter --handle H --account A --retention N [--lang cs] [--dry-run]'
  o.on('--platform P') { |v| opts[:platform] = v.strip }
  o.on('--handle H') { |v| opts[:handle] = v.strip.delete_prefix('@') }
  o.on('--account A') { |v| opts[:account] = v.strip }
  o.on('--lang L') { |v| opts[:lang] = v.strip }
  o.on('--retention N', Integer) { |v| opts[:retention] = v }
  o.on('--dry-run') { opts[:dry_run] = true }
end.parse!(ARGV)

def fail!(msg)
  warn "❌ #{msg}"
  exit 1
end

fail!("--platform musí být jedno z: #{SUPPORTED.join(', ')}") unless SUPPORTED.include?(opts[:platform])
fail!('Chybí --handle') if opts[:handle].to_s.empty?
fail!('Chybí --account') if opts[:account].to_s.empty?
fail!('Chybí --retention (musí odpovídat budoucímu zdroji)') unless opts[:retention]
unless Syncers::BaseProfileSyncer::VALID_RETENTION_DAYS.include?(opts[:retention])
  fail!("--retention musí být jedno z: #{Syncers::BaseProfileSyncer::VALID_RETENTION_DAYS.join(', ')}")
end

Logging.setup(name: 'initial_profile_sync', dir: File.join(ZBNW_ROOT, 'logs'), keep_days: 7)

# ------------------------------------------------------------
# Konfigurace zdroje jen v paměti — stejné slučování jako load_source:
# global → platforma → zdroj, pak doplnění tokenu a instance
# z mastodon_accounts.yml (CredentialsResolver).
# ------------------------------------------------------------
loader = Config::ConfigLoader.new(File.join(ZBNW_ROOT, 'config'))
fail!("Účet '#{opts[:account]}' není v config/mastodon_accounts.yml") unless loader.mastodon_account_ids.map(&:to_s).include?(opts[:account])

global = loader.load_global_config
source_hash = {
  id: "#{opts[:account]}_#{opts[:platform]}_initial",
  enabled: true,
  platform: opts[:platform],
  language: opts[:lang],
  source: { handle: opts[:handle] },
  target: { mastodon_account: opts[:account] },
  profile_sync: { enabled: true, retention_days: opts[:retention] }
}
merged = Config::ConfigMerger.new.merge(global, loader.load_platform_config(opts[:platform]), source_hash)
Config::CredentialsResolver.new.resolve(merged, loader.method(:mastodon_credentials), global)
source = Config::SourceConfig.new(merged)
fail!('Token účtu se nepodařilo dohledat') if source.mastodon_token.to_s.empty?

# ------------------------------------------------------------
# Tentýž běh jako pravidelná synchronizace pro jeden zdroj.
# sync_source a @account_platforms jsou interní části ProfileSyncRunner;
# @account_platforms určuje text pole „spravuje:“ (z jakých platforem
# bot publikuje) — nový účet má zatím jen tuto jednu.
# ------------------------------------------------------------
runner = ProfileSyncRunner.new(dry_run: opts[:dry_run])
runner.instance_variable_set(:@account_platforms, { opts[:account] => [opts[:platform]] })
Logging.info("[initial] @#{opts[:handle]} (#{opts[:platform]}) → #{opts[:account]}, lang #{opts[:lang]}, retence #{opts[:retention]} d#{opts[:dry_run] ? ', NÁHLED' : ''}")
runner.send(:sync_source, source)

stats = runner.instance_variable_get(:@stats)
Logging.info("[initial] výsledek: #{stats.inspect}")
exit(stats[:errors].to_i.zero? ? 0 : 1)
