#!/usr/bin/env ruby
# frozen_string_literal: true

# The weekly Stats post is switched off (9 Dec 2026), but cron_stats.sh keeps
# running: it saves the account_stats_snapshot the catalog reads followers,
# posts_week and the weekly deltas from. Without the snapshot the catalog
# numbers would freeze.
# Run: ruby test/test_stats_cron.rb

puts '=' * 60
puts 'Stats cron wrapper Tests'
puts '=' * 60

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

root = File.expand_path('..', __dir__)
commands = File.readlines(File.join(root, 'cron_stats.sh'), encoding: 'UTF-8')
               .map(&:strip).reject { |l| l.empty? || l.start_with?('#') }
stats_line = commands.find { |l| l.include?('bin/zpravobot_stats.rb') }.to_s

test('cron_stats.sh still runs zpravobot_stats.rb', true, !stats_line.empty?)
test('it saves the snapshot only', true, stats_line.include?('--snapshot-only'))
test('it does not publish', false, stats_line.include?('--publish'))
test('it does not post to Bluesky', false, stats_line.include?('--bluesky'))

# --snapshot-only must stop before anything is posted.
script = File.read(File.join(root, 'bin/zpravobot_stats.rb'), encoding: 'UTF-8')
exit_at = script.index("log \"Snapshot saved. --snapshot-only, exiting.\"")
publish_at = script.index('Step 7')
test('--snapshot-only exits before the posting steps', true,
     !exit_at.nil? && !publish_at.nil? && exit_at < publish_at)

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
