module CompletionKit
  class AzureFoundryClient < LlmClient

    def generate_completion(prompt, options = {})
      @temperature_dropped = false
      return "Error: Azure provider is not fully configured" unless configured?

      model = options[:model]
      max_tokens = options[:max_tokens] || 1000
      temperature = resolve_temperature(options)
      max_completion = false

      response = post_chat(model: model, prompt: prompt, max_tokens: max_tokens, temperature: temperature, max_completion: max_completion)

      2.times do
        break unless response.status == 400
        if !max_completion && max_tokens_unsupported?(response.body)
          max_completion = true
        elsif !temperature.nil? && temperature_unsupported?(response.body)
          @temperature_dropped = true
          temperature = nil
        else
          break
        end
        response = post_chat(model: model, prompt: prompt, max_tokens: max_tokens, temperature: temperature, max_completion: max_completion)
      end

      if response.status == 429
        out_of_credits = out_of_credits_error(response.body, "Azure")
        return out_of_credits if out_of_credits

        raise CompletionKit::RateLimitError.new(
          response.body.to_s.truncate(500),
          provider: "azure_foundry",
          status: 429,
          retry_after: response.headers["Retry-After"]&.to_i
        )
      end

      if response.success?
        data = JsonObject.parse(response.body)
        content = data.dig("choices", 0, "message", "content").to_s.strip
        return "Error: model returned empty content" if content.empty?
        content
      else
        "Error: #{response.status} - #{response.body}"
      end
    rescue CompletionKit::RateLimitError
      raise
    rescue Faraday::Error
      raise
    rescue ProviderEndpoint::UnsafeEndpoint => e
      "Error: API endpoint #{e.message}"
    rescue JSON::ParserError => e
      "Error: #{EndpointError.from(e).message}"
    rescue => e
      "Error: #{e.message}"
    end

    def available_models
      return [] unless configured?

      path = foundry_project? ? "#{azure_base_url}/deployments?api-version=v1" : models_path
      response = build_connection(azure_base_url).get(path) do |req|
        req.headers["api-key"] = api_key
      end
      return [] unless response.success?

      body = JsonObject.parse(response.body)
      if foundry_project?
        body.fetch("value", []).map { |d| { id: d["name"], name: d["name"] } }
      else
        body.fetch("data", []).map { |entry| { id: entry["id"], name: entry["id"] } }
      end
    rescue StandardError
      []
    end

    def foundry_project?
      api_endpoint.to_s.include?("/api/projects/")
    end

    def configured?
      configuration_errors.empty?
    end

    def configuration_errors
      errors = []
      errors << "Azure endpoint is not configured" if api_endpoint.blank?
      errors << "Azure API key is not configured" if api_key.blank?
      errors
    end

    private

    def attach_adapter(builder, url)
      ProviderEndpoint.pin(builder, url)
    end

    def api_key
      @config[:api_key]
    end

    def api_endpoint
      @config[:api_endpoint]
    end

    def api_version
      @config[:api_version]
    end

    def azure_base_url
      api_endpoint.to_s.strip.delete_suffix("/")
    end

    def v1_mode?
      api_version.blank?
    end

    def models_path
      v1_mode? ? "/openai/v1/models" : "/openai/deployments?api-version=#{api_version}"
    end

    def post_chat(model:, prompt:, max_tokens:, temperature:, max_completion: false)
      body = { messages: [{ role: "user", content: prompt }] }
      body[:model] = model if v1_mode?
      body[max_completion ? :max_completion_tokens : :max_tokens] = max_tokens
      body[:temperature] = temperature unless temperature.nil?

      build_connection(azure_base_url, timeout: 30, open_timeout: 5).post do |req|
        req.url(v1_mode? ? "/openai/v1/chat/completions" : "/openai/deployments/#{model}/chat/completions?api-version=#{api_version}")
        req.headers["Content-Type"] = "application/json"
        req.headers["api-key"] = api_key
        req.body = body.to_json
      end
    end


    def max_tokens_unsupported?(body)
      s = body.to_s
      s.include?("max_tokens") && (s.include?("max_completion_tokens") || s.include?("not supported") || s.include?("Unsupported parameter"))
    end
  end
end
