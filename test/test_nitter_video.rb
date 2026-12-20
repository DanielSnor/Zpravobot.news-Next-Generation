#!/usr/bin/env ruby
# frozen_string_literal: true

# Videos from our Nitter: playback preferences, own video only, thread uploads
# Run: ruby test/test_nitter_video.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/processors/twitter_thread_processor'
require_relative '../lib/processors/twitter_tweet_processor'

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

Response = Struct.new(:code, :body, :message)
$headers = []
HttpClient.define_singleton_method(:get) do |_url, **opts|
  $headers << (opts[:headers] || {})
  Response.new('200', +'<html></html>', 'OK')
end

adapter = Adapters::TwitterAdapter.new(handle: 'u', nitter_instance: 'http://nitter.test')
threads = Processors::TwitterThreadProcessor.new(state_manager: nil, twitter_adapter: adapter,
                                                 publisher: nil, nitter_instance: 'http://nitter.test')

adapter.send(:fetch_html_page, 'http://nitter.test/u/status/1')
threads.send(:fetch_with_retry, 'u', '1')
test 'both page fetches ask for video playback', 2,
     $headers.count { |h| h['Cookie'].to_s.include?('mp4Playback=on') && h['Cookie'].include?('proxyVideos=') }

video = ->(n) { %(<div class="attachment video-container"><video poster="/pic/amplify_video_thumb%2F#{n}.jpg">) +
                %(<source src="https://video.twimg.com/#{n}.mp4" type="video/mp4" /></video></div>) }
quote = ->(inner) { %(<div class="quote quote-big"><div class="quote-text">cizí</div><div class="quote-media-container">#{inner}</div></div>) }
videos = ->(html) { adapter.send(:extract_media_from_html, html).select { |m| m.type == 'video' }.map(&:url) }

test 'own video is taken', ['https://video.twimg.com/own.mp4'], videos.call(video.call('own'))
test 'quoted video stands in when we have no media', ['https://video.twimg.com/cizi.mp4'],
     videos.call(quote.call(video.call('cizi')))
test 'own picture wins over a quoted video', [],
     videos.call('<a class="still-image" href="/pic/media%2Fa.jpg"></a>' + quote.call(video.call('cizi')))
test 'own video next to a quoted one', ['https://video.twimg.com/own.mp4'],
     videos.call(video.call('own') + quote.call(video.call('cizi')))
test 'own video after the quote block', ['https://video.twimg.com/own.mp4'],
     videos.call(quote.call(video.call('cizi')) + video.call('own'))

qualities = ->(*names) { '<video poster="/pic/p.jpg">' + names.map { |n| %(<source src="https://video.twimg.com/#{n}.mp4" type="video/mp4" />) }.join + '</video>' }
parsed = ->(html) { adapter.send(:extract_media_from_html, html).select { |m| m.type == 'video' }.map { |m| [m.url[/\w+(?=\.mp4)/], m.url_variants.map { |u| u[/\w+(?=\.mp4)/] }] } }
test 'qualities of one video are one medium, best first', [['hi', %w[hi mid lo]]], parsed.call(qualities.call('hi', 'mid', 'lo'))
test 'two videos keep their own qualities', [['a1', %w[a1 a2]], ['b1', %w[b1 b2]]],
     parsed.call(qualities.call('a1', 'a2') + qualities.call('b1', 'b2'))

processor = Processors::TwitterTweetProcessor.allocate
enriched = Struct.new(:media, :text, :raw).new(adapter.send(:extract_media_from_html, qualities.call('hi', 'lo')), 'text', {})
processor.send(:enrich_video_from_syndication, enriched, '1', { id: 's' })
test 'enrichment keeps the qualities', 2, enriched.media.find { |m| m.type == 'video' }.url_variants.size

class ThreadPublisher
  attr_reader :options, :items
  def initialize(video_fits) = @video_fits = video_fits
  def upload_media_parallel(items, **options)
    @options = options
    @items = items
    @video_fits ? items.map { |i| "id:#{File.basename(i[:url])}" } : []
  end
  def upload_media_from_url(_url, description: nil) = 'id:frame'
end

media = [Media.new(type: 'image', url: 'https://pbs.twimg.com/a.jpg', alt_text: ''),
         Media.new(type: 'video', url: 'https://video.twimg.com/a.mp4', alt_text: ''),
         Media.new(type: 'video_thumbnail', url: 'https://pbs.twimg.com/t.jpg', alt_text: '')]
upload = lambda do |publisher|
  Processors::TwitterThreadProcessor.new(state_manager: nil, twitter_adapter: adapter, publisher: publisher,
                                         nitter_instance: 'http://nitter.test', max_video_size: 123)
                                    .send(:upload_media, media)
end

fits = ThreadPublisher.new(true)
test 'thread: video only, without the image', ['id:a.mp4'], upload.call(fits)
test 'thread: source size limit is passed on', { max_size: 123 }, fits.options
with_variants = ThreadPublisher.new(true)
upload_variants = [Media.new(type: 'video', url: 'https://video.twimg.com/hi.mp4', alt_text: '', url_variants: ['https://video.twimg.com/lo.mp4'])]
Processors::TwitterThreadProcessor.new(state_manager: nil, twitter_adapter: adapter, publisher: with_variants,
                                       nitter_instance: 'http://nitter.test').send(:upload_media, upload_variants)
test 'thread: smaller qualities are passed to the publisher', ['https://video.twimg.com/lo.mp4'], with_variants.items.first[:url_variants]
test 'thread: too large → preview frame', ['id:frame'], upload.call(ThreadPublisher.new(false))

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
