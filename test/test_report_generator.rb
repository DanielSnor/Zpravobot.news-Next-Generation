#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Test Suite: TestRunner::ReportGenerator — výstup bez UTF-8 locale
# ============================================================
#
# Bez UTF-8 locale přijde výstup podprocesu označený jako US-ASCII,
# i když jsou bajty UTF-8. Report musí i tak vzniknout.
#
# Usage:
#   ruby test/test_report_generator.rb
#
# ============================================================

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'tmpdir'
require 'test_runner/report_generator'
require 'test_runner/runner'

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

def ascii(text) = text.b.force_encoding('US-ASCII')

result = TestRunner::TestResult.new(
  name: 'fake', file: 'test/fake.rb', category: :unit, status: :fail, exit_code: 1,
  stdout: ascii("  ✘ výstup\n"), stderr: ascii("chyba: žluťoučký \xFF\n"), duration: 0.1,
  parsed_pass: 0, parsed_fail: 1, detail: ascii('selhalo ✘')
)

report = nil
Dir.mktmpdir('report') do |dir|
  test('report vznikne') do
    path = TestRunner::ReportGenerator.new([result], Time.now, {}).write(dir)
    report = File.read(path, encoding: 'UTF-8')
    true
  end
end

test('report je platné UTF-8') { report.valid_encoding? }
test('stderr zůstane čitelný') { report.include?('chyba: žluťoučký') }
test('stdout zůstane čitelný') { report.include?('✘ výstup') }
test('detail zůstane čitelný') { report.include?('selhalo ✘') }

puts
puts "Passed: #{$passed}"
puts "Failed: #{$failed}"
exit($failed.zero? ? 0 : 1)
