#!/usr/bin/env ruby
# frozen_string_literal: true

# create_source.rb: zakládání zdroje parametry i rozhovorem; bez DB a sítě
# Run: ruby test/test_create_source.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'tmpdir'
require 'fileutils'
require 'stringio'
require 'yaml'
require_relative '../lib/source_wizard/source_generator'
require 'json'
require_relative '../lib/adapters/factory'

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

def section(title) = puts("\n--- #{title} ---")

ACCOUNTS = "web:\n  token: x\nsbirka:\n  token: x\n  aggregator: true\ncizi:\n  token: x\n  instance: https://mastodonczech.cz\n"
Result = Struct.new(:error, :sources, :start, :output, :accounts, :saved_before_start) do
  def yaml = sources.values.first
end

# @param input [String] odpovědi na klávesnici
# @param existing [Hash] id => YAML zdrojů, které už existují
def create(params, input: '', existing: {}, database: true)
  Dir.mktmpdir do |dir|
    %w[sources platforms].each { |name| FileUtils.mkdir_p(File.join(dir, name)) }
    FileUtils.cp(Dir[File.expand_path('../config/platforms/*.yml', __dir__)], File.join(dir, 'platforms'))
    File.write(File.join(dir, 'mastodon_accounts.yml'), ACCOUNTS)
    existing.each { |id, yaml| File.write(File.join(dir, 'sources', "#{id}.yml"), yaml) }
    result = Result.new(nil, {}, nil)
    old_in, old_out = $stdin, $stdout
    $stdin = StringIO.new(input)
    $stdout = StringIO.new
    begin
      generator = SourceGenerator.new(config_dir: dir, answers: SourceWizard::Answers.parse(params))
      generator.define_singleton_method(:init_source_state) do |id, time|
        result.saved_before_start = File.exist?(File.join(dir, 'sources', "#{id}.yml"))
        result.start = time if database
        database
      end
      generator.run
    rescue SourceWizard::Error => e
      result.error = e.message
    ensure
      result.output = $stdout.string
      $stdin, $stdout = old_in, old_out
    end
    Dir[File.join(dir, 'sources', '*.yml')].each do |path|
      id = File.basename(path, '.yml')
      result.sources[id] = YAML.safe_load(File.read(path)) unless existing.key?(id)
    end
    result.accounts = File.read(File.join(dir, 'mastodon_accounts.yml'))
    result
  end
end

RSS = %w[--yes --platform rss --feed-url https://web.cz/rss --account web].freeze
SYNCED = "id: web_twitter\nenabled: true\nplatform: twitter\nsource:\n  handle: web\ntarget:\n  mastodon_account: web\nprofile_sync:\n  enabled: true\n"

section('Parametry: zdroj vznikne bez jediné otázky')
made = create(RSS + %w[--social-platform twitter --social-handle web --content-mode title --retention 14 --priority low
                       --url-fixes https://www.web.cz/ --keep-query web.cz --ok-if-idle --banned reklama,soutěž])
test('bez chyby', nil, made.error)
test('ID podle účtu a platformy', ['web_rss'], made.sources.keys)
test('zdroj a účet', ['rss', 'https://web.cz/rss', 'web'], [made.yaml['platform'], made.yaml['source']['feed_url'], made.yaml['target']['mastodon_account']])
test('profil z X', { 'enabled' => true, 'retention_days' => 14, 'social_profile' => { 'platform' => 'twitter', 'handle' => 'web' } }, made.yaml['profile_sync'])
test('titulek místo textu', true, made.yaml['content']['show_title_as_content'])
combined = ->(params) { create(params).yaml['content']['combine_title_and_content'] }
test('bez zadání titulek i text', [true, true], [combined.call(RSS), combined.call(%w[--yes --platform youtube --channel-id UCabcdefghijklmnopqrstuv --account web])])
test('Facebook a štítek threads jen text', [false, false], [combined.call(%w[--yes --platform facebook --feed-url https://rss.app/feeds/x.xml --account web]), combined.call(RSS + %w[--rss-label threads])])
test('jen text na přání', false, combined.call(RSS + %w[--content-mode text]))
test('odkazy s částí za otazníkem', { 'no_trim_domains' => ['web.cz'] }, made.yaml['url'])
test('doména bez https a www', ['web.cz'], made.yaml['processing']['url_domain_fixes'])
test('smí mlčet', { 'ok_if_idle' => true }, made.yaml['monitoring'])
test('zakázané fráze', %w[reklama soutěž], made.yaml['filtering']['banned_phrases'])
test('priorita', 'low', made.yaml['scheduling']['priority'])
test('začátek je teď', true, (Time.now - made.start).abs < 60)
test('začátek je v databázi dřív než soubor', false, made.saved_before_start)
test('nezadané volby se nezapíší', [nil, nil], create(RSS).yaml.values_at('url', 'monitoring'))
test('zvolený začátek', true, (Time.now - 86_400 - create(RSS + %w[--start 24h]).start).abs < 60)
test('začátek datem', Time.new(2026, 1, 30, 14, 0), create(RSS + ['--start', '2026-01-30 14:00']).start)

section('Ostatní platformy')
x = create(%w[--yes --platform twitter --handle @Web --account web --name Web])
test('X', ['web_twitter', 'Web', true, true], [x.sources.keys.first, x.yaml['source']['handle'], x.yaml['profile_sync']['enabled'], x.yaml['thread_handling']['enabled']])
test('intervaly u X', true, x.output.include?('high=10min, normal=20min, low=50min'))
test('intervaly u RSS', true, create(RSS).output.include?('high=10min, normal=20min, low=50min'))
test('Facebook má pevný interval', true, create(%w[--yes --platform facebook --feed-url https://rss.app/feeds/x.xml --account web]).output.include?('interval je pevný 60 min, priorita ho nemění'))
test('i jako RSS se štítkem', true, create(RSS + %w[--rss-label facebook]).output.include?('interval je pevný 60 min'))
test('YouTube má pevný interval', true, create(%w[--yes --platform youtube --channel-id UCabcdefghijklmnopqrstuv --account web]).output.include?('interval je pevný 30 min'))
bsky = create(%w[--yes --platform bluesky --handle web.cz --account web --name Web])
test('Bluesky', ['web_bluesky', 'web.cz'], [bsky.sources.keys.first, bsky.yaml['source']['handle']])
ig = create(%w[--yes --platform instagram --feed-url https://rss.app/feeds/a.xml --handle web --account web])
test('Instagram: profil z jeho účtu', ['web_instagram', 'instagram', 'web'], [ig.sources.keys.first, *ig.yaml['profile_sync']['social_profile'].values])
threads = create(%w[--yes --platform threads --feed-url https://rss.app/feeds/a.xml --handle web --account web])
test('Threads: profil z jeho účtu', %w[threads web], threads.yaml['profile_sync']['social_profile'].values)
yt = create(%w[--yes --platform youtube --channel-id UCabc --handle web --no-shorts --account sbirka])
test('YouTube: jen volby, které engine čte', false, yt.yaml['content'].key?('include_thumbnail'))
test('YouTube bez Shorts se tak opravdu stahuje', 'https://www.youtube.com/feeds/videos.xml?playlist_id=UULFabc',
     Adapters::Factory.build(Config::SourceConfig.new(JSON.parse(JSON.generate(yt.yaml), symbolize_names: true))).feed_url)
test('YouTube k agregátoru', ['sbirka_ucabc_youtube', true, false], [yt.sources.keys.first, yt.yaml['source']['no_shorts'], yt.yaml['profile_sync']['enabled']])
other = create(%w[--yes --platform twitter --handle web --name Web --account cizi])
test('jiná instance: jen volby, které engine čte', [{ 'max_length' => 500 }, { 'replace_to' => 'https://x.com/' }], [other.yaml['truncation'], other.yaml['url']])

section('Profil bota jen z jednoho zdroje')
second = create(%w[--yes --platform bluesky --handle web.cz --account web --name Web], existing: { 'web_twitter' => SYNCED })
test('druhý zdroj má sync vypnutý', [nil, false], [second.error, second.yaml['profile_sync']['enabled']])
second = create(%w[--yes --platform instagram --feed-url https://rss.app/feeds/a.xml --handle web --retention 14 --account web], existing: { 'web_twitter' => SYNCED })
test('nepotřebný účet profilu nevadí', [nil, false], [second.error, second.yaml&.dig('profile_sync', 'enabled')])
forced = create(%w[--yes --platform bluesky --handle web.cz --account web --name Web --profile-sync], existing: { 'web_twitter' => SYNCED })
test('vynucený druhý sync se neuloží', [{}, nil], [forced.sources, forced.start])
test('a řekne proč', true, forced.output.include?('profil se bere z víc zdrojů (web_twitter, web_bluesky)'))
test('stará chyba jinde nebrání', nil, create(RSS, existing: { 'jiny' => SYNCED.sub('source:', "preklep: 1\nsource:") }).error)

section('Špatné zadání: chyba, nic se neuloží')
{
  'chybí povinný údaj' => [%w[--yes --platform rss --account web], /--feed-url/],
  'chybí účet' => [%w[--yes --platform rss --feed-url https://web.cz/rss], /--account/],
  'účet neexistuje' => [RSS + %w[--account neni], /neni není v mastodon_accounts.yml/],
  'neznámá platforma' => [%w[--yes --platform myspace --account web], /možnosti jsou twitter/],
  'neznámý parametr' => [RSS + %w[--tokn x], /tokn/],
  'token parametrem' => [RSS + %w[--token x], /--token/],
  'parametr bez hodnoty' => [%w[--yes --platform], /--platform/],
  'prázdná hodnota' => [['--yes', '--platform', 'rss', '--account', 'web', '--feed-url', ''], /--feed-url/],
  'parametr jiné platformy' => [RSS + %w[--channel-id UCabc], /neplatí: --channel-id/],
  'špatný začátek' => [RSS + %w[--start vcera], /--start vcera/],
  'počet postů není číslo' => [RSS + %w[--max-posts hodne], /--max-posts hodne/],
  'profil Instagramu bez účtu' => [%w[--yes --platform instagram --feed-url https://rss.app/feeds/a.xml --account web --profile-sync], /potřebuje i --handle/],
  'profil Threads bez účtu' => [%w[--yes --platform threads --feed-url https://rss.app/feeds/a.xml --account web --profile-sync], /potřebuje i --handle/],
  'profil YouTube bez účtu' => [%w[--yes --platform youtube --channel-id UCabc --account web --profile-sync], /potřebuje i --handle/],
  'kanál bez UC' => [%w[--yes --platform youtube --channel-id web --account web], /UC/],
  'špatný feed na Bluesky' => [%w[--yes --platform bluesky --feed-url https://web.cz --account web], /formát URL/]
}.each do |name, (params, message)|
  result = create(params)
  test(name, [true, {}, nil], [result.error.to_s.match?(message), result.sources, result.start])
end
taken = create(RSS, existing: { 'web_rss' => SYNCED })
test('ID už existuje', [true, {}], [taken.error.to_s.include?('--id'), taken.sources])
test('jiné ID projde', ['web_novy'], create(RSS + %w[--id web_novy], existing: { 'web_rss' => SYNCED }).sources.keys)
down = create(RSS, database: false)
test('bez databáze se s --yes nic neuloží', [true, {}], [down.error.to_s.include?('databáze'), down.sources])

section('Rozhovor')
# platforma 6 = rss, feed, typ zdroje, účet 2 = existující, jeho ID, ID zdroje, rozšířené, jazyk, začátek, uložit
talk = create([], input: "6\nhttps://web.cz/rss\n\n2\nweb\n\n\n\n\n\n")
test('existující účet', [nil, 'web', ACCOUNTS], [talk.error, talk.yaml&.dig('target', 'mastodon_account'), talk.accounts])
talk = create([], input: "6\nhttps://web.cz/rss\n\n2\nneni\n3\n\n\n\n\n\n")
test('neznámý účet: zeptá se znovu', ['sbirka_web_rss'], talk.sources.keys)
fresh = create(%w[--quick], input: "6\nhttps://nove.cz/rss\n\n1\nnove\ntajny\n\n\n\n\n\n\n")
test('nový účet', [nil, ['nove_rss'], true], [fresh.error, fresh.sources.keys, fresh.accounts.include?("nove:\n  token: \"tajny\"")])
mixed = create(%w[--platform rss --feed-url https://web.cz/rss --account web --priority low --quick], input: "\n\n\n\n\n")
test('zadané otázky se přeskočí', [nil, 'low'], [mixed.error, mixed.yaml&.dig('scheduling', 'priority')])

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
