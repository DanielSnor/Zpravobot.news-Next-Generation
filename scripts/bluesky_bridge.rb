#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Zpravobot: zapnutí mostu na Bluesky (Bridgy Fed) pro boty
# ============================================================
#
# CO SKRIPT DĚLÁ:
#   1. bridge: bot začne sledovat @bsky.brid.gy@bsky.brid.gy, tím most
#      založí jeho účet na Bluesky a začne přenášet příspěvky.
#      Účty mladší než 7 dní most nebere, skript je odmítne.
#   2. groups: až účet na Bluesky vznikne, přidá ho na účtu zpravobot.news
#      do kompletního seznamu, kompletního mute seznamu, mute seznamu
#      a balíčku podle tématu a mezi sledované účty.
#   Co už je hotové, přeskočí, takže jde spustit opakovaně.
#   Zápisy na Bluesky mají rozestup 30 s a strop 50 za 24 hodin (asi deset
#   botů; WRITE_PAUSE a DAILY_LIMIT v lib/publishers/bluesky_groups.rb).
#   Bot, který se do stropu nevejde, se ten den vůbec nezapne: stačí pustit
#   týž příkaz další den znovu. Když Bluesky odmítne přihlášení nebo zápis,
#   běh hned skončí.
#   Účty, jejichž jméno začíná nebo končí podtržítkem, most neumí.
#
# KDY MOST NEZAPÍNAT: když je zdrojem bota účet na Bluesky, nebo když má
# subjekt na Bluesky vlastní živý účet. Skript to nepozná, ověřit předem.
#
# POUŽITÍ (v kontejneru jako root, po `source env.sh`):
#   bundle exec ruby scripts/bluesky_bridge.rb --bot "biscz=goverment & state"
#   bundle exec ruby scripts/bluesky_bridge.rb --file boti.txt --execute --wait 600
#
#   --bot "JMENO=TÉMA"  lze opakovat; víc témat oddělit svislítkem:
#                       "rsd_oficialni=goverment & state|transport & travel"
#   --file CESTA        totéž, jeden bot na řádek (# = komentář)
#   --step KROK         bridge | groups | all (výchozí all)
#   --wait SEKUND       jak dlouho čekat, než účty na Bluesky vzniknou
#                       (výchozí 0; nehotové pak dodělá další běh)
#   --execute           ostrý běh; bez něj nanečisto
#
# Témata: viz TOPICS v lib/publishers/bluesky_groups.rb

$stdout.sync = true

MASTODON_ROOT = ENV['MASTODON_ROOT'] || '/app/code'
BRIDGE        = %w[bsky.brid.gy bsky.brid.gy].freeze
MIN_AGE_DAYS  = 7

# --- Krok 1 běží uvnitř Mastodonu (rails runner), argumenty: ostře? jména ---
if defined?(Rails)
  execute = ARGV.shift == 'execute'
  bridge  = Account.find_remote(*BRIDGE) or abort "❌ Server nezná @#{BRIDGE.join('@')}"
  failed  = 0
  ARGV.each do |name|
    account = Account.find_local(name)
    problem = if account.nil? then 'účet neexistuje'
              elsif account.suspended? then 'účet je pozastavený'
              elsif account.created_at > MIN_AGE_DAYS.days.ago
                "účet je mladší než #{MIN_AGE_DAYS} dní (založen #{account.created_at.strftime('%-d. %-m. %Y %H:%M')} UTC)"
              end
    if problem
      failed += 1
      warn "  ❌ @#{name}: #{problem}"
    elsif account.following?(bridge) || account.requested?(bridge)
      puts "  ↷ @#{name}: most už sleduje"
    elsif execute
      FollowService.new.call(account, bridge)
      puts "  ✅ @#{name}: sleduje most"
    else
      puts "  • @#{name}: začal by sledovat most"
    end
  rescue StandardError => e
    failed += 1
    warn "  ❌ @#{name}: #{e.class}: #{e.message}"
  end
  exit(failed.zero? ? 0 : 1)
end

require 'optparse'
require_relative '../lib/publishers/bluesky_groups'

opts = { bots: [], step: 'all', wait: 0, execute: false }
OptionParser.new do |o|
  o.on('--bot SPEC') { |v| opts[:bots] << v }
  o.on('--file PATH') do |v|
    opts[:bots].concat(File.readlines(v, encoding: 'UTF-8', chomp: true).map(&:strip).reject { |l| l.empty? || l.start_with?('#') })
  end
  o.on('--step STEP', %w[bridge groups all]) { |v| opts[:step] = v }
  o.on('--wait SECONDS', Integer) { |v| opts[:wait] = v }
  o.on('--execute') { opts[:execute] = true }
end.parse!(ARGV)

bots = opts[:bots].to_h do |spec|
  name, topics = spec.split('=', 2)
  [name.strip.delete_prefix('@'), topics.to_s.split('|').map(&:strip).reject(&:empty?)]
end
abort '❌ Chybí --bot nebo --file' if bots.empty?

unbridgeable = bots.keys.reject { |name| Publishers::BlueskyGroups.bridgeable?(name) }
unless unbridgeable.empty?
  abort "❌ Jméno začíná nebo končí podtržítkem, most takové účty nepřenáší: #{unbridgeable.map { |n| "@#{n}" }.join(', ')}"
end

puts opts[:execute] ? '=== OSTRÝ BĚH ===' : '=== NANEČISTO (ostře s --execute) ==='

# Zařazení se ověří dřív, než se zapne první most: překlep v tématu by
# jinak nechal bota na Bluesky mimo všechny seznamy.
begin
  groups = Publishers::BlueskyGroups.new
rescue Publishers::BlueskyPublisher::BlueskyAuthError => e
  abort "❌ Bluesky odmítl přihlášení, nic se nespustilo: #{e.message}"
end
bots.each do |name, topics|
  names = Publishers::BlueskyGroups.targets(topics, lists: groups.lists, packs: groups.packs).map { |t| t[:name] }
  puts "  @#{name} → #{names.join(' · ')} · sledované účty"
rescue ArgumentError => e
  abort "❌ @#{name}: #{e.message}"
end

bots, later = groups.split_by_limit(bots)
puts "\nDo dnešního stropu zbývá #{groups.writes_left} zápisů z #{Publishers::BlueskyGroups::DAILY_LIMIT}, dnes se vejde botů: #{bots.size}"
puts "  ⏭  Odloženo, pustit znovu další den: #{later.keys.map { |n| "@#{n}" }.join(', ')}" unless later.empty?
exit 0 if bots.empty?

ok = true
unless opts[:step] == 'groups'
  puts "\n--- 1. most ---"
  cmd = ['env', "HOME=#{MASTODON_ROOT}", 'RAILS_ENV=production', "#{MASTODON_ROOT}/bin/rails", 'runner',
         File.expand_path(__FILE__), opts[:execute] ? 'execute' : 'dry', *bots.keys]
  cmd = ['/usr/local/bin/gosu', 'cloudron:cloudron', *cmd] if Process.uid.zero?
  run = -> { system(*cmd, chdir: MASTODON_ROOT) }
  ok  = defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call
end

unless opts[:step] == 'bridge'
  puts "\n--- 2. skupiny na Bluesky ---"
  pending  = bots.dup
  deadline = Time.now + (opts[:execute] ? opts[:wait] : 0)
  loop do
    pending.to_a.each do |name, topics|
      did = groups.bridged_did(name) or next
      names = opts[:execute] ? groups.add(did, topics) : groups.missing(did, topics).map { |t| t[:name] }
      label = opts[:execute] ? 'přidán' : 'přidal by se'
      puts names.empty? ? "  ↷ @#{name}: všude už je" : "  ✅ @#{name}: #{label} → #{names.join(' · ')}"
      pending.delete(name)
    rescue Publishers::BlueskyPublisher::BlueskyAuthError, Publishers::BlueskyPublisher::BlueskyRateLimitError => e
      abort "❌ @#{name}: Bluesky zápisy odmítá, končím: #{e.message}"
    rescue StandardError => e
      ok = false
      pending.delete(name)
      warn "  ❌ @#{name}: #{e.class}: #{e.message}"
    end
    break if pending.empty? || Time.now >= deadline

    sleep 15
  end
  unless pending.empty?
    ok = false if opts[:execute]
    puts "  ⏳ Na Bluesky zatím nejsou: #{pending.keys.map { |n| "@#{n}" }.join(', ')} (dodělat přes --step groups)"
  end
end
exit(ok ? 0 : 1)
