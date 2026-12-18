#!/usr/bin/env ruby
# frozen_string_literal: true

# Lightweight webhook server for Cloudron/Mastodon (tlambot broadcast)
#
# Minimalistický HTTP server optimalizovaný pro běh na Mastodon instanci:
# - Nízká paměťová náročnost (~10-15MB)
# - Žádné external dependencies (jen stdlib)
# - Automatický shutdown po období neaktivity (volitelné)
#
# Spouští ho watchdog cron_webhook.sh. Twitter sem už nechodí (IFTTT je
# vypnutý, Twitter běží přes Nitter polling v runneru).
#
# Usage:
#   ruby bin/webhook_server.rb
#   ruby bin/webhook_server.rb --idle-shutdown 3600
#
# Webhook URLs:
#   Broadcast:  POST /api/mastodon/broadcast (tlambot trigger)
#   Health:     GET  /health

$LOAD_PATH.unshift File.join(__dir__, '..', 'lib')

# Log jde přes cron_webhook.sh do souboru: bez sync by Ruby držel řádky v bufferu
# a webhook_server.log (čtou ho health checky) by se plnil po kilobajtech se zpožděním.
$stdout.sync = true
$stderr.sync = true
require 'optparse'
require 'webhook/http_server'

# Configuration from environment. IFTTT_PORT/IFTTT_BIND are the old names,
# read only as a fallback until env.sh is renamed (then drop the fallback).
PORT                = (ENV['WEBHOOK_PORT'] || ENV['IFTTT_PORT'] || 8089).to_i
BIND_ADDRESS        = ENV['WEBHOOK_BIND'] || ENV['IFTTT_BIND'] || '0.0.0.0'
BROADCAST_SECRET    = ENV['TLAMBOT_WEBHOOK_SECRET']
BROADCAST_QUEUE_DIR = ENV['BROADCAST_QUEUE_DIR'] ||
                      (ENV['ZBNW_DIR'] ? "#{ENV['ZBNW_DIR']}/queue/broadcast" : 'queue/broadcast')

# Fail-closed: bez secretu by server přijímal broadcasty bez ověřeného HMAC
# podpisu. Viz ADR-055 (docs/90-meta/decisions.md).
if BROADCAST_SECRET.nil? || BROADCAST_SECRET.empty?
  warn 'ERROR: webhook secret missing: TLAMBOT_WEBHOOK_SECRET'
  warn 'Server refusing to start — nastav ho v env.sh nebo přes environment variable.'
  exit 1
end

if __FILE__ == $PROGRAM_NAME
  options = {}

  OptionParser.new do |opts|
    opts.banner = "Usage: #{$PROGRAM_NAME} [options]"

    opts.on('-p', '--port PORT', Integer, "Port (default: #{PORT})") do |p|
      options[:port] = p
    end

    opts.on('-i', '--idle-shutdown SECONDS', Integer, 'Shutdown after N seconds of inactivity') do |s|
      options[:idle_shutdown] = s
    end

    opts.on('-h', '--help', 'Show help') do
      puts opts
      puts
      puts "Webhook URLs:"
      puts "  Broadcast:  POST http://localhost:#{PORT}/api/mastodon/broadcast"
      puts "  Health:     GET  http://localhost:#{PORT}/health"
      puts
      puts "Broadcast queue: #{BROADCAST_QUEUE_DIR}"
      exit
    end
  end.parse!

  Webhook::HttpServer.new(
    port:                options[:port] || PORT,
    bind:                BIND_ADDRESS,
    broadcast_queue_dir: BROADCAST_QUEUE_DIR,
    broadcast_secret:    BROADCAST_SECRET,
    idle_shutdown:       options[:idle_shutdown]
  ).start
end
