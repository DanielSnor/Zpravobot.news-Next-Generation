#!/usr/bin/env ruby
# frozen_string_literal: true

# Profile sync: the YouTube page parser has to finish on a large non-ASCII page,
# follower counts must not end up in a Facebook bio, and a stuck run has to end
# after SIGTERM.
#
# Run: ruby test/test_profile_sync_robustness.rb

require 'json'
require 'rbconfig'
require 'timeout'

LIB = File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift LIB
require 'logging'
require 'syncers/youtube_profile_syncer'
require 'syncers/facebook_profile_syncer'

$passed = 0
$failed = 0

def check(name, ok)
  ok ? $passed += 1 : $failed += 1
  puts "  #{ok ? "\e[32m✓\e[0m" : "\e[31m✗\e[0m"} #{name}"
end

def parse(html)
  Syncers::YoutubeProfileSyncer.allocate.send(:extract_yt_initial_data, html)
end

puts '--- YouTube ytInitialData'
tricky = 'ž 🏎 {not a brace} "quoted" \\ end'
data = parse("<p>žluťoučký 🐎</p><script>var ytInitialData = " + JSON.generate('a' => tricky, 'b' => { 'c' => 1 }) + ';</script>')
check('braces, quotes and emoji inside strings survive', data == { 'a' => tricky, 'b' => { 'c' => 1 } })

big = "var ytInitialData = {\"a\":\"#{'č' * 300_000}\"};"
started = Time.now
result = parse(big)
check('300k non-ASCII characters are parsed within 5 seconds',
      result && result['a'].length == 300_000 && Time.now - started < 5)

header = { 'pageHeaderRenderer' => { 'content' => { 'pageHeaderViewModel' => { 'banner' => { 'imageBannerViewModel' => {
  'image' => { 'sources' => [{ 'url' => 'https://yt/s', 'width' => 1060 }, { 'url' => 'https://yt/l', 'width' => 2560 }] } } } } } } }
syncer = Syncers::YoutubeProfileSyncer.allocate
syncer.define_singleton_method(:youtube_handle) { 'x' }
page = '<script>var ytInitialData = ' + JSON.generate('header' => header) + ';</script>'
check('banner is read from the current page header', syncer.send(:parse_youtube_profile, page)[:banner_url] == 'https://yt/l')

puts '--- Facebook description'
fb = Syncers::FacebookProfileSyncer.allocate
strip = ->(text) { fb.respond_to?(:strip_fb_metrics, true) ? fb.send(:strip_fb_metrics, text) : text.sub(/\A.*?\d[\d,]*\s+likes[^.]*\.\s*/m, '') }
{
  'Kultura21.cz. 4,712 followers · 221 talking about this. 🎨 E-magazín.' => '🎨 E-magazín.',
  'Národní knihovna ČR. 13,086 followers · 27 talking about this · 864 were here. Vítejte.' => 'Vítejte.',
  'noviny.sk. 232,088 likes · 19,789 talking about this. Správy.' => 'Správy.',
  'Page. 1.2M followers · 3K talking about this. Text.' => 'Text.',
  'Malá stránka. 12 followers · 1 was here.' => '',
  'Píšeme o tom, jak získat 1000 followers. A nic víc.' => 'Píšeme o tom, jak získat 1000 followers. A nic víc.'
}.each do |input, expected|
  check("#{input[0, 45].inspect}", strip.call(input) == expected)
end

puts '--- SIGTERM ends a stuck run'
child = <<~RUBY
  $LOAD_PATH.unshift #{LIB.inspect}
  require 'utils/graceful_shutdown'
  Utils::GracefulShutdown.install(grace: 1)
  $stdout.puts 'ready'
  $stdout.flush
  loop { 1 + 1 }
RUBY
io = IO.popen([RbConfig.ruby, '-e', child], err: File::NULL)
ready = io.gets.to_s.strip == 'ready'
Process.kill('TERM', io.pid) if ready
ended = begin
  Timeout.timeout(8) { Process.wait(io.pid) }
  true
rescue Timeout::Error
  Process.kill('KILL', io.pid)
  Process.wait(io.pid)
  false
rescue Errno::ECHILD
  true
end
check('a run that never finishes is ended after the grace period', ready && ended)

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
