#!/usr/bin/env ruby
# frozen_string_literal: true

# Runner testů musí selhání poznat a zaseknutý test ukončit
# Run: ruby test/test_test_runner.rb

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'fileutils'
require 'stringio'
require 'tmpdir'
require_relative '../lib/test_runner/output_parser'
require_relative '../lib/test_runner/report_generator'
require_relative '../lib/test_runner/runner'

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

parse = ->(out, err, code) { TestRunner::OutputParser.new.parse(out, err, code)[:status] }

test('prošlý test', :pass, parse.call('3 passed, 0 failed', '', 0))
test('proces zabitý signálem', :error, parse.call("✅ jedna\n", '', nil))
test('pád po prvním úspěchu', :fail, parse.call("✅ jedna\n", "x.rb:3: boom (RuntimeError)\n", 1))
test('neúspěchy a zmínka o LoadError', :fail, parse.call("✓ LoadError se zachytí\n3 passed, 2 failed", '', 1))
test('rozbitý require', :error, parse.call('', "x.rb:1:in 'require_relative': cannot load such file -- /lib/x (LoadError)\n", 1))
test('test se sám přeskočil', :skip, parse.call("⚠️ Cannot load state_manager: cannot load such file -- pg\n   Skipping test_x.rb", '', 0))
test('úspěšný test, který LoadError jen zmiňuje', :pass, parse.call("✓ LoadError se zachytí\n1 passed, 0 failed", '', 0))
test('neúspěch při kódu 0', :fail, parse.call('1 passed, 1 failed', '', 0))

Dir.mktmpdir do |dir|
  File.write(File.join(dir, 'catalog.yml'), "tests: {}\n")
  marker = File.join(dir, 'still_alive')
  File.write(File.join(dir, 'hang.rb'), <<~RUBY)
    puts '✅ začátek'
    $stdout.flush
    spawn('sh', '-c', "sleep 7; touch '#{marker}'")
    sleep 60
  RUBY
  runner = TestRunner::Runner.new(catalog_path: File.join(dir, 'catalog.yml'), project_root: dir)
  start = Time.now
  result = runner.send(:execute_test, 'hang', { 'file' => 'hang.rb', 'timeout' => 3 }) # na zatíženém serveru startuje Ruby déle než vteřinu
  test('zaseknutý test skončí jako timeout', :timeout, result.status)
  test('a hned po limitu', true, Time.now - start < 7)
  test('dosavadní výstup zůstane', true, result.stdout.dup.force_encoding('UTF-8').include?('začátek'))
  sleep 7
  test('skončí i to, co test spustil', false, File.exist?(marker))
end

# test_state_manager zapisuje do databáze, smí jen do testovacího schématu
Dir.mktmpdir do |dir|
  File.write(File.join(dir, 'pg.rb'), <<~RUBY)
    module PG
      class Error < StandardError; end
      class Connection; end
      def self.connect(*, **) = raise(Error, 'no database in this test')
    end
  RUBY
  env = { 'CLOUDRON_POSTGRESQL_URL' => nil, 'ZPRAVOBOT_SCHEMA' => 'zpravobot' }
  out, = Open3.capture2e(env, 'ruby', '-I', dir, File.join(__dir__, 'test_state_manager.rb'))
  test('test_state_manager se drží testovacího schématu', true, out.dup.force_encoding('UTF-8').include?('schema: zpravobot_test'))
end

puts "\nResults: #{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
