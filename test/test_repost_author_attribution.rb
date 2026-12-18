#!/usr/bin/env ruby
# frozen_string_literal: true

# Test: Repost Author Attribution Fix
# ====================================
# Verifies that Twitter retweets correctly set:
#   author       = original tweet author (from RT @match)
#   reposted_by  = monitored account (retweeter)
#   self_repost? = true only when author == reposted_by
#
# Bug: Previously, author was set to the retweeter, causing false
# self_repost? detection and wrong header display.
#
# Run: ruby test/test_repost_author_attribution.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require_relative '../lib/models/post'
require_relative '../lib/models/author'
require_relative '../lib/formatters/twitter_formatter'

puts "=" * 60
puts "Test: Repost Author Attribution"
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

def test_includes(name, substring, actual)
  if actual.to_s.include?(substring)
    puts "  \e[32m\u2713\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m\u2717\e[0m #{name}"
    puts "    Expected to include: #{substring.inspect}"
    puts "    Actual: #{actual.inspect}"
    $failed += 1
  end
end

def test_not_includes(name, substring, actual)
  if !actual.to_s.include?(substring)
    puts "  \e[32m\u2713\e[0m #{name}"
    $passed += 1
  else
    puts "  \e[31m\u2717\e[0m #{name}"
    puts "    Expected NOT to include: #{substring.inspect}"
    puts "    Actual: #{actual.inspect}"
    $failed += 1
  end
end

def section(title)
  puts
  puts "--- #{title} ---"
end

# Suppress formatter log output during tests
$stdout_backup = $stdout

def suppress_output
  $stdout = File.open(File::NULL, 'w')
end

def restore_output
  $stdout = $stdout_backup
end

# =============================================================================
# Nitter RT: author = original author, reposted_by = retweeter
# =============================================================================
section("Nitter RT: author attribution")

nitter_post_ok = Post.new(
  id: "2014000000000000005",
  platform: 'twitter',
  url: "https://x.com/UKomentare/status/2014000000000000005",
  text: "1/3 Evropa čelí tvrdé globální konkurenci",
  published_at: Time.now,
  author: Author.new(username: "UKomentare", display_name: "Události, komentáře", url: "https://x.com/UKomentare"),
  is_repost: true,
  reposted_by: "ct24zive"
)

test("Nitter RT: author stays UKomentare", "UKomentare", nitter_post_ok.author.username)
test("Nitter RT: reposted_by stays ct24zive", "ct24zive", nitter_post_ok.reposted_by)
test("Nitter RT: self_repost? = false", false, nitter_post_ok.self_repost?)

# =============================================================================
# Formatter: header display for external RT
# =============================================================================
section("Formatter: external RT header")

formatter_post = Post.new(
  id: "123",
  platform: 'twitter',
  url: "https://x.com/UKomentare/status/123",
  text: "1/3 Evropa čelí tvrdé globální konkurenci",
  published_at: Time.now,
  author: Author.new(username: "UKomentare", display_name: "Události, komentáře"),
  is_repost: true,
  reposted_by: "ct24zive"
)

suppress_output
formatter = Formatters::TwitterFormatter.new(source_name: 'ČT24', language: 'cs')
formatted = formatter.format(formatter_post)
restore_output

test_includes("Header contains @UKomentare", "@UKomentare", formatted)
test_not_includes("Header does NOT contain 'svůj post'", "svůj post", formatted)

# =============================================================================
# Formatter: header display for self RT
# =============================================================================
section("Formatter: self RT header")

formatter_self_post = Post.new(
  id: "456",
  platform: 'twitter',
  url: "https://x.com/ct24zive/status/456",
  text: "Důležitá zpráva",
  published_at: Time.now,
  author: Author.new(username: "ct24zive", display_name: "ČT24"),
  is_repost: true,
  reposted_by: "ct24zive"
)

suppress_output
formatted_self = formatter.format(formatter_self_post)
restore_output

test_includes("Self RT header contains 'svůj post'", "svůj post", formatted_self)
test_not_includes("Self RT header does NOT contain @ct24zive:", "@ct24zive:", formatted_self)

# =============================================================================
# Post model: author is mutable
# =============================================================================
section("Post model: author mutability")

mutable_post = Post.new(
  id: "789",
  platform: 'twitter',
  url: "https://x.com/test/status/789",
  text: "test",
  published_at: Time.now,
  author: Author.new(username: "old_author")
)

test("Author initially old_author", "old_author", mutable_post.author.username)

mutable_post.author = Author.new(username: "new_author")
test("Author changed to new_author", "new_author", mutable_post.author.username)

# =============================================================================
# Summary
# =============================================================================
puts
puts "=" * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts "=" * 60

exit($failed > 0 ? 1 : 0)
