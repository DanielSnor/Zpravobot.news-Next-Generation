#!/usr/bin/env ruby
# frozen_string_literal: true

# Záloha a sync nesmějí hlásit úspěch po chybě; pracuje jen v dočasných složkách
# Run: ruby test/test_deploy_scripts.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'stringio'
require 'tmpdir'
require 'open3'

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

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

BACKUP = File.expand_path('../scripts/backup_prod.sh', __dir__)
SYNC = File.expand_path('../scripts/sync_test_to_prod.sh', __dir__)

# Bez těchto proměnných by skripty pracovaly s opravdovou produkcí
{ BACKUP => %w[BACKUP_PROD_DIR BACKUP_TARGET_DIR], SYNC => %w[SYNC_TEST_DIR SYNC_PROD_DIR] }.each do |script, variables|
  next if variables.all? { |v| File.read(script, encoding: 'UTF-8').include?("${#{v}:-") }

  puts "FAIL: #{File.basename(script)} ignores #{variables.join('/')}, not running it"
  exit 1
end

Dir.mktmpdir do |dir|
  prod = File.join(dir, 'prod')
  archive = File.join(dir, 'archive')
  %w[bin lib scripts config/platforms db docs test assets].each do |d|
    FileUtils.mkdir_p(File.join(prod, d))
    File.write(File.join(prod, d, 'x.txt'), d)
  end
  %w[global test_catalog broadcast health_monitor].each { |f| File.write(File.join(prod, 'config', "#{f}.yml"), 'a: 1') }
  %w[cron.sh env.sh Gemfile].each { |f| File.write(File.join(prod, f), '#') }
  FileUtils.mkdir_p(archive)
  old = (1..12).map { |i| File.join(archive, format('prod_backup_202601%02d-000000.tar.gz', i)).tap { |f| File.write(f, 'old') } }
  backup = -> { Open3.capture2e({ 'BACKUP_PROD_DIR' => prod, 'BACKUP_TARGET_DIR' => archive }, 'bash', BACKUP) }

  FileUtils.mv(File.join(prod, 'lib'), File.join(dir, 'lib_away'))
  out, status = backup.call
  test('neúplná záloha: chybový kód', false, status.success?)
  test('neúplná záloha: nehlásí úspěch', false, out.include?('Záloha vytvořena'))
  test('neúplná záloha: starší zálohy zůstaly, vadná ne', old.sort, Dir.glob("#{archive}/*").sort)

  FileUtils.mv(File.join(dir, 'lib_away'), File.join(prod, 'lib'))
  out, status = backup.call
  test('úplná záloha projde', [true, true], [status.success?, out.include?('Záloha vytvořena')])
  names = `tar -tzf #{Dir.glob("#{archive}/*").max_by { |f| File.size(f) }}`.split("\n")
  test('v záloze je Gemfile a dohled, hesla ne', [true, true, false],
       ['Gemfile', 'config/health_monitor.yml', 'env.sh'].map { |f| names.include?(f) })
  test('a teprve pak se maže na 10', 10, Dir.glob("#{archive}/*").size)
end

if %w[flock rsync].all? { |tool| system('which', tool, out: File::NULL, err: File::NULL) }
  Dir.mktmpdir do |dir|
    from = File.join(dir, 'from')
    to = File.join(dir, 'to')
    %w[bin lib docs test scripts config/platforms db].each { |d| FileUtils.mkdir_p(File.join(from, d)) }
    %w[bin config/platforms tmp].each { |d| FileUtils.mkdir_p(File.join(to, d)) }
    File.write(File.join(from, 'lib/new.rb'), '# new')
    sync = -> { Open3.capture2e({ 'SYNC_TEST_DIR' => from, 'SYNC_PROD_DIR' => to, 'SYNC_LOCK_WAIT' => '1' }, 'bash', SYNC) }

    File.write(File.join(to, 'lib'), 'soubor místo složky, rsync selže')
    out, status = sync.call
    test('selhání rsync: chybový kód', false, status.success?)
    test('selhání rsync: žádné „dokončena“', false, out.include?('dokončena'))
    test('selhání rsync: řekne, že prod může být směs', true, out.include?('SELHALA'))

    FileUtils.rm(File.join(to, 'lib'))
    out, status = sync.call
    test('sync projde', [true, true, false], [status.success?, out.include?('dokončena'), out.include?('SELHALA')])
    out, status = sync.call
    test('sync beze změn projde také', [true, true], [status.success?, out.include?('dokončena')])
  end
else
  puts '  (sync: flock nebo rsync tu není, přeskočeno)'
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
