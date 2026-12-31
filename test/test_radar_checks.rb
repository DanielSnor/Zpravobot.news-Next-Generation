#!/usr/bin/env ruby
# frozen_string_literal: true

# Hlídání Radaru a Radbota: čerstvost radar.json, běh a odesílání bota
# Run: ruby test/test_radar_checks.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'json'
require 'socket'
require 'tmpdir'
require 'health/health_config'
require 'health/checks/radar_check'
require 'health/checks/radbot_check'
require 'monitoring/command_handlers'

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

def section(title)
  puts "\n--- #{title} ---"
end

def config(**values)
  HealthConfig.new.tap { |c| c.instance_variable_get(:@config).merge!(values) }
end

$answer = nil
server = TCPServer.new('127.0.0.1', 0)
Thread.new do
  loop do
    client = server.accept
    nil until client.gets.to_s.strip.empty?
    code, body = $answer
    client.write "HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    client.close
  end
end

def radar(minutes, port)
  $answer = [200, JSON.generate('generated_at' => Time.now.to_i - minutes * 60, 'stories' => ['ž' * 500])] if minutes
  HealthChecks::RadarCheck.new(config(radar_data_url: "http://127.0.0.1:#{port}/radar.json")).run
end
port = server.addr[1]

section 'Radar'
r = radar(40, port)
test('čerstvá data', [:ok, 'data před 40 min'], [r.level, r.message])
test('jeden vynechaný běh nevadí', :ok, radar(115, port).level)
r = radar(125, port)
test('stará data', [:warning, 'Neobnovuje se: data před 2 h', true], [r.level, r.message, r.transient])
$answer = [404, 'nic']
r = radar(nil, port)
test('chybějící soubor', [:critical, 'Nedostupný (radar.json: HTTP 404)', true], [r.level, r.message, r.transient])

# @param age [Numeric] před kolika minutami bot naposledy běžel
# @param log [Array<Array>] [před kolika hodinami, what]
def radbot(log = [], age: 10)
  Dir.mktmpdir do |dir|
    state = File.join(dir, 'stav.json')
    File.write(state, '{}')
    File.utime(Time.now, Time.now - age * 60, state)
    lines = log.map do |hours, what|
      JSON.generate('at' => Time.now.to_i - hours * 3600, 'what' => what, 'title' => "Titulek #{hours}", 'why' => 'HTTP 401')
    end
    File.write(File.join(dir, '10-za-6h.jsonl'), "#{lines.join("\n")}\n{\"useknut")
    HealthChecks::RadbotCheck.new(config(radbot_dir: dir)).run
  end
end

section 'Radbot'
r = radbot
test('ticho není chyba', [:ok, 'běží, příspěvků za 24 hodin: 0'], [r.level, r.message])
r = radbot([[30, 'post'], [9, 'post'], [5, 'skip'], [3, 'reply']])
test('počítá příspěvky i odpovědi za den', [:ok, 'běží, příspěvků za 24 hodin: 2'], [r.level, r.message])
r = radbot([[9, 'post'], [3, 'failed'], [1, 'skip']])
test('neodeslaný příspěvek', [:warning, 'Nedaří se odeslat „Titulek 3“: HTTP 401', true], [r.level, r.message, r.transient])
test('další pokus vyšel', :ok, radbot([[3, 'failed'], [2, 'post']]).level)
test('stará chyba už se nehlásí', :ok, radbot([[25, 'failed']]).level)
test('jeden vynechaný běh nevadí', :ok, radbot(age: 115).level)
r = radbot(age: 125)
test('neběží', [:warning, 'Neběží, naposledy před 2 h', true], [r.level, r.message, r.transient])
Dir.mktmpdir do |dir|
  run = ->(send) { HealthChecks::RadbotCheck.new(config(radbot_dir: dir, radbot_send: send)).run }
  test('dokud není zapnutý, nic nehlásí', :ok, run.call(false).level)
  test('zapnutý bez stavu nepíše', [:warning, true], [run.call(true).level, run.call(true).remediation.include?('stav.json')])
end

section 'Zapojení'
aliases = Monitoring::CommandHandlers::CHECK_ALIASES
test('příkazy check radar a check radbot', [HealthChecks::RadarCheck::NAME, HealthChecks::RadbotCheck::NAME], aliases.values_at('radar', 'radbot'))
source = File.read(File.expand_path('../lib/health/health_monitor.rb', __dir__), encoding: 'UTF-8')
test('Údržbot obě kontroly spouští', true, %w[RadarCheck RadbotCheck].all? { |c| source.include?("HealthChecks::#{c}.new(config)") })
bot = File.read(File.expand_path('../bin/radbot.rb', __dir__), encoding: 'UTF-8')
test('čte záznam varianty, která odesílá', File.basename(HealthChecks::RadbotCheck::LOG, '.jsonl'), bot[/VARIANTS = \{\s*'([^']+)'/, 1])

puts "\nPassed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
