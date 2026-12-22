#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Test Suite: MastodonPublisher — přeskočení příliš velké varianty videa
# ============================================================
#
# Přeskočení varianty nad limit je běžný výběr varianty (a když nevyhoví ani
# nejmenší, PostProcessor nahradí video náhledem s odkazem). Nesmí se proto
# logovat jako warning, jinak Údržbot hlásí opakující se warningy.
# Žádná síť: `HttpClient.download` je stubované.
#
# Usage:
#   ruby test/test_media_skip_log_level.rb
#
# ============================================================

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'publishers/mastodon_publisher'

$passed = 0
$failed = 0

def test(name)
  if yield
    $passed += 1
    puts "  ✔ #{name}"
  else
    $failed += 1
    puts "  ✘ #{name}"
  end
rescue StandardError => e
  $failed += 1
  puts "  ✘ #{name} — #{e.class}: #{e.message}"
end

# Zachytává log a nahrávání; síť ani Mastodon se nepoužijí.
class CapturingPublisher < Publishers::MastodonPublisher
  attr_reader :entries, :uploaded

  def initialize
    @instance_url = 'https://example.com'
    @access_token = 'token'
    @entries = []
    @uploaded = []
  end

  def log(message, level: :info)
    @entries << [level, message]
  end

  def upload_media(data, filename:, **_opts)
    @uploaded << filename
    'media-1'
  end

  def skip_entries
    @entries.select { |_l, m| m.include?('Skipping media over') }
  end
end

BIG = %w[
  https://video.twimg.com/v/720x1280/a.mp4
  https://video.twimg.com/v/480x852/b.mp4
  https://video.twimg.com/v/320x568/c.mp4
].freeze

class FakeOk < Net::HTTPSuccess
  def initialize(body)
    super('1.1', '200', 'OK')
    @fake_body = body
  end

  def body = @fake_body

  def [](key) = key.downcase == 'content-type' ? 'video/mp4' : nil
end

# Mapuje URL → :too_large nebo tělo videa.
def stub_download(map)
  HttpClient.singleton_class.send(:alias_method, :__orig_download, :download)
  HttpClient.define_singleton_method(:download) do |url, **_opts|
    v = map[url]
    v.is_a?(String) ? FakeOk.new(v) : v
  end
  yield
ensure
  HttpClient.singleton_class.send(:alias_method, :download, :__orig_download)
  HttpClient.singleton_class.send(:remove_method, :__orig_download)
end

MP4 = "\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom".b

puts '--- menší varianta projde po přeskočení větších ---'
pub = CapturingPublisher.new
result = nil
stub_download(BIG[0] => :too_large, BIG[1] => :too_large, BIG[2] => MP4) do
  result = pub.upload_media_from_url(BIG[0], url_variants: BIG[1..], max_size: 2_621_440)
end
test('video se nahraje z poslední varianty') { result == 'media-1' && pub.uploaded == ['c.mp4'] }
test('přeskočení jsou dvě') { pub.skip_entries.size == 2 }
test('přeskočení nejsou warning') { pub.skip_entries.none? { |l, _| l == :warn } }
test('přeskočení jsou info') { pub.skip_entries.all? { |l, _| l == :info } }

puts
puts '--- nevyhoví žádná varianta (PostProcessor nahradí video náhledem) ---'
pub = CapturingPublisher.new
result = nil
stub_download(BIG[0] => :too_large, BIG[1] => :too_large, BIG[2] => :too_large) do
  result = pub.upload_media_from_url(BIG[0], url_variants: BIG[1..], max_size: 2_621_440)
end
test('vrací nil') { result.nil? }
test('tři přeskočení') { pub.skip_entries.size == 3 }
test('ani poslední přeskočení není warning') { pub.skip_entries.none? { |l, _| l == :warn } }

puts
puts '--- text hlášky zůstal (limit v MB) ---'
test('hláška nese limit a URL') { pub.skip_entries.first[1] == "Skipping media over 2MB: #{BIG[0]}" }

puts
puts "Passed: #{$passed}"
puts "Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
