# frozen_string_literal: true

require 'json'
require 'fileutils'
require_relative '../utils/atomic_file'

class AlertStateManager
  DEFAULT_STATE = {
    'problems' => {},
    'pending_resolved' => {},  # Problemy cekajici na potvrzeni vyreseni
    'last_check_at' => nil
  }.freeze

  # Intervaly pro opakovane alerty (v minutach)
  DAY_INTERVAL = 30    # 7:00 - 23:00
  NIGHT_INTERVAL = 60  # 23:00 - 7:00
  DAY_START = 7
  DAY_END = 23

  # Stabilizacni doba pro "vyreseno" (v minutach)
  RESOLVED_STABILIZATION = 10  # 2 cykly po 5 min
  # Přechodný problém se ohlásí, až když trvá (v minutách), a pak se jen občas připomene
  TRANSIENT_ALERT_AFTER = 120
  TRANSIENT_INTERVAL = 360

  EPISODE_WINDOW = 24 * 3600

  def initialize(state_file)
    @state_file = state_file
    @state = load_state
  end

  # Analyzuje vysledky a vraci co se ma poslat
  #   new        - poprvé ohlášené problémy
  #   persisting - trvají a uplynul interval opakování
  #   resolved   - ohlášené problémy, které skončily
  #   faded      - přechodné problémy, které skončily dřív, než se ohlásily
  # Returns: { new: [], persisting: [], resolved: [], faded: [], should_alert: bool }
  def analyze(results)
    current_problems = extract_problems(results)
    pending_resolved = @state['pending_resolved'] || {}
    known = pending_resolved.merge(@state['problems'] || {})
    now = Time.now

    analysis = { new: [], persisting: [], resolved: [], faded: [] }

    current_problems.each do |name, info|
      prev = known[name]
      kind = alert_kind(prev, info, now)
      next unless kind

      item = { name: name, **info }
      item[:duration_minutes] = minutes_since(prev['first_seen_at'], now) if kind == :persisting
      analysis[kind] << item
    end

    # Vyřešené: v pending_resolved déle než RESOLVED_STABILIZATION
    pending_resolved.each do |name, prev|
      next if current_problems.key?(name) # Vratil se, neni resolved
      next if minutes_since(prev['disappeared_at'], now) < RESOLVED_STABILIZATION

      analysis[prev['last_alert_at'] ? :resolved : :faded] << {
        name: name,
        duration_minutes: minutes_since(prev['first_seen_at'], now),
        level: prev['level'],
        message: prev['message']
      }
    end

    analysis[:should_alert] = %i[new persisting resolved].any? { |kind| analysis[kind].any? }
    analysis
  end

  # Aktualizuje stav po odeslani alertu
  def update_state(results, analysis)
    time = Time.now
    now = time.iso8601
    current_problems = extract_problems(results)
    previous_problems = @state['problems'] || {}
    pending_resolved = @state['pending_resolved'] || {}
    alerted = (analysis[:new] + analysis[:persisting]).map { |p| p[:name] }

    new_problems = current_problems.to_h do |name, info|
      prev = previous_problems[name] || pending_resolved[name]
      [name, {
        'first_seen_at' => prev ? prev['first_seen_at'] : now,
        # nil = přechodný problém, který se zatím neohlásil
        'last_alert_at' => alerted.include?(name) ? now : prev&.fetch('last_alert_at', nil),
        'level' => info[:level].to_s,
        'message' => info[:message]
      }]
    end

    # Presunout vyresene problemy do pending_resolved
    gone = previous_problems.reject { |name, _| current_problems.key?(name) }
                            .transform_values { |prev| prev.merge('disappeared_at' => now) }

    # Zachovat pending_resolved ktere jeste nejsou potvrzene a nevratily se
    finished = (analysis[:resolved] + (analysis[:faded] || [])).map { |r| r[:name] }
    waiting = pending_resolved.reject { |name, _| current_problems.key?(name) || finished.include?(name) }

    @state = {
      'problems' => new_problems,
      'pending_resolved' => waiting.merge(gone),
      'episodes' => kept_episodes(time) + faded_episodes(analysis),
      'last_check_at' => now
    }

    save_state
  end

  # Přechodné problémy, které za posledních 24 hodin odezněly bez upozornění
  # @return [Array<Hash>] { name:, count:, longest_minutes: }
  def quiet_episodes(now = Time.now)
    (@state['episodes'] || []).select { |e| now - Time.parse(e['ended_at']) < EPISODE_WINDOW }
                              .group_by { |e| e['name'] }
                              .map { |name, list| { name: name, count: list.size, longest_minutes: list.map { |e| e['minutes'] }.max } }
  end

  def has_previous_problems?
    (@state['problems'] || {}).any? || (@state['pending_resolved'] || {}).any?
  end

  private

  # @return [Symbol, nil] :new, :persisting, nebo nil, když se teď nic neposílá
  def alert_kind(prev, info, now)
    return info[:transient] ? nil : :new unless prev

    unless prev['last_alert_at']
      return :new unless info[:transient]

      return minutes_since(prev['first_seen_at'], now) >= TRANSIENT_ALERT_AFTER ? :persisting : nil
    end

    interval = if info[:transient] then TRANSIENT_INTERVAL
               else in_day_hours?(now) ? DAY_INTERVAL : NIGHT_INTERVAL
               end
    minutes_since(prev['last_alert_at'], now) >= interval ? :persisting : nil
  end

  def minutes_since(timestamp, now)
    ((now - Time.parse(timestamp)) / 60).to_i
  end

  def kept_episodes(now)
    (@state['episodes'] || []).select { |e| now - Time.parse(e['ended_at']) < EPISODE_WINDOW }
  end

  def faded_episodes(analysis)
    (analysis[:faded] || []).map do |p|
      { 'name' => p[:name], 'minutes' => [p[:duration_minutes] - RESOLVED_STABILIZATION, 0].max,
        'message' => p[:message], 'ended_at' => (Time.now - RESOLVED_STABILIZATION * 60).iso8601 }
    end
  end

  def extract_problems(results)
    problems = {}
    results.each do |result|
      next if result.ok?
      problems[result.name] = {
        level: result.level,
        message: result.message,
        remediation: result.remediation,
        transient: result.transient
      }
    end
    problems
  end

  def in_day_hours?(time)
    hour = time.hour
    hour >= DAY_START && hour < DAY_END
  end

  def load_state
    return DEFAULT_STATE.dup.transform_values { |v| v.is_a?(Hash) ? v.dup : v } unless File.exist?(@state_file)

    state = JSON.parse(File.read(@state_file))
    # Zajistit ze pending_resolved existuje (migrace stareho stavu)
    state['pending_resolved'] ||= {}
    state
  rescue JSON::ParserError, Errno::ENOENT
    DEFAULT_STATE.dup.transform_values { |v| v.is_a?(Hash) ? v.dup : v }
  end

  def save_state
    Utils::AtomicFile.write(@state_file, JSON.pretty_generate(@state))
  end
end
