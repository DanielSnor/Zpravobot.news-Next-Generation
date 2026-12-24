# frozen_string_literal: true

require 'date'
require 'time'
require_relative '../check_result'

module HealthChecks
  # Detects a runner that does not run, by the lines cron_zbnw.sh and the runner log:
  # 1. Staleness: how long since the last run that got to its end
  # 2. Consecutive crashes: trailing "exit code: N" (N != 0) without such a run
  #
  # There are two runners, one for X ("Platform complete") and one for the rest
  # ("Run complete"). Each is watched on its own: when only X stops, the other
  # one keeps finishing every few minutes.
  #
  # This catches scenarios where the runner repeatedly crashes on startup
  # (e.g. missing gem, syntax error) but produces no ERROR-level log lines,
  # so LogAnalysisCheck misses it entirely.
  class RunnerHealthCheck
    TWITTER_SUFFIX = '(twitter,'
    LOCK_HELD_EXIT_CODE = '3' # the previous run is still going; staleness covers a stuck one
    CRASH_PATTERN = /exit code: (\d+)/
    LINES_OF_INTEREST = '(Run|Platform) complete|exit code: [0-9]+'
    TIMESTAMP_PATTERN = /\[(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})\]/
    TIMESTAMP_SHORT_PATTERN = /\[(\d{2}:\d{2}:\d{2})\]/
    LEVELS = %i[ok warning critical].freeze
    LOOK_BACK_DAYS = 14 # longer than the logs are kept

    Runner = Data.define(:label, :success_pattern, :args, :own_exit) do
      def success?(line) = line.match?(success_pattern)
    end

    MAIN = Runner.new(label: 'Runner', success_pattern: /Run complete/, args: '--exclude-platform twitter',
                      own_exit: ->(line) { !line.include?(TWITTER_SUFFIX) })
    TWITTER = Runner.new(label: 'Runner X', success_pattern: /Platform complete/, args: '--platform twitter',
                         own_exit: ->(line) { line.include?(TWITTER_SUFFIX) })

    def initialize(config)
      @config = config
    end

    def run
      lines = read_lines(log_path_for(Time.now))

      if !File.exist?(log_path_for(Time.now)) && older_logs.empty?
        return CheckResult.new(
          name: 'Runner Health',
          level: :ok,
          message: 'Log neexistuje (runner ještě neběžel)'
        )
      end

      results = [check_runner(MAIN, with_older(MAIN, lines)), check_twitter(lines)].compact
      results.max_by { |r| LEVELS.index(r.level) }
    rescue StandardError => e
      CheckResult.new(
        name: 'Runner Health',
        level: :warning,
        message: "Error: #{e.message}"
      )
    end

    private

    def log_path_for(time)
      File.join(@config[:log_dir], "runner_#{time.strftime('%Y%m%d')}.log")
    end

    def read_lines(path)
      return [] unless File.exist?(path)

      IO.popen(['grep', '-aE', LINES_OF_INTEREST, path], &:readlines).map(&:scrub)
    end

    # The last finished run may be from an earlier day. No trace of the X runner in
    # any log means that it does not run on its own here.
    def check_twitter(lines)
      relevant = ->(line) { TWITTER.success?(line) || TWITTER.own_exit.call(line) }
      lines = with_older(TWITTER, lines)
      check_runner(TWITTER, lines) if lines.any?(&relevant)
    end

    # Goes back day by day until a finished run: an outage of several days must not
    # look like a runner that has just started.
    # A line with the time only would pass for one from today.
    def with_older(runner, lines)
      older_logs.each do |path|
        break if lines.any? { |line| runner.success?(line) }

        lines = read_lines(path).grep(TIMESTAMP_PATTERN) + lines
      end
      lines
    end

    # @return [Array<String>] the newest first
    def older_logs
      @older_logs ||= (1..LOOK_BACK_DAYS).map { |days| log_path_for(Date.today - days) }.select { |path| File.exist?(path) }
    end

    def check_runner(runner, lines)
      last_success_time = find_last_success_time(runner, lines)
      consecutive_crashes = count_trailing_crashes(runner, lines)

      stale_minutes = @config.threshold(:runner_stale_minutes) || 30
      critical_minutes = @config.threshold(:runner_critical_minutes) || 60
      crash_threshold = @config.threshold(:runner_consecutive_crashes) || 3
      staleness_seconds = last_success_time ? (Time.now - last_success_time) : nil

      level, message =
        if last_success_time.nil? && consecutive_crashes >= crash_threshold
          # Runner nikdy dnes úspěšně nedoběhl a opakovaně padá
          [:critical, "#{runner.label} neběží! #{consecutive_crashes} crashů, žádný úspěšný run dnes"]
        elsif last_success_time.nil? && older_logs.any?
          [:critical, "#{runner.label} neběží! V logu není žádný dokončený run"]
        elsif staleness_seconds && staleness_seconds > critical_minutes * 60
          [:critical, "#{runner.label} neběží #{format_duration(staleness_seconds)}! (#{consecutive_crashes} crashů)"]
        elsif staleness_seconds && staleness_seconds > stale_minutes * 60
          [:warning, "#{runner.label}: Poslední OK run před #{format_duration(staleness_seconds)} (#{consecutive_crashes} crashů)"]
        elsif consecutive_crashes >= crash_threshold
          [:warning, "#{runner.label}: #{consecutive_crashes} po sobě jdoucích crashů (poslední OK: #{format_time(last_success_time)})"]
        elsif last_success_time
          [:ok, "Poslední OK run: #{format_time(last_success_time)}"]
        else
          [:ok, 'Runner ještě nedokončil run']
        end

      CheckResult.new(name: 'Runner Health', level: level, message: message,
                      remediation: level == :ok ? nil : build_remediation(runner))
    end

    def find_last_success_time(runner, lines)
      lines.reverse_each do |line|
        time = parse_line_time(line) if runner.success?(line)
        return time if time
      end
      nil
    end

    def count_trailing_crashes(runner, lines)
      count = 0

      lines.reverse_each do |line|
        break if runner.success?(line)
        next unless (m = line.match(CRASH_PATTERN)) && runner.own_exit.call(line)

        count += 1 unless ['0', LOCK_HELD_EXIT_CODE].include?(m[1])
      end

      count
    end

    def parse_line_time(line)
      if (m = line.match(TIMESTAMP_PATTERN))
        Time.parse("#{m[1]} #{m[2]}")
      elsif (m = line.match(TIMESTAMP_SHORT_PATTERN))
        Time.parse("#{Time.now.to_date} #{m[1]}")
      end
    rescue ArgumentError
      nil
    end

    def format_duration(seconds)
      if seconds < 3600
        "#{(seconds / 60).to_i}min"
      else
        hours = (seconds / 3600).to_i
        mins = ((seconds % 3600) / 60).to_i
        mins > 0 ? "#{hours}h #{mins}min" : "#{hours}h"
      end
    end

    def format_time(time)
      time&.strftime('%H:%M:%S')
    end

    def build_remediation(runner)
      "#{runner.label} neběží! Zkontrolovat:\n" \
        "tail -5 #{log_path_for(Time.now)}\n" \
        "Ruční test: bundle exec ruby bin/run_zbnw.rb #{runner.args} 2>&1 | head -20\n" \
        "Častá příčina: chybějící gem (bundle install)"
    end
  end
end
