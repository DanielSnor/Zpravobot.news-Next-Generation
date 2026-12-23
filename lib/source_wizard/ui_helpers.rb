# frozen_string_literal: true

require_relative '../support/ui_helpers'
require_relative 'answers'

# Otázky průvodce. Otázka s `key:` se nepoloží, když je odpověď zadaná parametrem;
# s --yes (nebo @defaults_only) platí výchozí hodnota.
class SourceGenerator
  include Support::UiHelpers

  def ask(prompt, required: false, default: nil, key: nil)
    if given?(key)
      raise SourceWizard::Error, "#{flag(key)} nesmí být prázdné" if required && answers[key].empty?

      return announce(prompt, answers[key])
    end
    return super(prompt, required: required, default: default) unless silent?

    missing!(prompt, key) if required && default.to_s.empty?
    default || ''
  end

  # @param values [Hash, nil] hodnota parametru => položka nabídky
  def ask_choice(prompt, options, default: nil, key: nil, values: nil)
    if given?(key)
      choice = values ? values[answers[key]] : options.find { |option| option == answers[key] }
      unless choice
        raise SourceWizard::Error, "#{flag(key)} #{answers[key]}: možnosti jsou #{(values ? values.keys : options).join(', ')}"
      end

      return announce(prompt, choice)
    end
    return super(prompt, options, default: default) unless silent?

    default || missing!(prompt, key)
  end

  def ask_yes_no(prompt, default: nil, key: nil)
    if given?(key)
      announce(prompt, answers[key] ? 'ano' : 'ne')
      return answers[key]
    end
    return super(prompt, default: default) unless silent?

    default.nil? ? missing!(prompt, key) : default
  end

  def ask_number(prompt, default: nil, key: nil)
    answer = ask(prompt, default: default&.to_s, key: key)
    raise SourceWizard::Error, "#{flag(key)} #{answer}: má být celé číslo větší než nula" if given?(key) && !answer.match?(/\A[1-9]\d*\z/)

    answer.to_s.empty? ? default : answer.to_i
  end

  # confirm_save stays here — wizard-specific
  def confirm_save
    puts
    ask_yes_no('Uložit konfiguraci?', default: true)
  end

  private

  def answers = @answers ||= SourceWizard::Answers.new
  def given?(key) = answers.given?(key)
  def flag(key) = SourceWizard::Answers.flag(key)
  def silent? = answers.yes? || @defaults_only

  def announce(prompt, value)
    puts "  #{prompt}: #{value}"
    value
  end

  def missing!(prompt, key)
    raise SourceWizard::Error, "Chybí odpověď na „#{prompt}“#{" (#{flag(key)})" if key}"
  end

  # Špatná odpověď: v rozhovoru se průvodce zeptá znovu, s parametrem skončí
  def reject!(message, key)
    raise SourceWizard::Error, message if given?(key) || silent?

    puts "  ⚠️  #{message}"
  end
end
