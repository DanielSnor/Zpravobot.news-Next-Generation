# frozen_string_literal: true

module Utils
  # INT/TERM sets $shutdown_requested so the running loop can stop after the
  # current item. A current item that never finishes would keep the process (and
  # its lock) alive, so it is ended anyway once the grace period is over.
  module GracefulShutdown
    GRACE_SECONDS = 30

    def self.install(grace: GRACE_SECONDS)
      $shutdown_requested = false

      %w[INT TERM].each do |signal|
        trap(signal) do
          next if $shutdown_requested

          $shutdown_requested = true
          # Logger takes a mutex, which is not allowed in a trap context
          $stderr.puts "Received #{signal}, stopping after the current source (#{grace}s at most)"
          Thread.new do
            sleep grace
            $stderr.puts "Still running after #{grace}s, exiting"
            exit!(1)
          end
        end
      end
    end
  end
end
