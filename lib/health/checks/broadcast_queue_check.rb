# frozen_string_literal: true

require_relative '../check_result'

module HealthChecks
  # The webhook server only puts broadcasts into the queue; cron_command_listener.sh
  # works them off every few minutes. When that stops, the server still looks healthy.
  class BroadcastQueueCheck
    NAME = 'Broadcast Queue'
    # A broadcast in progress sits in processing/
    WAITING = %w[pending processing].freeze

    def initialize(config)
      @config = config
    end

    def run
      waiting = WAITING.flat_map { |dir| Dir.glob(File.join(@config[:broadcast_queue_dir], dir, '*.json')) }
      # A job keeps the time it was queued at when it moves to processing/
      oldest = waiting.filter_map { |path| queued_at(path) }.min
      return CheckResult.new(name: NAME, level: :ok, message: 'Prázdná') unless oldest

      minutes = ((Time.now - oldest) / 60).to_i
      if minutes < @config.threshold('broadcast_stuck_minutes')
        return CheckResult.new(name: NAME, level: :ok, message: "#{waiting.size} čeká, nejdéle #{minutes} min")
      end

      CheckResult.new(
        name: NAME,
        level: :warning,
        message: "Fronta stojí: #{waiting.size} čeká, nejdéle #{minutes} min",
        remediation: "Log: tail -50 logs/broadcast_queue.log\nRučně: ruby bin/process_broadcast_queue.rb"
      )
    end

    private

    def queued_at(path)
      File.mtime(path)
    rescue Errno::ENOENT # finished in the meantime
      nil
    end
  end
end
