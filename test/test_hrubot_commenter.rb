#!/usr/bin/env ruby
# frozen_string_literal: true

# Hrubot commenter on Claude Sonnet 5.5:
#   - model is claude-sonnet-5-5
#   - no temperature (Sonnet 5.5 rejects non-default sampling with a 400)
#   - thinking off via "between_tools" ("disabled" is a 400 on Sonnet 5.5);
#     otherwise thinking would eat into the 200-token cap
#   - the comment is read from the first "text" block, not content[0]
#   - a refusal or an API error gives nil, so the post goes out without a comment
# Offline: HttpClient.post_json is stubbed, nothing reaches the network.
# Run: ruby test/test_hrubot_commenter.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'json'
require 'stringio'
require_relative '../lib/trending/hrubot_commenter'

puts '=' * 60
puts 'Hrubot commenter Tests'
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

def section(title)
  puts
  puts "--- #{title} ---"
end

FakeResponse = Struct.new(:code, :body)

# Replaces HttpClient.post_json for one block; returns what was sent.
def with_api(code, payload)
  sent = {}
  original = HttpClient.method(:post_json)
  HttpClient.define_singleton_method(:post_json) do |url, body = nil, **opts|
    sent[:url] = url
    sent[:body] = body
    sent[:headers] = opts[:headers]
    FakeResponse.new(code.to_s, payload.is_a?(String) ? payload : JSON.generate(payload))
  end
  yield
  sent
ensure
  HttpClient.define_singleton_method(:post_json, original)
end

TREND = {
  'content' => '<p>Vláda schválila další zákon o zákonech.</p>',
  'account' => { 'display_name' => 'Někdo', 'acct' => 'nekdo@example.cz' },
  'media_attachments' => []
}.freeze

commenter = Trending::HrubotCommenter.new(api_key: 'test-key')

# =============================================================================
section('Request')
# =============================================================================

comment = nil
sent = with_api(200, { 'content' => [{ 'type' => 'text', 'text' => 'byrokracie v přímém přenosu.' }],
                       'stop_reason' => 'end_turn' }) do
  comment = commenter.comment_for(TREND)
end
body = sent[:body] || {}

test('model is claude-sonnet-5-5', 'claude-sonnet-5-5', body[:model])
test('thinking is off via between_tools', { type: 'between_tools' }, body[:thinking])
test('no temperature in the request', false, body.key?(:temperature))
test('max_tokens stays at the commenter cap', Trending::HrubotCommenter::MAX_TOKENS, body[:max_tokens])
test('plain answer is cleaned up', 'byrokracie v přímém přenosu', comment)

# =============================================================================
section('Response shapes')
# =============================================================================

comment = nil
with_api(200, { 'content' => [{ 'type' => 'thinking', 'thinking' => '' },
                              { 'type' => 'text', 'text' => 'Kolektivní amnézie národa.' }],
                'stop_reason' => 'end_turn' }) do
  comment = commenter.comment_for(TREND)
end
test('text block after a thinking block is used', 'kolektivní amnézie národa', comment)

comment = :unset
with_api(200, { 'content' => [], 'stop_reason' => 'refusal' }) do
  comment = commenter.comment_for(TREND)
end
test('refusal gives nil, not an exception', nil, comment)

comment = :unset
$stderr = StringIO.new
begin
  with_api(400, { 'type' => 'error', 'error' => { 'type' => 'invalid_request_error' } }) do
    comment = commenter.comment_for(TREND)
  end
ensure
  $stderr = STDERR
end
test('API error gives nil', nil, comment)

test('no API key → disabled, nil', nil, Trending::HrubotCommenter.new(api_key: '').comment_for(TREND))

puts
puts '=' * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts '=' * 60
exit($failed.zero? ? 0 : 1)
