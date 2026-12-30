#!/usr/bin/env ruby
# frozen_string_literal: true

# Hlídání Katalogu: čerstvost dat na webu, nedostupný web, odložené hlášení
# Run: ruby test/test_catalog_check.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'socket'
require 'tmpdir'
require 'health/health_config'
require 'health/checks/catalog_check'
require 'health/alert_state_manager'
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

HOUR = 3600
$files = {}

server = TCPServer.new('127.0.0.1', 0)
Thread.new do
  loop do
    client = server.accept
    verb, path = client.gets.to_s.split
    nil until client.gets.to_s.strip.empty?
    code, modified, body = $files[path] || [404, Time.now, 'nic']
    client.write "HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\n"
    client.write "Last-Modified: #{modified.httpdate}\r\n" if modified
    client.write "Connection: close\r\n\r\n#{body unless verb == 'HEAD'}"
    client.close
  end
end
URL = "http://127.0.0.1:#{server.addr[1]}"

# @param accounts [Numeric] stáří účtů v hodinách
# @param posts [Numeric] stáří dat příspěvků v hodinách
def web(accounts: 1, posts: 1, posts_uploaded: 0)
  now = Time.now
  $files = {
    '/' => [200, now, '<html>'],
    '/data.json' => [200, now - accounts * HOUR, '[]'],
    '/posts.json' => [200, now - posts_uploaded * HOUR,
                      JSON.generate('generated_at' => (now - posts * HOUR).utc.iso8601, 'title' => 'ž' * 500)]
  }
end

def config(url = URL)
  HealthConfig.new.tap { |c| c.instance_variable_get(:@config)[:catalog_url] = url }
end

def check(url = URL)
  HealthChecks::CatalogCheck.new(config(url)).run
end

section 'Čerstvá data'
web(accounts: 0.5, posts: 5.2)
r = check
test('v pořádku', :ok, r.level)
test('v souhrnu je stáří dat', 'účty před méně než hodinou, příspěvky před 5 h', r.message)
web(accounts: 25.5, posts: 7.5)
test('těsně před další obnovou ještě v pořádku', :ok, check.level)

section 'Zastaralá data'
web(accounts: 27, posts: 2)
r = check
test('staré účty', [:warning, 'Neobnovuje se: účty před 27 h'], [r.level, r.message])
test('odkáže na log úplného buildu', true, r.remediation.include?('catalog_full_'))
web(accounts: 2, posts: 9, posts_uploaded: 0)
r = check
test('staré příspěvky se poznají i po čerstvém nahrání', [:warning, 'Neobnovuje se: příspěvky před 9 h'], [r.level, r.message])
test('odkáže na log příspěvků', true, r.remediation.include?('catalog_posts_'))

section 'Nedostupný web'
web
$files['/'] = [503, Time.now, '']
r = check
test('chyba serveru', [:critical, 'Nedostupný (stránka: HTTP 503)'], [r.level, r.message])
web
$files.delete('/data.json')
test('chybějící soubor není čerstvý, i když má 404 čas', [:critical, 'Nedostupný (data.json: HTTP 404)'], [check.level, check.message])
web
$files['/data.json'] = [200, nil, '[]']
test('bez času nahrání', 'Nedostupný (data.json: chybí čas nahrání)', check.message)
web
$files['/posts.json'] = [200, Time.now, '{}']
test('bez času vzniku', 'Nedostupný (posts.json: chybí čas vzniku)', check.message)
closed = TCPServer.new('127.0.0.1', 0).then { |s| s.addr[1].tap { s.close } }
test('neodpovídá', :critical, check("http://127.0.0.1:#{closed}").level)

section 'Hlášení'
web(accounts: 27)
Dir.mktmpdir do |dir|
  path = File.join(dir, 'stav.json')
  manager = AlertStateManager.new(path)
  results = [check]
  analysis = manager.analyze(results)
  test('hned se nic neposílá', false, analysis[:should_alert])
  manager.update_state(results, analysis)
  state = JSON.parse(File.read(path, encoding: 'UTF-8'))
  state['problems']['Katalog']['first_seen_at'] = (Time.now - 2 * HOUR - 60).iso8601
  File.write(path, JSON.generate(state))
  test('po dvou hodinách ano', true, AlertStateManager.new(path).analyze(results)[:should_alert])
end

section 'Zapojení'
test('příkaz check katalog', HealthChecks::CatalogCheck::NAME, Monitoring::CommandHandlers::CHECK_ALIASES['katalog'])
monitor_source = File.read(File.expand_path('../lib/health/health_monitor.rb', __dir__), encoding: 'UTF-8')
test('Údržbot kontrolu spouští', true, monitor_source.include?('HealthChecks::CatalogCheck.new(config)'))
yml = HealthConfig.new(File.expand_path('../config/health_monitor.yml', __dir__))
test('adresa a prahy v nastavení', ['https://katalog.zpravobot.news', 26, 8],
     [yml[:catalog_url], yml.threshold(:catalog_accounts_hours), yml.threshold(:catalog_posts_hours)])

puts "\nPassed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
