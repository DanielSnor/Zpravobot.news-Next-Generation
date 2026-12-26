#!/usr/bin/env ruby
# frozen_string_literal: true

# Test HttpClient module (offline — no actual HTTP calls)
# Validates configuration, URL parsing, HTTP object building
# Run: ruby test/test_http_client_unit.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/utils/http_client'

puts "=" * 60
puts "HttpClient Unit Tests (Offline)"
puts "=" * 60
puts

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  \e[32m\u2713\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m\u2717\e[0m #{name}"
    puts "    Expected: #{expected.inspect}"
    puts "    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

def section(title)
  puts
  puts "--- #{title} ---"
end

# =============================================================================
# 1. Constants
# =============================================================================
section("Constants")

test("DEFAULT_UA defined", true, HttpClient::DEFAULT_UA.is_a?(String))
test("DEFAULT_UA contains Zpravobot", true, HttpClient::DEFAULT_UA.include?('Zpravobot'))
test("GOOGLEBOT_UA defined", true, HttpClient::GOOGLEBOT_UA.is_a?(String))
test("GOOGLEBOT_UA contains Googlebot", true, HttpClient::GOOGLEBOT_UA.include?('Googlebot'))

test("DEFAULT_OPEN_TIMEOUT is 10", 10, HttpClient::DEFAULT_OPEN_TIMEOUT)
test("DEFAULT_READ_TIMEOUT is 30", 30, HttpClient::DEFAULT_READ_TIMEOUT)
test("DEFAULT_MAX_RETRIES is 3", 3, HttpClient::DEFAULT_MAX_RETRIES)
test("DEFAULT_RETRY_DELAYS frozen", true, HttpClient::DEFAULT_RETRY_DELAYS.frozen?)
test("DEFAULT_RETRY_DELAYS values", [1, 2, 4], HttpClient::DEFAULT_RETRY_DELAYS)

# =============================================================================
# 2. ConnectionPool — HTTPS configuration
# =============================================================================
# Po refaktoru (R2) sahá execute na pool přes pool_for(uri); build_http už
# není veřejné API. Testy ověřují, že pool vyrobí správně nakonfigurované
# Net::HTTP instance pro různé URI a timeouty.
section("ConnectionPool: HTTPS")

HttpClient.reset_pools!  # čistý start

uri_https = URI('https://example.com/path')
pool_https = HttpClient.pool_for(uri_https)
http_https = pool_https.checkout(HttpClient::DEFAULT_OPEN_TIMEOUT,
                                  HttpClient::DEFAULT_READ_TIMEOUT,
                                  HttpClient::CHECKOUT_TIMEOUT)

test("HTTPS: returns Net::HTTP", true, http_https.is_a?(Net::HTTP))
test("HTTPS: use_ssl is true", true, http_https.use_ssl?)
test("HTTPS: host is correct", 'example.com', http_https.address)
test("HTTPS: port is 443", 443, http_https.port)
test("HTTPS: open_timeout default", 10, http_https.open_timeout)
test("HTTPS: read_timeout default", 30, http_https.read_timeout)

pool_https.checkin(http_https)

# =============================================================================
# 3. ConnectionPool — HTTP
# =============================================================================
section("ConnectionPool: HTTP")

uri_http = URI('http://localhost:8080/rss')
pool_http = HttpClient.pool_for(uri_http)
http_plain = pool_http.checkout(HttpClient::DEFAULT_OPEN_TIMEOUT,
                                 HttpClient::DEFAULT_READ_TIMEOUT,
                                 HttpClient::CHECKOUT_TIMEOUT)

test("HTTP: use_ssl is false", false, http_plain.use_ssl?)
test("HTTP: host is correct", 'localhost', http_plain.address)
test("HTTP: port is 8080", 8080, http_plain.port)

pool_http.checkin(http_plain)

# =============================================================================
# 4. ConnectionPool — Custom timeouts
# =============================================================================
section("ConnectionPool: Custom Timeouts")

http_custom = pool_https.checkout(5, 15, HttpClient::CHECKOUT_TIMEOUT)
test("Custom open_timeout", 5, http_custom.open_timeout)
test("Custom read_timeout", 15, http_custom.read_timeout)
pool_https.checkin(http_custom)

# =============================================================================
# 5. Module functions are accessible
# =============================================================================
section("Module Interface")

test("get is a method", true, HttpClient.respond_to?(:get))
test("head is a method", true, HttpClient.respond_to?(:head))
test("get_with_retry is a method", true, HttpClient.respond_to?(:get_with_retry))
test("execute is a method", true, HttpClient.respond_to?(:execute))
test("pool_for is a method", true, HttpClient.respond_to?(:pool_for))
test("ConnectionPool is a class", true, HttpClient::ConnectionPool.is_a?(Class))

HttpClient.reset_pools!  # cleanup po testech

# =============================================================================
# download() via curl for CURL_DOWNLOAD_HOSTS (Deník: Cloudflare 403 for Net::HTTP)
# =============================================================================
section("download via curl (denik.cz)")

require 'tmpdir'
require 'fileutils'
curl_dir = Dir.mktmpdir('zbnw_fake_curl')
fake_curl = File.join(curl_dir, 'curl')
args_log  = File.join(curl_dir, 'args')
# Fake curl: logs its args, writes a body to -o, prints "<code>\n<content type>".
# FAKE_CURL_MODE: ok | forbidden | too_large | fail
File.write(fake_curl, <<~SH)
  #!/bin/sh
  printf '%s\\n' "$@" > "#{args_log}"
  out=''
  while [ $# -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; fi
    shift
  done
  case "$FAKE_CURL_MODE" in
    forbidden) printf 'denied' > "$out"; printf '403\\ntext/html'; exit 0 ;;
    too_large) exit 63 ;;
    fail)      exit 6 ;;
    *)         printf 'JPEGDATA' > "$out"; printf '200\\nimage/jpeg'; exit 0 ;;
  esac
SH
File.chmod(0o755, fake_curl)

denik_img = 'https://moravskoslezsky.denik.cz/images/api/image/1366x768/3c3/a.jpeg'
uri_of = ->(u) { URI(u) }
curl_host = ->(u) { HttpClient.respond_to?(:curl_download_host?) && HttpClient.curl_download_host?(uri_of.(u)) }

test("denik.cz host goes through curl", true, curl_host.('https://www.denik.cz/x.jpg'))
test("regional denik subdomain goes through curl", true, curl_host.(denik_img))
test("lookalike host does not", false, curl_host.('https://notdenik.cz/x.jpg'))
test("other hosts do not", false, curl_host.('https://example.com/x.jpg'))

had_curl_bin = HttpClient.respond_to?(:curl_bin)
HttpClient.singleton_class.alias_method(:__orig_curl_bin, :curl_bin) if had_curl_bin
HttpClient.define_singleton_method(:curl_bin) { fake_curl }
# Net::HTTP must not be touched for denik.cz — fail loudly if it is
# Offline: names resolve to a public address unless listed here
addresses = Hash.new(['93.184.216.34'])
HttpClient.define_singleton_method(:resolve) { |host| addresses[host] }
HttpClient.singleton_class.alias_method(:__orig_streaming_get, :streaming_get)
HttpClient.define_singleton_method(:streaming_get) { |*_a, **_k| raise 'Net::HTTP used for denik.cz' }
HttpClient.singleton_class.alias_method(:__orig_get, :get)
HttpClient.define_singleton_method(:get) { |*_a, **_k| raise 'Net::HTTP used for denik.cz' }

ENV['FAKE_CURL_MODE'] = 'ok'
resp = begin
  HttpClient.download(denik_img, max_size: 1000)
rescue StandardError => e
  e
end
test("ok: returns Net::HTTPSuccess", true, resp.is_a?(Net::HTTPSuccess))
test("ok: body from curl", 'JPEGDATA', resp.respond_to?(:body) ? resp.body : nil)
test("ok: content-type from curl", 'image/jpeg', resp.respond_to?(:[]) ? resp['content-type'] : nil)
curl_args = File.exist?(args_log) ? File.read(args_log).split("\n") : []
test("ok: sends our User-Agent", HttpClient::DEFAULT_UA, curl_args.include?('-A') ? curl_args[curl_args.index('-A') + 1] : nil)
test("ok: curl connects to the checked address", 'moravskoslezsky.denik.cz:443:93.184.216.34', curl_args.include?('--resolve') ? curl_args[curl_args.index('--resolve') + 1] : nil)
test("ok: curl does not follow redirects on its own", false, curl_args.include?('--location'))
test("ok: passes max size to curl", '1000', curl_args.include?('--max-filesize') ? curl_args[curl_args.index('--max-filesize') + 1] : nil)

ENV['FAKE_CURL_MODE'] = 'forbidden'
failed_code = nil
resp = HttpClient.download(denik_img, on_failure: ->(r) { failed_code = r.code }) rescue $!
test("403: returns nil", nil, resp)
test("403: on_failure gets the code", '403', failed_code)

ENV['FAKE_CURL_MODE'] = 'too_large'
test("curl exit 63: :too_large", :too_large, (HttpClient.download(denik_img, max_size: 10) rescue $!))

ENV['FAKE_CURL_MODE'] = 'ok'
test("body over max_size: :too_large", :too_large, (HttpClient.download(denik_img, max_size: 3) rescue $!))

ENV['FAKE_CURL_MODE'] = 'fail'
test("curl failure: nil", nil, (HttpClient.download(denik_img) rescue $!))

HttpClient.singleton_class.alias_method(:streaming_get, :__orig_streaming_get)
HttpClient.singleton_class.alias_method(:get, :__orig_get)
if had_curl_bin
  HttpClient.singleton_class.alias_method(:curl_bin, :__orig_curl_bin)
else
  HttpClient.singleton_class.send(:remove_method, :curl_bin)
end
ENV.delete('FAKE_CURL_MODE')
FileUtils.rm_rf(curl_dir)

# =============================================================================
# download() only from the internet (SSRF)
# =============================================================================
section("download only from public addresses")

require 'socket'
server = TCPServer.new('127.0.0.1', 0)
requests = []
Thread.new do
  loop do
    client = server.accept
    lines = []
    while (line = client.gets) && line != "\r\n"
      lines << line.chomp
    end
    requests << lines
    client.write "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 3\r\nConnection: close\r\n\r\nPNG"
    client.close
  end
rescue IOError
  nil # closed at the end of the test
end
port = server.addr[1]
get_picture = ->(host) { HttpClient.download("http://#{host}:#{port}/a.png", max_size: 1000) }

{ 'loopback' => '127.0.0.1', 'private' => '10.0.0.5', 'metadata' => '169.254.169.254', 'IPv6 loopback' => '::1',
  'IPv4 inside IPv6' => '::ffff:127.0.0.1', 'NAT64' => '64:ff9b::7f00:1', '6to4' => '2002:7f00:1::',
  'reserved' => '240.0.0.1', 'broadcast' => '255.255.255.255', 'benchmarking' => '198.18.0.1',
  'IETF assignments' => '192.0.0.1', 'IPv6 multicast' => 'ff02::1', 'IPv6 site-local' => 'fec0::1' }.each do |name, ip|
  addresses['inner.example'] = [ip]
  test("#{name}: refused", nil, get_picture.('inner.example'))
end
addresses['mixed.example'] = ['93.184.216.34', '127.0.0.1']
test("one private address among public ones: refused", nil, get_picture.('mixed.example'))
test("nothing was asked of the local server", 0, requests.size)
test("other schemes are refused", nil, HttpClient.download('ftp://example.com/a.png'))

ENV['NITTER_INSTANCE'], nitter_before = "http://nitter.example:#{port}", ENV['NITTER_INSTANCE']
addresses['nitter.example'] = ['127.0.0.1']
resp = get_picture.('nitter.example')
test("the configured Nitter may be on a private network", 'PNG', resp&.body)
test("the request carries the name, not the address", true, requests.flatten.include?("Host: nitter.example:#{port}"))
asked = requests.size
ENV['NITTER_INSTANCE'] = "http://nitter.example:#{port + 1}"
test("another port of the Nitter host is refused", [nil, asked], [get_picture.('nitter.example'), requests.size])
ENV['NITTER_INSTANCE'] = "https://nitter.example:#{port}"
test("another scheme of the Nitter host is refused", nil, get_picture.('nitter.example'))
ENV['NITTER_INSTANCE'] = nitter_before

asked = []
HttpClient.singleton_class.alias_method(:__orig_streaming_get, :streaming_get)
HttpClient.define_singleton_method(:streaming_get) do |uri, address:, **_k|
  asked << [uri.host, address]
  Net::HTTPFound.new('1.1', '302', '').tap { |r| r['location'] = 'http://inner.example/secret' }
end
addresses['inner.example'] = ['10.0.0.5']
test("a redirect to a private address is not followed", nil, HttpClient.download('https://pic.example/a.png'))
test("only the first address was asked", [['pic.example', '93.184.216.34']], asked)
HttpClient.singleton_class.alias_method(:streaming_get, :__orig_streaming_get)
server.close

# =============================================================================
section("get_public: feeds")
# =============================================================================
answers = {
  '/feed' => ['200 OK', '<rss/>'], '/big' => ['200 OK', 'x' * 5000], '/gone' => ['404 Not Found', 'no'],
  '/moved' => ['302 Found', '', "Location: http://inner.example/secret\r\n"],
  '/packed' => ['200 OK', Zlib.gzip('x' * 5000), "Content-Encoding: gzip\r\n"]
}
feeds = TCPServer.new('127.0.0.1', 0)
feed_port = feeds.addr[1]
dropped = 0
Thread.new do
  while (client = feeds.accept)
    path = client.gets.to_s.split[1]
    nil until client.gets.to_s.strip.empty?
    if path == '/drops-once' && (dropped += 1) == 1
      client.close
      next
    end
    status, body, extra = answers[path] || answers['/feed']
    client.write("HTTP/1.1 #{status}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n#{extra}\r\n#{body}")
    client.close
  end
rescue IOError
  nil
end
# The only private address that is allowed: the test server plays the Nitter
addresses['feeds.example'] = ['127.0.0.1']
ENV['NITTER_INSTANCE'] = "http://feeds.example:#{feed_port}"
feed = lambda do |path, host: "feeds.example:#{feed_port}"|
  response = HttpClient.get_public("http://#{host}#{path}", max_size: 1000)
  [response.code, response.body]
rescue Zpravobot::NetworkError => e
  e.message[/\A(?:Not a public|Response over|Connection)/]
end
test("feed is read", ['200', '<rss/>'], feed.('/feed'))
test("feed over the limit is refused", 'Response over', feed.('/big'))
test("the limit counts what comes out of the compression", 'Response over', feed.('/packed'))
test("an error is returned with its code", '404', feed.('/gone')&.first)
test("a redirect is returned, not followed", '302', feed.('/moved')&.first)
test("a private address is refused", 'Not a public', feed.('/secret', host: 'inner.example'))
test("a connection closed by the server is tried again", [['200', '<rss/>'], 2], [feed.('/drops-once'), dropped])
ENV['NITTER_INSTANCE'] = nitter_before
feeds.close

require_relative '../lib/adapters/rss_adapter'
asked = []
HttpClient.define_singleton_method(:streaming_get) do |uri, address:, **_k|
  asked << [uri.host, address]
  Net::HTTPFound.new('1.1', '302', '').tap { |r| r['location'] = 'http://inner.example/secret' }
end
refused = begin
  Adapters::RssAdapter.new(feed_url: 'https://pic.example/rss').fetch_posts
  nil
rescue Zpravobot::NetworkError => e
  e.message
end
test("a feed redirected to a private address is refused", 'Not a public address: inner.example', refused)
test("the private address was not asked", [['pic.example', '93.184.216.34']], asked)
HttpClient.singleton_class.alias_method(:streaming_get, :__orig_streaming_get)

# =============================================================================
# Summary
# =============================================================================
puts
puts "=" * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts "=" * 60

exit($failed == 0 ? 0 : 1)
