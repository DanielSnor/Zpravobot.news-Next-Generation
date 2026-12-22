#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Údržbot - Zpravobot Health Monitor
# ============================================================
# Komplexní monitoring všech komponent ZBNW systému
# Alert bot: @udrzbot@zpravobot.news
#
# Usage:
#   ruby bin/health_monitor.rb                    # Výpis stavu
#   ruby bin/health_monitor.rb --alert            # Alert při problémech
#   ruby bin/health_monitor.rb --heartbeat        # Ranní souhrn
#   ruby bin/health_monitor.rb --json             # JSON výstup
#   ruby bin/health_monitor.rb --details          # Detailní report
#
# Exit codes:
#   0 = OK (vše v pořádku)
#   1 = WARNING (něco vyžaduje pozornost)
#   2 = CRITICAL (vážný problém)
#
# Cron:
#   */10 * * * * cd /app/data/zbnw-ng && ruby bin/health_monitor.rb --alert
#   0 8 * * * cd /app/data/zbnw-ng && ruby bin/health_monitor.rb --heartbeat
#
# ============================================================

require 'bundler/setup'
require 'net/http'
require 'json'
require 'uri'
require 'time'
require 'yaml'
require 'pg'
require 'optparse'
require 'fileutils'

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'config/config_loader'
require 'health/health_config'
require 'health/check_result'
require 'health/database_helper'
require 'health/health_monitor'
require 'health/alert_dispatcher'

# ============================================================
# CLI
# ============================================================

if __FILE__ == $PROGRAM_NAME
  options = {
    alert: false,
    heartbeat: false,
    json: false,
    details: false,
    config: File.expand_path('../config/health_monitor.yml', __dir__),
    save: false
  }

  OptionParser.new do |opts|
    opts.banner = "Usage: #{$PROGRAM_NAME} [options]"

    opts.on('--alert', 'Post smart alert to Mastodon (respects intervals)') do
      options[:alert] = true
    end

    opts.on('--heartbeat', 'Post morning summary to Mastodon') do
      options[:heartbeat] = true
    end

    opts.on('--json', 'Output as JSON') do
      options[:json] = true
    end

    opts.on('--details', 'Show detailed output with remediation') do
      options[:details] = true
    end

    opts.on('--save', 'Save report to health log directory') do
      options[:save] = true
    end

    opts.on('-c', '--config FILE', 'Config file path') do |f|
      options[:config] = f
    end

    opts.on('-h', '--help', 'Show help') do
      puts opts
      exit
    end
  end.parse!

  # Initialize
  config = HealthConfig.new(options[:config])
  monitor = HealthMonitor.new(config)

  # Run checks
  results = monitor.run_all

  # Output
  if options[:json]
    puts monitor.format_json(results)
  else
    puts monitor.format_console(results, detailed: options[:details])
  end

  # Save report
  monitor.save_report(results) if options[:save]

  status = monitor.overall_status(results)

  dispatcher = AlertDispatcher.new(config, monitor) if options[:alert] || options[:heartbeat]
  dispatcher.alert(results) if options[:alert]
  dispatcher.heartbeat(results) if options[:heartbeat]

  # Exit code
  exit_code = { ok: 0, warning: 1, critical: 2 }[status]
  exit(exit_code)
end
