#!/usr/bin/env ruby
# frozen_string_literal: true

# scripts/sync_prod_to_local.sh: srovnání lokálních zdrojů a účtů podle produkce
# Offline: místo rsync ze serveru se kopíruje složka „server“
# Run: ruby test/test_sync_prod_to_local.rb

require 'tmpdir'
require 'fileutils'
require 'open3'

SCRIPT = File.expand_path('../scripts/sync_prod_to_local.sh', __dir__)

$passed = 0
$failed = 0

def check(name, expected, actual)
  if expected == actual
    $passed += 1
    puts "  \e[32m✓\e[0m #{name}"
  else
    $failed += 1
    puts "  \e[31m✗\e[0m #{name}\n    čekáno: #{expected.inspect}\n    je:     #{actual.inspect}"
  end
end

class Copy
  attr_reader :output, :ok

  def initialize(dir)
    @dir = dir
    write('mac/env.sh', "export ZBNW_REMOTE=x ZBNW_REMOTE_PORT=1 ZBNW_TEST_DIR='#{dir}/server/zbnw-ng-test'\nmkdir /neexistuje/x\n")
    FileUtils.mkdir_p(File.join(dir, 'mac/scripts'))
    FileUtils.cp(SCRIPT, File.join(dir, 'mac/scripts'))
    # Poslední dva parametry jsou "x:/cesta/" a cíl
    write('bin/rsync', "#!/bin/bash\nfrom=\"${@: -2:1}\"; [ -n \"$RSYNC_FAILS\" ] && exit 12\ncp -R \"${from#*:}\". \"${@: -1}\"\n")
    FileUtils.chmod(0o755, File.join(dir, 'bin/rsync'))
  end

  def write(path, text)
    path = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def mac(path) = write("mac/config/#{path}", yield)
  def prod(path) = write("server/zbnw-ng/config/#{path}", yield)
  def read(path) = (File.read(File.join(@dir, 'mac/config', path)) if File.exist?(File.join(@dir, 'mac/config', path)))
  def backups = Dir[File.join(@dir, 'mac/tmp/backup_config/*.tgz')]
  def mode(path) = format('%o', File.stat(path).mode & 0o777)
  def accounts_mode = mode(File.join(@dir, 'mac/config/mastodon_accounts.yml'))

  def run(*args, env: {})
    env = { 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH')}", 'ZBNW_PROD_DIR' => nil }.merge(env)
    @output, status = Open3.capture2e(env, 'bash', File.join(@dir, 'mac/scripts/sync_prod_to_local.sh'), *args)
    @ok = status.success?
    self
  end
end

def copy
  Dir.mktmpdir do |dir|
    c = Copy.new(dir)
    c.mac('mastodon_accounts.yml') { "a:\n  token: stary\n" }
    c.prod('mastodon_accounts.yml') { "a:\n  token: novy\n" }
    %w[stejny zmeneny].each { |n| c.prod("sources/#{n}.yml") { "id: #{n}\n" } }
    c.prod('sources/pribyl.yml') { "id: pribyl\n" }
    c.prod('sources/retired/vyrazeny.yml') { "enabled: false\n" }
    c.mac('sources/stejny.yml') { "id: stejny\n" }
    c.mac('sources/zmeneny.yml') { "id: stara verze\n" }
    c.mac('sources/vyrazeny.yml') { "enabled: true\n" }
    c.mac('sources/rozpracovany.yml') { "id: rozpracovany\n" }
    yield c
  end
end

puts "\nSrovnání"
copy do |c|
  c.run
  check('proběhne', true, c.ok)
  check('nový zdroj přibude', "id: pribyl\n", c.read('sources/pribyl.yml'))
  check('starší verze se přepíše', "id: zmeneny\n", c.read('sources/zmeneny.yml'))
  check('vyřazený zmizí z aktivních', [nil, "enabled: false\n"], [c.read('sources/vyrazeny.yml'), c.read('sources/retired/vyrazeny.yml')])
  check('zdroj, který produkce nezná, zůstane', "id: rozpracovany\n", c.read('sources/rozpracovany.yml'))
  check('a skript na něj upozorní', true, c.output.include?("nechávám (1):\n  rozpracovany.yml"))
  check('účty z produkce', "a:\n  token: novy\n", c.read('mastodon_accounts.yml'))
  check('token se nevypíše', false, c.output.match?(/novy|stary/))
  check('účty i zálohu čte jen vlastník', %w[600 600], [c.accounts_mode, c.mode(c.backups.first)])
  old = Open3.capture2('tar', 'xzOf', c.backups.first, 'config/sources/zmeneny.yml', 'config/mastodon_accounts.yml').first
  check('v záloze je předchozí stav', "id: stara verze\na:\n  token: stary\n", old)
  c.run
  check('podruhé není co měnit', [true, true, 1], [c.ok, c.output.include?('není co měnit'), c.backups.size])
end

puts "\nNic se nezmění"
unchanged = ->(c) { [c.read('sources/zmeneny.yml'), c.read('sources/vyrazeny.yml'), c.read('mastodon_accounts.yml'), c.backups.size] }
before = ["id: stara verze\n", "enabled: true\n", "a:\n  token: stary\n", 0]
copy do |c|
  c.run('--dry-run')
  check('--dry-run', [true, before], [c.ok, unchanged.(c)])
  check('--dry-run vypíše, co by udělal', true, %w[pribyl.yml zmeneny.yml vyrazeny.yml].all? { |n| c.output.include?(n) })
  check('překlep v parametru', [false, before], [c.run('--dryrun').ok, unchanged.(c)])
  check('spojení selže', [false, before], [c.run(env: { 'RSYNC_FAILS' => '1' }).ok, unchanged.(c)])
end
copy do |c|
  c.prod('mastodon_accounts.yml') { "# jen komentář\n" }
  check('prázdné účty z produkce', [false, before], [c.run.ok, unchanged.(c)])
end
copy do |c|
  10.times { |i| c.mac("sources/dalsi#{i}.yml") { "id: #{i}\n" } }
  check('z produkce přišla jen část zdrojů', [false, before], [c.run.ok, unchanged.(c)])
end

puts "\nZálohy"
copy do |c|
  7.times { |i| c.write("mac/tmp/backup_config/config_2026010#{i + 1}_000000.tgz", '') }
  c.run
  check('zůstane pět nejnovějších', [5, false], [c.backups.size, c.backups.any? { |b| b.include?('20260103') }])
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
