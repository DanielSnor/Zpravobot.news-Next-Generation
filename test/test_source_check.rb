#!/usr/bin/env ruby
# frozen_string_literal: true

# Kontrola nastavení zdrojů (Config::SourceCheck) a její hlášení v údržbotovi
# Run: ruby test/test_source_check.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'tmpdir'
require 'fileutils'
require_relative '../lib/health/checks/source_config_check'

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  \e[32m✓\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m✗\e[0m #{name}"
    puts "    Expected: #{expected.inspect}"
    puts "    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

def check(sources)
  Dir.mktmpdir do |dir|
    %w[sources platforms].each { |name| FileUtils.mkdir_p(File.join(dir, name)) }
    File.write(File.join(dir, 'platforms/rss.yml'), "profile_sync:\n  enabled: false\n")
    File.write(File.join(dir, 'mastodon_accounts.yml'), "bot:\n  token: x\nother:\n  token: x\n")
    sources.each { |id, yaml| File.write(File.join(dir, 'sources', "#{id}.yml"), yaml) }
    yield dir
  end
end

def problems(sources)
  check(sources) { |dir| Config::SourceCheck.new(dir).problems }
end

def source(feed: 'https://rss.example/a.xml', account: 'bot', extra: '')
  "platform: rss\nenabled: true\nsource:\n  feed_url: \"#{feed}\"\ntarget:\n  mastodon_account: #{account}\n#{extra}"
end

test('správné nastavení projde', [], problems('a' => source(extra: "filtering:\n  skip_replies: true\n")))
test('překlep ve volbě, s návrhem', ['a: neznámá volba filtering.skip_replys, nemá být skip_replies?'],
     problems('a' => source(extra: "filtering:\n  skip_replys: true\n")))
test('překlep v názvu oddílu', ['a: neznámá volba filterng, nemá být filtering?'],
     problems('a' => source(extra: "filterng:\n  skip_replies: true\n")))
test('volba v nesprávném oddílu', ['a: neznámá volba processing.skip_replies'],
     problems('a' => source(extra: "processing:\n  skip_replies: true\n")))
{ 'nitter_processing' => "nitter_processing:\n  enabled: true\n", 'truncation.soft_threshold' => "truncation:\n  soft_threshold: 950\n",
  'truncation.full_text_domain' => "truncation:\n  full_text_domain: x.com\n", 'content.include_thumbnail' => "content:\n  include_thumbnail: true\n",
  'url.domain_fixes' => "url:\n  domain_fixes: []\n", 'thread_handling.cache_enabled' => "thread_handling:\n  cache_enabled: true\n" }.each do |key, extra|
  test("zrušená volba #{key} se hlásí", true, problems('a' => source(extra: extra)).join.start_with?("a: neznámá volba #{key}"))
end
test('stejný feed na stejný účet', ['a a b: stejný zdroj na stejný účet, vše vyjde 2×'],
     problems('a' => source, 'b' => source))
test('stejný feed na jiný účet je v pořádku', [], problems('a' => source, 'b' => source(account: 'other')))
test('pozastavený zdroj se nehlásí', [], problems('a' => source, 'b' => source.sub('enabled: true', 'enabled: false')))
SYNC_ON = "profile_sync:\n  enabled: true\n"
other_feed = 'https://rss.example/b.xml'
test('profil z víc zdrojů', ['bot: profil se bere z víc zdrojů (a, b), profile_sync má mít zapnutý jen jeden'],
     problems('a' => source(extra: SYNC_ON), 'b' => source(feed: other_feed, extra: SYNC_ON)))
test('profil z jednoho zdroje je v pořádku', [],
     problems('a' => source(extra: SYNC_ON), 'b' => source(feed: other_feed, extra: "profile_sync:\n  enabled: false\n")))
test('bez profile_sync platí výchozí hodnota platformy', [], problems('a' => source(extra: SYNC_ON), 'b' => source(feed: other_feed)))
test('platforma s profilem zapnutým od začátku', 1,
     problems('a' => source(extra: SYNC_ON), 'b' => source(feed: other_feed).sub('platform: rss', 'platform: twitter')).size)
social = ->(profile) { problems('a' => source(extra: "profile_sync:\n  enabled: true\n  social_profile:#{profile}\n")) }
test('profil odjinud', [], social.call(" {platform: twitter, handle: web}"))
test('překlep v účtu profilu', ['a: neznámá volba profile_sync.social_profile.handel, nemá být handle?'], social.call(' {platform: twitter, handel: web}'))
test('profil bez účtu', ['a: v profile_sync.social_profile chybí handle'], social.call(' {platform: twitter}'))
test('profil z neznámé platformy', ['a: z platformy tiktok se profil brát neumí (profile_sync.social_profile)'], social.call(' {platform: tiktok, handle: web}'))
test('profil jen jménem', ['a: profile_sync.social_profile má mít platform a handle'], social.call(' web'))
test('neznámý účet', ['a: účet nikdo není v mastodon_accounts.yml'], problems('a' => source(account: 'nikdo')))
test('chyba v zápisu', true, problems('a' => "platform: [rss\n").first.to_s.start_with?('a: chyba v zápisu'))
test('prázdný soubor', ['a: soubor není platné nastavení'], problems('a' => ''))

check('a' => source) do |dir|
  test('údržbot: v pořádku', :ok, HealthChecks::SourceConfigCheck.new(config_dir: dir).run.level)
end
broken = (1..7).to_h { |i| ["z#{i}", source(feed: "https://rss.example/#{i}", account: 'nikdo')] }
check(broken) do |dir|
  result = HealthChecks::SourceConfigCheck.new(config_dir: dir).run
  test('údržbot: varování', :warning, result.level)
  test('údržbot: vypíše pět a počet dalších', 'a další (2)', result.message.lines.last)
end

# Volby v platformách musí kontrola znát taky, zdroj je smí přepsat
platform_keys = Dir[File.expand_path('../config/platforms/*.yml', __dir__)].flat_map do |path|
  (YAML.safe_load(File.read(path)) || {}).flat_map { |s, v| v.is_a?(Hash) ? v.keys.map { |k| [s, k] } : [[nil, s]] }
end
test('zná všechny volby z config/platforms', [],
     platform_keys.uniq.reject { |section, key| Config::SourceCheck::KNOWN[section]&.include?(key) })

puts
puts "Results: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
