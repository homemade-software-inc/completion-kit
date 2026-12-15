require "faraday"
require "faraday/retry"
require "json"

module CompletionKit
  class LlmClient
    DEFAULT_TEMPERATURE = 0.7
    OUT_OF_CREDITS_CODES = %w[insufficient_quota credit_balance_exhausted].freeze

    # Providers phrase a temperature refusal every which way. OpenAI's current
    # reasoning models say "Unsupported value: 'temperature' does not support
    # 0.7 with this model. Only the default (1) value is supported.", which
    # shares no wording with Azure's "Unsupported parameter" or Anthropic's
    # "not supported". Matching on any one phrasing silently turns a
    # recoverable refusal into a failed row.
    #
    # The wording can sit on either side of the parameter name, so both orders
    # carry the same phrase set, and a provider that names the offending field
    # outright gets a branch of its own.
    #
    # Neither gap may cross a brace, which stops a refusal aimed at some other
    # parameter from matching a temperature echoed back in a neighbouring
    # object of the same body. The phrase-first gap additionally bars commas,
    # because "unsupported parameter: logprobs. Supported: model, prompt,
    # temperature" is a list of what IS allowed and must not read as a refusal.
    # The temperature-first gap has to allow commas, since "temperature, top_p
    # and top_k are not supported" is a genuine refusal.
    REFUSAL_PHRASE = /
      deprecated | not\s+supported | does\s+not\s+support |
      only\s+the\s+default | unsupported\s+(?:parameter|value)
    /xi
    TEMPERATURE_REFUSAL = /
      temperature [^{}]{0,80}? #{REFUSAL_PHRASE}
      |
      #{REFUSAL_PHRASE} [^{},]{0,80}? temperature
      |
      "param" \s*:\s* "temperature"
    /xi

    def initialize(config = {})
      @config = config
    end

    def temperature_dropped?
      @temperature_dropped == true
    end

    def generate_completion(prompt, options = {})
      raise NotImplementedError, "Subclasses must implement generate_completion"
    end

    def available_models
      raise NotImplementedError, "Subclasses must implement available_models"
    end

    def configured?
      raise NotImplementedError, "Subclasses must implement configured?"
    end

    def configuration_errors
      []
    end

    def self.for_provider(provider_name, config = {})
      case provider_name.to_s
      when "openai"
        OpenAiClient.new(config)
      when "anthropic"
        AnthropicClient.new(config)
      when "ollama"
        OllamaClient.new(config)
      when "openrouter"
        OpenRouterClient.new(config)
      when "azure_foundry"
        AzureFoundryClient.new(config)
      else
        raise ArgumentError, "Unsupported provider: #{provider_name}"
      end
    end

    def self.for_model(model_name, config = {})
      provider = ApiConfig.provider_for_model(model_name)
      raise UnknownModelError, model_name unless provider

      for_provider(provider, config)
    end

    protected

    # An explicit nil means the caller wants no temperature sent at all, which
    # is the only request many current models accept. An absent key still gets
    # the historical default.
    def resolve_temperature(options)
      options.key?(:temperature) ? options[:temperature] : DEFAULT_TEMPERATURE
    end

    def temperature_unsupported?(body)
      TEMPERATURE_REFUSAL.match?(body.to_s)
    end

    def out_of_credits_error(body, provider_name)
      data = JSON.parse(body.to_s)
      error = data["error"] if data.is_a?(Hash)
      return unless error.is_a?(Hash) && OUT_OF_CREDITS_CODES.intersect?([error["type"], error["code"]])

      "Error: 429 - Your #{provider_name} account is out of credits or over its spending limit. Check billing with #{provider_name}, then retry."
    rescue JSON::ParserError
      nil
    end

    def build_connection(url, timeout: nil, open_timeout: nil)
      Faraday.new(url: url) do |f|
        f.options.timeout = timeout if timeout
        f.options.open_timeout = open_timeout if open_timeout
        f.request :retry, max: 2, interval: 0.5
        attach_adapter(f, url)
      end
    end

    def attach_adapter(builder, _url)
      builder.adapter Faraday.default_adapter
    end
  end
end
