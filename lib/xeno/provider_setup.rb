# frozen_string_literal: true

module Xeno
  # What the agent's model still needs before it can answer: the provider settings RubyLLM checks
  # when it builds a chat. Feeds the guided error a message gets instead of a turn, and the
  # `xeno info` warning.
  module ProviderSetup # :nodoc:
    module_function

    # How to finish setting up the provider +definition+'s model runs on, or nil when nothing it
    # requires is missing (or the registry does not know the model).
    def hint(definition)
      model_id = definition.config.resolved_model
      provider = provider_for(model_id, definition.config.model_options[:provider])
      missing = Array(provider&.configuration_requirements).reject { |key| RubyLLM.config.public_send(key) }
      return if missing.empty?

      variables = missing.map { |key| key.to_s.upcase }
      settings = missing.zip(variables).map { |key, variable| "c.#{key} = ENV[\"#{variable}\"]" }.join("; ")
      "The model #{model_id} runs on #{provider.display_name}, and RubyLLM has no #{missing.to_sentence} set. " \
        "Set the #{variables.to_sentence} environment #{'variable'.pluralize(missing.size)} " \
        "(a standalone app reads .env) and pass #{missing.one? ? 'it' : 'them'} to RubyLLM in agent/agent.rb: " \
        "RubyLLM.configure { |c| #{settings} }"
    end

    # The error a message gets for RubyLLM's ConfigurationError +error+: the hint when it names the
    # missing settings, RubyLLM's own message otherwise.
    def error(definition, error)
      ProviderNotConfigured.new("The agent cannot answer yet. #{hint(definition) || error.message}")
    end

    def provider_for(model_id, slug)
      slug ||= RubyLLM.models.find(model_id).provider
      RubyLLM::Provider.providers[slug.to_sym]
    rescue RubyLLM::ModelNotFoundError
      nil
    end
  end
end
