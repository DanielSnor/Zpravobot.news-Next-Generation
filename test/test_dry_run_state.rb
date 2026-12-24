#!/usr/bin/env ruby
# frozen_string_literal: true

# --dry-run nesmí nic zapsat: posty, které jen vypíše, musí při ostrém běhu vyjít
# Run: ruby test/test_dry_run_state.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'stringio'
require 'tmpdir'
unless defined?(PG)
  module PG
    class Connection
      def initialize(*); end
    end
    class Error < StandardError; end
  end
  $LOADED_FEATURES << 'pg.rb'
end
require_relative '../lib/orchestrator'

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

def quietly
  old = $stdout
  $stdout = StringIO.new
  yield
ensure
  $stdout = old
end

WRITING_NAMES = /\A(mark_|log_|add_|update_|store_|touch_|cleanup_|extend_|reset_)/
writers = State::StateManager.public_instance_methods(false).grep(WRITING_NAMES).sort
test('každá zapisující metoda StateManageru je v dry-run vypnutá', writers, State::DryRunState::WRITES.sort)

# Zapisuje si, co se po něm chtělo; čtení odpovídá jako zdroj, který už běžel
class RecordingState
  attr_reader :writes

  def initialize = @writes = []
  def connect = nil
  def disconnect = nil
  def pending_start(_id) = nil
  def get_source_state(_id) = { last_success: Time.now - 7200, last_check: Time.now - 7200 }
  def twitter_seen_any?(_id) = true
  def twitter_seen_ids(_id, ids) = Set.new(ids) & Set['1']
  def publish_failing_for(*) = nil
  State::DryRunState::WRITES.each { |name| define_method(name) { |*_args, **_o| @writes << name; nil } }
end

Item = Struct.new(:id, :published_at) do
  def is_repost = false
  def url = nil
  def external_reply? = false
end

def run_with(platform, dry_run)
  state = RecordingState.new
  runner = Orchestrator::Runner.new(config_dir: 'config', schema: 'zpravobot_test')
  runner.instance_variable_set(:@state_manager, state)
  loader = Object.new
  loader.define_singleton_method(:load_source) { |id| { id: id, platform: platform, source: { handle: 'zb' }, scheduling: {} } }
  runner.instance_variable_set(:@config_loader, loader)
  items = [Item.new('2', Time.now - 60), Item.new('1', Time.now - 9000)]
  runner.define_singleton_method(:create_adapter) do |_source|
    Object.new.tap do |adapter|
      adapter.define_singleton_method(:fetch_posts) { |since: nil| items.first(1) }
      adapter.define_singleton_method(:fetch_timeline) { |**_o, &block| items.tap { |page| block&.call(page) } }
    end
  end
  printed = []
  %i[process_post process_twitter_post].each { |m| runner.define_singleton_method(m) { |_s, post| printed << post.id; :published } }
  quietly { runner.run_source('zb', dry_run: dry_run) }
  quietly { runner.run_source('zb') } if dry_run == :then_live
  [printed, state.writes]
end

%w[twitter bluesky].each do |platform|
  printed, writes = run_with(platform, true)
  test("#{platform}: dry-run post zpracuje", ['2'], printed)
  test("#{platform}: dry-run nic nezapíše", [], writes)
  test("#{platform}: ostrý běh zapisuje", true, run_with(platform, false).last.include?(:mark_check_success))
  test("#{platform}: ostrý běh po dry-run zapisuje", true, run_with(platform, :then_live).last.include?(:mark_check_success))
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
