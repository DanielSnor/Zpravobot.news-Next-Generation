#!/usr/bin/env ruby
# frozen_string_literal: true

# Test: Twitter Poll Extraction from Nitter HTML
# Run: ruby test/test_poll_extraction.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require_relative '../lib/adapters/twitter_adapter'
require_relative '../lib/models/post'
require_relative '../lib/formatters/universal_formatter'

$passed = 0
$failed = 0

def test(name, expected, actual)
  if expected == actual
    puts "  ✅ #{name}"
    $passed += 1
  else
    puts "  ❌ #{name}"
    puts "    Expected: #{expected.inspect}"
    puts "    Actual:   #{actual.inspect}"
    $failed += 1
  end
end

def section(title)
  puts "\n--- #{title} ---"
end

# =============================================================================
section("Nitter: extract_poll_from_html")
# =============================================================================

adapter = Adapters::TwitterAdapter.new(
  handle: 'testuser',
  nitter_instance: 'http://xn.zpravobot.news:8080'
)

# Standard poll with 4 choices and a leader
poll_html = <<~HTML
  <div class="poll">
    <div class="poll-meter">
      <span class="poll-choice-bar" style="width: 20%; "></span>
      <span class="poll-choice-value">20%</span>
      <span class="poll-choice-option">India 🇮🇳</span>
    </div>
    <div class="poll-meter">
      <span class="poll-choice-bar" style="width: 27%; "></span>
      <span class="poll-choice-value">27%</span>
      <span class="poll-choice-option">China 🇨🇳</span>
    </div>
    <div class="poll-meter leader">
      <span class="poll-choice-bar" style="width: 28%; "></span>
      <span class="poll-choice-value">28%</span>
      <span class="poll-choice-option">European Union 🇪🇺</span>
    </div>
    <div class="poll-meter">
      <span class="poll-choice-bar" style="width: 26%; "></span>
      <span class="poll-choice-value">26%</span>
      <span class="poll-choice-option">USA 🇺🇸</span>
    </div>
    <span class="poll-info">1,782 votes • 22 hours</span>
  </div>
HTML

poll = adapter.send(:extract_poll_from_html, poll_html)

test("poll is not nil", true, !poll.nil?)
test("4 choices extracted", 4, poll[:choices].length)
test("first choice option", "India 🇮🇳", poll[:choices][0][:option])
test("first choice value", "20%", poll[:choices][0][:value])
test("first choice not leader", false, poll[:choices][0][:leader])
test("third choice is leader", true, poll[:choices][2][:leader])
test("leader option", "European Union 🇪🇺", poll[:choices][2][:option])
test("votes extracted", "1,782 votes", poll[:votes])

# 2-choice poll
poll_2_html = <<~HTML
  <div class="poll">
    <div class="poll-meter leader">
      <span class="poll-choice-bar" style="width: 65%; "></span>
      <span class="poll-choice-value">65%</span>
      <span class="poll-choice-option">Yes</span>
    </div>
    <div class="poll-meter">
      <span class="poll-choice-bar" style="width: 35%; "></span>
      <span class="poll-choice-value">35%</span>
      <span class="poll-choice-option">No</span>
    </div>
    <span class="poll-info">500 votes • Final results</span>
  </div>
HTML

poll_2 = adapter.send(:extract_poll_from_html, poll_2_html)

test("2-choice poll: 2 choices", 2, poll_2[:choices].length)
test("2-choice poll: first is leader", true, poll_2[:choices][0][:leader])
test("2-choice poll: votes", "500 votes", poll_2[:votes])

# No poll / edge cases
test("no poll returns nil", nil, adapter.send(:extract_poll_from_html, '<div class="tweet-content">Just text</div>'))
test("empty string returns nil", nil, adapter.send(:extract_poll_from_html, ''))
test("nil returns nil", nil, adapter.send(:extract_poll_from_html, nil))

# =============================================================================
section("Post#has_poll?")
# =============================================================================

post_with_poll = Post.new(
  platform: 'twitter', id: '1', url: 'x', text: 'Question?',
  published_at: Time.now, author: Author.new(username: 'test'),
  poll_data: { choices: [{ option: 'A', value: '50%', leader: true }], votes: '100 votes' }
)
test("has_poll? true with poll_data", true, post_with_poll.has_poll?)

post_no_poll = Post.new(
  platform: 'twitter', id: '2', url: 'x', text: 'Normal tweet',
  published_at: Time.now, author: Author.new(username: 'test')
)
test("has_poll? false without poll_data", false, post_no_poll.has_poll?)

# =============================================================================
section("format_poll (UniversalFormatter)")
# =============================================================================

fmt = Formatters::UniversalFormatter.new(platform: :twitter)

poll_data_full = {
  choices: [
    { option: "India 🇮🇳", value: "20%", leader: false },
    { option: "China 🇨🇳", value: "27%", leader: false },
    { option: "European Union 🇪🇺", value: "28%", leader: true },
    { option: "USA 🇺🇸", value: "26%", leader: false }
  ],
  votes: "1,782 votes"
}

formatted = fmt.send(:format_poll, poll_data_full)

test("formatted starts with double newline", true, formatted.start_with?("\n\n"))
test("formatted contains 📊", true, formatted.include?("📊"))
test("formatted contains ✅ for leader", true, formatted.include?("European Union 🇪🇺 — 28% ✅"))
test("formatted contains 🗳️", true, formatted.include?("🗳️ 1,782 votes"))
test("non-leader has no ✅", false, formatted.include?("India 🇮🇳 — 20% ✅"))

# nil poll_data
test("format_poll nil returns empty", '', fmt.send(:format_poll, nil))

# Empty choices
test("format_poll empty choices returns empty", '', fmt.send(:format_poll, { choices: [] }))

# =============================================================================
section("format (full post output with poll URL)")
# =============================================================================

post_full = Post.new(
  platform: 'twitter',
  id: '1909505876543',
  url: 'https://x.com/someuser/status/1909505876543',
  text: 'Who would you want to be in charge of world order?',
  published_at: Time.now,
  author: Author.new(username: 'someuser'),
  poll_data: {
    choices: [
      { option: 'India 🇮🇳',          value: '20%', leader: false },
      { option: 'China 🇨🇳',          value: '27%', leader: false },
      { option: 'European Union 🇪🇺', value: '28%', leader: true  },
      { option: 'USA 🇺🇸',            value: '26%', leader: false }
    ],
    votes: '2,474 votes'
  }
)

full_output = fmt.format(post_full)

test("full output contains question text", true, full_output.include?('Who would you want'))
test("full output contains poll block", true, full_output.include?('📊'))
test("full output contains post URL (rewritten to x.com)", true, full_output.include?('x.com/someuser/status/1909505876543'))
test("full output does NOT contain dead nitter.net URL", false, full_output.include?('nitter.net'))
test("full output does NOT contain dead xcancel.com URL", false, full_output.include?('xcancel.com'))

# Normal tweet without poll should NOT get URL appended (Twitter Tier 1/2 behavior unchanged)
post_no_poll_twitter = Post.new(
  platform: 'twitter',
  id: '999',
  url: 'https://x.com/someuser/status/999',
  text: 'Just a regular tweet.',
  published_at: Time.now,
  author: Author.new(username: 'someuser')
)

no_poll_output = fmt.format(post_no_poll_twitter)
test("regular tweet without poll: no URL added", false, no_poll_output.include?('x.com/someuser'))

# =============================================================================
puts
puts "=" * 60
puts "Results: #{$passed} passed, #{$failed} failed"
puts "=" * 60

exit($failed > 0 ? 1 : 0)
