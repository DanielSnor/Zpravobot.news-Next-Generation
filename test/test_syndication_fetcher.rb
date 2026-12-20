#!/usr/bin/env ruby
# frozen_string_literal: true

# Syndication API is an optional source: one attempt, and a failure is only a warning
# Run: ruby test/test_syndication_fetcher.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require_relative '../lib/services/syndication_media_fetcher'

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

$calls = 0
$levels = []
Response = Struct.new(:code, :body)
HttpClient.define_singleton_method(:get) do |_url, **_opts|
  $calls += 1
  Response.new('403', '{"error":"Forbidden."}')
end
Services::SyndicationMediaFetcher.prepend(Module.new do
  def log(_message, level: :info) = $levels << level
  def sleep(_seconds) = nil
end)

result = Services::SyndicationMediaFetcher.fetch('1')

test 'failure is reported to the caller', [false, 'HTTP 403'], [result[:success], result[:error]]
test 'one request only', 1, $calls
test 'logged as a warning, not an error', [:warn], $levels - [:info]

puts
puts "Passed: #{$passed}, Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
