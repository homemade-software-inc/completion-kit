module CompletionKit
  class AnthropicClient < LlmClient
    STATIC_MODELS = [
      { id: "claude-3-7-sonnet-latest", name: "Claude 3.7 Sonnet" },
      { id: "claude-3-5-haiku-latest", name: "Claude 3.5 Haiku" }
    ].freeze


    def generate_completion(prompt, options = {})
      @temperature_dropped = false
      return "Error: API key not configured" unless configured?

      model = options[:model] || "claude-3-7-sonnet-latest"
      max_tokens = options[:max_tokens] || 8192
      temperature = resolve_temperature(options)

      response = post_messages(model: model, prompt: prompt, max_tokens: max_tokens, temperature: temperature)

      if response.status == 400 && !temperature.nil? && temperature_unsupported?(response.body)
        @temperature_dropped = true
        response = post_messages(model: model, prompt: prompt, max_tokens: max_tokens, temperature: nil)
      end

      if response.status == 429
        raise CompletionKit::RateLimitError.new(
          response.body.to_s.truncate(500),
          provider: "anthropic",
          status: 429,
          retry_after: nil
        )
      end

      if response.success?
        data = JSON.parse(response.body)
        return "Error: response incomplete (max_tokens). Increase max_tokens=#{max_tokens}" if data["stop_reason"] == "max_tokens"
        content = Array(data["content"]).filter_map { |block| block["text"] }.join.strip
        return "Error: model returned empty content" if content.empty?
        content
      else
        "Error: #{response.status} - #{response.body}"
      end
    rescue CompletionKit::RateLimitError
      raise
    rescue Faraday::Error
      raise
    rescue => e
      "Error: #{e.message}"
    end

    def available_models
      return STATIC_MODELS unless configured?

      response = build_connection("https://api.anthropic.com").get("/v1/models?limit=100") do |req|
        req.headers["x-api-key"] = api_key
        req.headers["anthropic-version"] = "2023-06-01"
      end

      return STATIC_MODELS unless response.success?

      entries = JSON.parse(response.body).fetch("data", [])
      models = entries.map { |entry| { id: entry["id"], name: entry["display_name"] || entry["id"] } }
      models.presence || STATIC_MODELS
    rescue StandardError
      STATIC_MODELS
    end

    def configured?
      api_key.present?
    end

    def configuration_errors
      errors = []
      errors << "Anthropic API key is not configured" unless api_key.present?
      errors
    end

    private

    def api_key
      @config[:api_key] || ENV["ANTHROPIC_API_KEY"]
    end

    def post_messages(model:, prompt:, max_tokens:, temperature:)
      body = {
        model: model,
        messages: [{ role: "user", content: prompt }],
        max_tokens: max_tokens
      }
      body[:temperature] = temperature unless temperature.nil?

      build_connection("https://api.anthropic.com", timeout: 180).post do |req|
        req.url "/v1/messages"
        req.headers["Content-Type"] = "application/json"
        req.headers["x-api-key"] = api_key
        req.headers["anthropic-version"] = "2023-06-01"
        req.body = body.to_json
      end
    end

  end
end
