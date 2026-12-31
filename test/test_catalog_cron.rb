#!/usr/bin/env ruby
# frozen_string_literal: true

# cron_catalog.sh: zámek, časový limit a kdy po buildu píše Radbot.
# Skutečný skript, příkazy bundle, flock a timeout nahrazují zapisovače.
# Run: ruby test/test_catalog_cron.rb

require 'fileutils'
require 'open3'
require 'tmpdir'

$failures = 0
def check(name, expected, actual)
  ok = expected == actual
  $failures += 1 unless ok
  puts "#{ok ? '✅' : '❌'} #{name}#{": expected=#{expected.inspect} actual=#{actual.inspect}" unless ok}"
end

# @param locked [Boolean] jiný běh drží zámek
# @return [Array] [návratový kód, volání příkazů, log]
def cron(*args, env: '', build: 0, bot: 0, locked: false)
  Dir.mktmpdir do |dir|
    FileUtils.cp(File.expand_path('../cron_catalog.sh', __dir__), dir)
    File.write("#{dir}/env.sh", env)
    FileUtils.mkdir_p("#{dir}/bin")
    { 'flock' => "echo flock \"$@\" >> calls\nexit #{locked ? 1 : 0}",
      'timeout' => "echo timeout $1 >> calls\nshift\nexec \"$@\"",
      'bundle' => "echo \"$@\" >> calls\ncase \"$*\" in *radbot*) exit #{bot};; esac\nexit #{build}" }.each do |name, body|
      File.write("#{dir}/bin/#{name}", "#!/bin/bash\n#{body}\n")
      File.chmod(0o755, "#{dir}/bin/#{name}")
    end
    clean = { 'PATH' => "#{dir}/bin:#{ENV.fetch('PATH')}", 'RADBOT_SEND' => nil, 'TITULKA_URL' => nil }
    _, status = Open3.capture2e(clean, 'bash', "#{dir}/cron_catalog.sh", *args)
    [status.exitstatus, File.exist?("#{dir}/calls") ? File.readlines("#{dir}/calls", chomp: true) : [], Dir["#{dir}/logs/*"].map { |f| File.read(f, encoding: 'UTF-8') }.join]
  end
end

ON = "export RADBOT_SEND=1\nexport TITULKA_URL=https://t.example/\n"
bots = ->(calls) { calls.grep(/radbot/) }

puts '--- Zámek ---'
code, calls, = cron('--radar-only')
check('Radar na zámek nečeká', [0, 'flock -n 9'], [code, calls.first])
check('build má časový limit', ['timeout 1800', 'exec ruby bin/build_catalog.rb --radar-only'], calls[1, 2])
check('build a posty počkají', ['flock -w 900 9'] * 2, [cron, cron('--posts-only')].map { |_, c| c.first })
code, calls, log = cron('--radar-only', locked: true)
check('obsazený zámek Radar v tichosti přeskočí', [0, 1, true], [code, calls.size, log.include?('přeskakuji')])
code, calls, = cron(locked: true)
check('build to ohlásí kódem', [1, 1], [code, calls.size])
code, _, log = cron('--radar-only', build: 124)
check('vypršený limit je v logu', [124, true], [code, log.include?('nedoběhl')])

puts '--- Radbot ---'
check('bez RADBOT_SEND nepíše', [], bots.(cron('--radar-only', env: "export TITULKA_URL=https://t.example\n")[1]))
[[], ['--radar-only'], ['--posts-only'], ['--no-stubs']].each do |args|
  check("píše po ostrém běhu #{args.join}", ['exec ruby bin/radbot.rb --send --cards --catalog tmp/catalog --out logs/radbot --story-url https://t.example/#zprava-'],
        bots.(cron(*args, env: ON)[1]))
end
[['--upload-test'], ['--radar-only', '--upload-test'], ['--web-only'], ['--no-upload'], ['--upload-only'], ['--no-posts'], ['--test'], ['--output=x'], ['--output', 'x']].each do |args|
  check("nepíše po #{args.join(' ')}", [], bots.(cron(*args, env: ON)[1]))
end
check('po neúspěšném buildu nepíše', [5, []], cron('--radar-only', env: ON, build: 5).then { |c, calls, _| [c, bots.(calls)] })
code, _, log = cron('--radar-only', env: ON, bot: 1)
check('jeho chyba katalog neshodí', [0, true], [code, log.include?('Radbot selhal, kód 1')])

puts($failures.zero? ? "\n✅ Vše prošlo" : "\n❌ Selhalo: #{$failures}")
exit($failures.zero? ? 0 : 1)
