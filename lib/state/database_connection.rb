# frozen_string_literal: true

require 'pg'
require_relative '../utils/database_helpers'
require_relative '../support/loggable'

module State
  # Manages PostgreSQL database connection lifecycle
  # Shared dependency for all repository classes
  class DatabaseConnection
    include Support::Loggable

    DEFAULT_SCHEMA = 'zpravobot'
    PING_INTERVAL = 300 # 5 minutes — ping only after idle periods, not every query

    attr_reader :schema

    def initialize(url: nil, host: nil, port: 5432, dbname: nil, user: nil, password: nil, schema: nil)
      @schema = schema || ENV.fetch('ZPRAVOBOT_SCHEMA', DEFAULT_SCHEMA)
      @last_ping = nil
      @connection_params = if url
        { conninfo: url }
      elsif host
        { host: host, port: port, dbname: dbname, user: user, password: password }.compact
      else
        DatabaseHelpers.connection_params
      end
      @conn = nil
    end

    def connect
      return @conn if @conn && !@conn.finished?

      @conn = DatabaseHelpers.connect(@connection_params)

      DatabaseHelpers.validate_schema!(@schema)
      @conn.exec("SET search_path TO #{@schema}")
      @conn.exec('SELECT 1') # Verify connection is alive
      @last_ping = Time.now
      log_debug("Connected to database (schema: #{@schema})")
      @conn
    end

    def disconnect
      return unless @conn && !@conn.finished?

      @conn.close
      @conn = nil
      log_debug('Disconnected from database')
    end

    def connected?
      @conn && !@conn.finished?
    end

    def ensure_connection
      drop_broken_connection
      if @conn && !@conn.finished?
        # Periodically verify connection is still alive (catches server-side idle drops)
        if @last_ping.nil? || (Time.now - @last_ping) > PING_INTERVAL
          begin
            @conn.exec('SELECT 1')
            @last_ping = Time.now
          rescue PG::Error
            log_warn('DB connection stale, reconnecting...')
            @conn = nil
          end
        end
      end
      connect unless @conn && !@conn.finished?
      @conn
    end

    # A connection lost in the middle of a run is not `finished?`; kept, it would
    # fail every following source as well.
    def drop_broken_connection
      return unless @conn.respond_to?(:status) && !@conn.finished? && @conn.status == PG::CONNECTION_BAD

      log_warn('DB connection lost, reconnecting...')
      @conn.finish rescue nil
      @conn = nil
    end

    # Expose raw connection for repositories
    def conn
      ensure_connection
    rescue PG::Error => e
      log_warn("DB connection failed, reconnecting: #{e.message}")
      @conn = nil
      connect
    end
  end
end
