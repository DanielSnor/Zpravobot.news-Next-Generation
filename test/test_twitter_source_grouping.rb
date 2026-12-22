#!/usr/bin/env ruby
# frozen_string_literal: true

# Zdroje, které čtou týž účet na X (@chmuchmi, @mzvcr), se plánovaly každý zvlášť.
# Měly stejný interval, ale jinou fázi, takže každý stahoval tutéž stránku z Nitteru
# sám a sdílená cache se nikdy nepotkala (dnes 1 z 54 stažení do 2 minut od
# sourozence). Teď jsou skupina: když je na řadě kterýkoli, běží všichni, hned za
# sebou, a o novosti tweetu dál rozhoduje každý zdroj sám.
#
# Použití: ruby test/test_twitter_source_grouping.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end

require 'time'
require_relative '../lib/config/config_loader'
require_relative '../lib/orchestrator'

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  ✅ #{name}"
    $passed += 1
  else
    puts "  ❌ #{name}: čekáno #{expected.inspect}, je #{actual.inspect}"
    $failed += 1
  end
end

NITTER = 'http://nitter.test:8080'

def src(id, handle, interval: 10, platform: 'twitter', nitter: NITTER)
  { id: id, platform: platform, source: { handle: handle, nitter_instance: nitter },
    scheduling: { interval_minutes: interval } }
end

# Stav zdroje: kdy byl naposled zkontrolován (minut zpět)
class FakeState
  def initialize(ago_minutes)
    @ago = ago_minutes
  end

  def get_source_state(id)
    ago = @ago[id]
    ago.nil? ? nil : { last_check: Time.now - (ago * 60) }
  end
end

def runner(ago)
  r = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  r.instance_variable_set(:@state_manager, FakeState.new(ago))
  r
end

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

def due?(r, data)
  cfg = Config::SourceConfig.new(data)
  r.send(:source_due?, cfg, r.instance_variable_get(:@state_manager).get_source_state(cfg.id))
end

puts "\n--- skupina je na řadě společně ---"
a = src('chmuchmi_twitter', 'chmuchmi')
b = src('vystrahy_chmuchmi_twitter', 'chmuchmi')
other = src('jiny_twitter', 'jiny')
# a byl zkontrolován před 11 min (na řadě), b před 4 min (ještě ne)
r = runner('chmuchmi_twitter' => 11, 'vystrahy_chmuchmi_twitter' => 4, 'jiny_twitter' => 4)
test 'bez seskupení sourozenec na řadě není', false, due?(r, b)
quietly { r.send(:group_twitter_sources, [a, b, other]) }
test 'po seskupení je sourozenec na řadě s prvním', true, due?(r, b)
test 'cizí účet zůstává podle svého intervalu', false, due?(r, other)

puts "\n--- nic na řadě ---"
r = runner('chmuchmi_twitter' => 3, 'vystrahy_chmuchmi_twitter' => 4)
quietly { r.send(:group_twitter_sources, [a, b]) }
test 'když není na řadě nikdo, nikdo se nepřidá', false, due?(r, b)

puts "\n--- pořadí ---"
x = src('x_twitter', 'xx')
y = src('y_twitter', 'yy')
r = runner('chmuchmi_twitter' => 11, 'vystrahy_chmuchmi_twitter' => 4)
ordered = nil
quietly { ordered = r.send(:group_twitter_sources, [a, x, y, b]) }
test 'sourozenci jdou hned za sebou', %w[chmuchmi_twitter vystrahy_chmuchmi_twitter x_twitter y_twitter], ordered.map { |s| s[:id] }
test 'nic se neztratí ani nezdvojí', 4, ordered.size

puts "\n--- co se nesdružuje ---"
n2 = src('jiny_nitter', 'chmuchmi', nitter: 'http://other:8080')
rss = src('rss_chmuchmi', 'chmuchmi', platform: 'rss')
r = runner('chmuchmi_twitter' => 11, 'jiny_nitter' => 4, 'rss_chmuchmi' => 4)
quietly { r.send(:group_twitter_sources, [a, n2, rss]) }
test 'jiný Nitter je jiná skupina', false, due?(r, n2)
test 'jiná platforma se nesdružuje', false, due?(r, rss)

puts "\n--- velikost písmen a @ ---"
c = src('mzvcr_twitter', 'mzvcr', interval: 50)
d = src('drozd_mzvcr_twitter', '@MZVCR', interval: 10)
r = runner('mzvcr_twitter' => 20, 'drozd_mzvcr_twitter' => 11)
quietly { r.send(:group_twitter_sources, [c, d]) }
test 'MZVCR a @mzvcr je týž účet, pomalý zdroj jde s rychlým', true, due?(r, c)

puts "\n--- zdroj bez stavu ---"
r = runner({})
quietly { r.send(:group_twitter_sources, [a, b]) }
test 'nový zdroj (bez stavu) je na řadě', true, due?(r, a)

puts "\n#{$passed} prošlo, #{$failed} selhalo"
exit($failed.zero? ? 0 : 1)
