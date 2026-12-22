# frozen_string_literal: true

require 'socket'
require 'json'
require 'time'
require 'fileutils'
require 'timeout'

require_relative 'routes/broadcast_route'

module Webhook
  # Lightweight HTTP server for the tlambot broadcast webhook.
  #
  # Accepts incoming POST requests and routes them to the appropriate handler.
  # Twitter no longer arrives here (IFTTT is retired, Twitter runs via Nitter
  # polling), so the old /api/ifttt/twitter path answers 404 like any unknown path.
  #
  # Usage:
  #   server = Webhook::HttpServer.new(
  #     port: 8089, bind: '0.0.0.0',
  #     broadcast_queue_dir: '/path/to/broadcast',
  #     broadcast_secret: ENV['TLAMBOT_WEBHOOK_SECRET']
  #   )
  #   server.start
  class HttpServer
    MAX_PAYLOAD_SIZE = 1_048_576  # 1 MB — defence against OOM via crafted Content-Length
    REQUEST_TIMEOUT  = 5          # seconds for the whole request; the server handles one at a time

    def initialize(port:, bind:, broadcast_queue_dir:, broadcast_secret:, idle_shutdown: nil)
      @port                = port
      @bind                = bind
      @idle_shutdown       = idle_shutdown
      @broadcast_queue_dir = broadcast_queue_dir

      @running         = true
      @request_count   = 0
      @broadcast_count = 0
      @last_activity   = Time.now

      @broadcast_route = Routes::BroadcastRoute.new(queue_dir: broadcast_queue_dir, secret: broadcast_secret)

      ensure_queue_dirs
    end

    def start
      server = Socket.new(:INET, :STREAM)
      server.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
      server.bind(Socket.sockaddr_in(@port, @bind))
      server.listen(Socket::SOMAXCONN)

      log "Webhook server listening on #{@bind}:#{@port}"
      log "Broadcast queue: #{@broadcast_queue_dir}"
      log "Idle shutdown: #{@idle_shutdown ? "#{@idle_shutdown}s" : 'disabled'}"

      setup_signal_handlers
      start_idle_checker if @idle_shutdown

      while @running
        begin
          ready = IO.select([server], nil, nil, 1)
          next unless ready

          client, = server.accept
          begin
            # Socket options do not help: Ruby waits in gets by itself, without them
            Timeout.timeout(REQUEST_TIMEOUT) { handle_request(client) }
          rescue Timeout::Error
            log "Request not finished in #{REQUEST_TIMEOUT}s, closed", level: :error
            client.close unless client.closed?
          end
        rescue IOError, Errno::EBADF
          break unless @running
        rescue StandardError => e
          log "Error: #{e.message}", level: :error
        end
      end

      server.close
      log "Server stopped"
    end

    private

    # ----------------------------------------------------------------
    # Request handling
    # ----------------------------------------------------------------

    def handle_request(client)
      @last_activity = Time.now
      @request_count += 1

      request_line = client.gets
      return client.close unless request_line

      method, full_path, _version = request_line.split
      path    = full_path.to_s.split('?', 2).first
      headers = read_headers(client)

      status, body_hash, log_msg = route(method, path, headers, client)
      body = body_hash.is_a?(String) ? body_hash : JSON.generate(body_hash)

      send_response(client, status, body)
      log log_msg if log_msg
      client.close
    rescue Timeout::Error
      raise
    rescue StandardError => e
      log "Request error: #{e.message}", level: :error
      send_response(client, 500, JSON.generate({ error: e.message })) rescue nil
      client.close rescue nil
    end

    def route(method, path, headers, client)
      case [method, path]
      when ['POST', '/api/mastodon/broadcast']
        status, data, msg = @broadcast_route.call(headers, client, max_payload_size: MAX_PAYLOAD_SIZE)
        @broadcast_count += 1 if status == 200 && data.is_a?(Hash) && data[:status] == 'queued'
        [status, data, msg]

      when ['GET', '/health']
        [200, { status: 'healthy', service: 'zbnw-webhook',
                uptime: uptime, requests: @request_count }]

      when ['GET', '/stats']
        [200, build_stats]

      else
        [404, { error: 'Not found' }]
      end
    end

    def read_headers(client)
      headers = {}
      while (line = client.gets) && line != "\r\n"
        k, v = line.split(': ', 2)
        headers[k.downcase] = v&.strip
      end
      headers
    end

    def send_response(client, status, body)
      text = { 200 => 'OK', 400 => 'Bad Request', 401 => 'Unauthorized',
               404 => 'Not Found', 413 => 'Payload Too Large',
               500 => 'Internal Server Error' }[status] || 'Unknown'
      client.print([
        "HTTP/1.1 #{status} #{text}",
        "Content-Type: application/json",
        "Content-Length: #{body.bytesize}",
        "Connection: close",
        "",
        body
      ].join("\r\n"))
    end

    # ----------------------------------------------------------------
    # Stats & helpers
    # ----------------------------------------------------------------

    def build_stats
      {
        server: { requests: @request_count, uptime: uptime },
        broadcast: {
          queue_dir:    @broadcast_queue_dir,
          queued_total: @broadcast_count,
          pending:      count_files(@broadcast_queue_dir, 'pending'),
          processing:   count_files(@broadcast_queue_dir, 'processing'),
          processed:    count_files(@broadcast_queue_dir, 'processed'),
          failed:       count_files(@broadcast_queue_dir, 'failed')
        }
      }
    end

    def count_files(dir, subdir)
      Dir.glob(File.join(dir, subdir, '*.json')).count
    rescue StandardError
      0
    end

    def uptime
      @start_time ? (Time.now - @start_time).to_i : 0
    end

    def ensure_queue_dirs
      %w[pending processed failed].each { |s| FileUtils.mkdir_p(File.join(@broadcast_queue_dir, s)) }
      @start_time = Time.now
    end

    # ----------------------------------------------------------------
    # Background threads
    # ----------------------------------------------------------------

    def start_idle_checker
      Thread.new do
        while @running
          sleep 60
          idle = Time.now - @last_activity
          if idle > @idle_shutdown
            log "Idle timeout (#{idle.to_i}s), shutting down..."
            @running = false
          end
        end
      end
    end

    def setup_signal_handlers
      %w[INT TERM].each do |sig|
        trap(sig) { log "Received #{sig}, shutting down..."; @running = false }
      end
    end

    def log(message, level: :info)
      prefix = level == :error ? '❌' : 'ℹ️'
      puts "[#{Time.now.strftime('%H:%M:%S')}] #{prefix} #{message}"
    end
  end
end
