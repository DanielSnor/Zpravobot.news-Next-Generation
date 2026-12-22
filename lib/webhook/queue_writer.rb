# frozen_string_literal: true

require 'fileutils'
require 'json'
require_relative '../utils/atomic_file'

module Webhook
  # Atomic queue file management for broadcast webhooks.
  module QueueWriter
    module_function

    # Write a raw body (e.g. broadcast webhook payload) to a queue directory.
    # @return [String] filename of written queue file
    def write_raw(body, dir:, prefix:, id:)
      timestamp = Time.now.strftime('%Y%m%d%H%M%S%L')
      filename  = "#{timestamp}_#{prefix}_#{sanitize(id, 30)}.json"
      filepath  = File.join(dir, 'pending', filename)
      FileUtils.mkdir_p(File.join(dir, 'pending'))
      Utils::AtomicFile.write(filepath, body)
      filename
    end

    # @return [Boolean] the post is in the queue or has gone through it. Mastodon
    #   delivers a webhook again when it does not get the answer in time.
    def known?(dir:, prefix:, id:)
      Dir.glob(File.join(dir, '*', "*_#{prefix}_#{sanitize(id, 30)}.json")).any?
    end

    # Sanitize a string for use as a filename segment.
    def sanitize(str, max_len = 100)
      str.to_s.gsub(/[^a-zA-Z0-9_.-]/, '_')[0...max_len]
    end
  end
end
