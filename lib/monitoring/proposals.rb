# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'
require_relative '../utils/atomic_file'

module Monitoring
  # Návrhy údržbota čekající na „ano“ správce.
  # Zapisují do nich dva procesy (monitor je zakládá, command listener vyřizuje),
  # proto se soubor mění jen pod zámkem. Čísla návrhů se nikdy neopakují:
  # „ano 3“ na starou zprávu tak nemůže provést něco jiného.
  class Proposals
    FILENAME = 'proposals.json'
    SENT_MEMORY = 30 * 86_400

    def initialize(dir)
      @path = File.join(dir, FILENAME)
    end

    # @return [Hash{Integer=>Hash}] platné návrhy
    def open(now = Time.now)
      still_open(load_state, now).transform_keys(&:to_i)
    end

    # Založí návrhy, které se nedávno neposílaly, a předá je bloku k odeslání.
    # Uloží je, jen když blok vrátí ID odeslané zprávy; neodeslané se nabídnou příště znovu.
    # @param candidates [Array<Hash>] { key:, action:, source_id:, reason:, valid_for:, quiet_for: } (sekundy)
    # @return [Integer] kolik jich odešlo
    def offer(candidates, now = Time.now)
      locked do |state|
        sent = state['sent']
        fresh = candidates.reject { |c| sent[c[:key]] && now - Time.parse(sent[c[:key]]) < c[:quiet_for] }
        next 0 if fresh.empty?

        numbered = fresh.each_with_index.to_h { |c, i| [state['next_id'] + i, c] }
        status_id = yield(numbered)
        next 0 unless status_id

        state['open'] = still_open(state, now).merge(numbered.to_h do |id, c|
          [id.to_s, { 'action' => c[:action], 'source_id' => c[:source_id], 'reason' => c[:reason], 'status_id' => status_id.to_s,
                      'expires_at' => (now + c[:valid_for]).iso8601 }]
        end)
        state['next_id'] += numbered.size
        fresh.each { |c| sent[c[:key]] = now.iso8601 }
        sent.delete_if { |_, time| now - Time.parse(time) > SENT_MEMORY }
        save_state(state)
        numbered.size
      end
    end

    # Vyjme návrh, aby se nedal provést podruhé
    # @return [Hash, nil]
    def take(id, now = Time.now)
      locked do |state|
        state['open'] = still_open(state, now)
        taken = state['open'].delete(id.to_s)
        save_state(state)
        taken
      end
    end

    private

    def still_open(state, now)
      state['open'].select { |_, p| Time.parse(p['expires_at']) > now }
    end

    def locked
      FileUtils.mkdir_p(File.dirname(@path))
      File.open("#{@path}.lock", File::RDWR | File::CREAT) do |lock|
        lock.flock(File::LOCK_EX)
        yield load_state
      end
    end

    def load_state
      state = File.exist?(@path) ? JSON.parse(File.read(@path)) : {}
      { 'next_id' => 1, 'open' => {}, 'sent' => {} }.merge(state)
    end

    def save_state(state)
      Utils::AtomicFile.write(@path, JSON.pretty_generate(state))
    end
  end
end
