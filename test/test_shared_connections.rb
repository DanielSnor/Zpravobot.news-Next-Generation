#!/usr/bin/env ruby
# frozen_string_literal: true

# One place decides where the database is, one place builds a source's publisher
# Offline.
# Run: bundle exec ruby test/test_shared_connections.rb

require_relative '../lib/utils/database_helpers'
require_relative '../lib/publishers/source_publisher'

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

DB_VARS = %w[CLOUDRON_POSTGRESQL_URL DATABASE_URL ZPRAVOBOT_DB_HOST ZPRAVOBOT_DB_PORT
             ZPRAVOBOT_DB_NAME ZPRAVOBOT_DB_USER ZPRAVOBOT_DB_PASSWORD].freeze

def params_with(vars)
  saved = DB_VARS.to_h { |v| [v, ENV[v]] }
  DB_VARS.each { |v| ENV[v] = vars[v] }
  DatabaseHelpers.connection_params
ensure
  saved.each { |k, v| ENV[k] = v }
end

test('Cloudron URL wins', { conninfo: 'c' }, params_with('CLOUDRON_POSTGRESQL_URL' => 'c', 'DATABASE_URL' => 'd'))
test('then DATABASE_URL', { conninfo: 'd' }, params_with('DATABASE_URL' => 'd', 'ZPRAVOBOT_DB_HOST' => 'h'))
test('defaults without a password', { host: 'localhost', port: 5432, dbname: 'zpravobot', user: 'zpravobot_app' }, params_with({}))
test('ZPRAVOBOT_DB_*', { host: 'h', port: 1, dbname: 'n', user: 'u', password: 'p' },
     params_with('ZPRAVOBOT_DB_HOST' => 'h', 'ZPRAVOBOT_DB_PORT' => '1', 'ZPRAVOBOT_DB_NAME' => 'n',
                 'ZPRAVOBOT_DB_USER' => 'u', 'ZPRAVOBOT_DB_PASSWORD' => 'p'))

loader = Object.new
def loader.mastodon_credentials(id) = { token: "looked-up-#{id}" }
def loader.load_global_config = { mastodon: { instance: 'https://global.test' } }
built = lambda do |config|
  pub = Publishers::SourcePublisher.build(config, loader)
  [pub.instance_url, pub.access_token]
end

test('token and instance of the source', ['https://own.test', 'direct'],
     built.call(_mastodon_token: 'direct', target: { mastodon_account: 'a', mastodon_instance: 'https://own.test' }))
test('token by account, global instance', ['https://global.test', 'looked-up-a'],
     built.call(target: { mastodon_account: 'a' }))
test('instance of the source config before the global one', ['https://source.test', 'looked-up-a'],
     built.call(target: { mastodon_account: 'a' }, mastodon: { instance: 'https://source.test' }))

puts "\n#{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
