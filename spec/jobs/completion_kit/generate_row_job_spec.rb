require "rails_helper"
require "faraday"

RSpec.describe CompletionKit::GenerateRowJob, type: :job do
  let(:run) { create(:completion_kit_run) }
  let(:response) { run.responses.create!(status: "pending", row_index: 0, response_text: nil) }

  before do
    allow_any_instance_of(CompletionKit::Run).to receive(:broadcast_progress)
    allow_any_instance_of(CompletionKit::Run).to receive(:broadcast_response_update)
    allow(CompletionKit::RunCompletionCheckJob).to receive(:perform_later)
  end

  it "calls the LLM client and marks the response succeeded" do
    fake_client = double("client", generate_completion: "the answer", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    described_class.perform_now(run.id, response.id)

    response.reload
    expect(response.status).to eq("succeeded")
    expect(response.response_text).to eq("the answer")
    expect(response.error_class).to be_nil
  end

  it "fills {{answer}} from a dataset whose header row is `question, answer`" do
    prompt = create(:completion_kit_prompt, template: "Q: {{question}} A: {{answer}}")
    dataset = create(:completion_kit_dataset, csv_data: "question, answer\nWhat?,42\n")
    padded_run = create(:completion_kit_run, prompt: prompt, dataset: dataset)
    allow(CompletionKit::ApiConfig).to receive(:valid_for_model?).and_return(true)
    sent = nil
    fake_client = double("client", configured?: true)
    allow(fake_client).to receive(:generate_completion) { |text, **| sent = text }
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    padded_run.send(:execute_start!)

    described_class.perform_now(padded_run.id, padded_run.responses.sole.id)

    expect(sent).to eq("Q: What? A: 42")
  end

  it "fills {{answer}} when retrying a row saved with a padded name" do
    run.prompt.update!(template: "A: {{answer}}")
    response.update!(input_data: { "question" => "What?", " answer" => "42" }.to_json)
    fake_client = double("client", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    expect(fake_client).to receive(:generate_completion).with("A: 42", anything).and_return("ok")

    described_class.perform_now(run.id, response.id)
  end

  it "sends the run's max_tokens so long outputs are not silently truncated" do
    run.update!(max_tokens: 2048)
    fake_client = double("client", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    expect(fake_client).to receive(:generate_completion).with(
      anything, hash_including(max_tokens: 2048, temperature: run.temperature)
    ).and_return("ok")

    described_class.perform_now(run.id, response.id)
  end

  it "omits max_tokens when the run leaves it unset, so the client default applies" do
    fake_client = double("client", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    expect(fake_client).to receive(:generate_completion) { |_prompt, options|
      expect(options).not_to have_key(:max_tokens)
      "ok"
    }

    described_class.perform_now(run.id, response.id)
  end

  it "marks the run as temperature_ignored when the client reports the parameter was dropped" do
    fake_client = double("client", generate_completion: "ok", configured?: true, temperature_dropped?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    described_class.perform_now(run.id, response.id)

    expect(run.reload.temperature_ignored?).to be(true)
  end

  it "treats an Error: text response from the LLM client as a terminal failure" do
    fake_client = double("client", generate_completion: "Error: unexpected character: '<!DOCTYPE' at line 1 column 1", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    described_class.perform_now(run.id, response.id)

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_message).to include("unexpected character")
    expect(response.response_text).to be_nil
  end

  it "stores one fixed message when a custom endpoint answers 200 with a body that is not JSON" do
    allow(Rails.logger).to receive(:warn)
    allow(CompletionKit::ProviderEndpoint).to receive(:resolve).and_return(["93.184.216.34"])
    connection = double("Faraday::Connection", request: nil, adapter: nil, options: Struct.new(:timeout, :open_timeout).new)
    allow(connection).to receive(:post).and_return(instance_double("Faraday::Response", status: 200, success?: true, body: "<html><title>Internal admin</title></html>"))
    allow(Faraday).to receive(:new).and_yield(connection).and_return(connection)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(CompletionKit::OllamaClient.new(api_endpoint: "https://ollama.example.test"))

    described_class.perform_now(run.id, response.id)

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_message).to eq("The endpoint did not return JSON.")
    expect(TransportErrors.leaks?(response.as_json.to_s)).to be(false)
  end

  it "records a provider HTTP error as a clean failed response without paging the error tracker" do
    fake_client = double("client", generate_completion: 'Error: 402 - {"error":{"message":"Insufficient credits"}}', configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    expect(Rails.error).not_to receive(:report)

    described_class.perform_now(run.id, response.id)

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_status).to eq(402)
    expect(response.error_class).to eq("CompletionKit::ProviderError")
    expect(response.error_message).to include("Insufficient credits")
  end

  it "fails a row at once, with a plain message, when the OpenAI account is out of credits" do
    body = { error: { message: "You have no credits remaining.", type: "insufficient_quota", code: "credit_balance_exhausted" } }.to_json
    connection = double("Faraday::Connection", request: nil, adapter: nil, options: Struct.new(:timeout, :open_timeout).new)
    allow(connection).to receive(:post).and_return(instance_double("Faraday::Response", status: 429, success?: false, body: body, headers: {}))
    allow(Faraday).to receive(:new).and_yield(connection).and_return(connection)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(CompletionKit::OpenAiClient.new(api_key: "sk-test"))
    expect(Rails.error).not_to receive(:report)

    expect {
      described_class.perform_now(run.id, response.id)
    }.not_to have_enqueued_job(described_class)

    response.reload
    expect(response.status).to eq("failed")
    expect(response.attempts).to eq(1)
    expect(response.error_status).to eq(429)
    expect(response.error_message).to eq("Your OpenAI account is out of credits or over its spending limit. Check billing with OpenAI, then retry.")
  end

  it "retries a rate-limited row with backoff instead of failing it immediately" do
    fake_client = double("client", configured?: true)
    allow(fake_client).to receive(:generate_completion).and_raise(
      CompletionKit::RateLimitError.new("over budget", provider: "openai", status: 429)
    )
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect {
      described_class.perform_now(run.id, response.id)
    }.to have_enqueued_job(described_class)

    expect(response.reload.status).not_to eq("failed")
  end

  it "records terminal failure once rate-limit retries are exhausted" do
    fake_client = double("client", configured?: true)
    allow(fake_client).to receive(:generate_completion).and_raise(
      CompletionKit::RateLimitError.new("over budget", provider: "openai", status: 429)
    )
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    job = described_class.new(run.id, response.id)
    job.exception_executions = { "[CompletionKit::RateLimitError]" => 4 }

    expect { job.perform_now }.not_to raise_error

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_provider).to eq("openai")
    expect(response.error_status).to eq(429)
    expect(response.error_class).to eq("CompletionKit::RateLimitError")
    expect(response.error_message).to include("over budget")
  end

  it "records terminal failure once connection retries are exhausted" do
    fake_client = double("client", configured?: true)
    allow(fake_client).to receive(:generate_completion).and_raise(Faraday::TimeoutError)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    job = described_class.new(run.id, response.id)
    job.exception_executions = { "[Faraday::TimeoutError, Faraday::ConnectionFailed]" => 4 }

    expect { job.perform_now }.not_to raise_error

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_class).to eq("CompletionKit::EndpointError")
  end

  TransportErrors.samples.each do |label, (error, message)|
    it "stores one fixed message for #{label}" do
      allow(Rails.error).to receive(:report)
      allow(Rails.logger).to receive(:warn)
      fake_client = double("client", configured?: true)
      allow(fake_client).to receive(:generate_completion).and_raise(error)
      allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

      job = described_class.new(run.id, response.id)
      job.exception_executions = { "[Faraday::TimeoutError, Faraday::ConnectionFailed]" => 4 }
      job.perform_now

      response.reload
      expect(response.status).to eq("failed")
      expect(response.error_message).to eq(message)
      expect(response.error_class).to eq("CompletionKit::EndpointError")
      expect(TransportErrors.leaks?(response.as_json.to_s)).to be(false)
      expect(Rails.logger).to have_received(:warn).with(include(error.message))
    end
  end

  it "enqueues a JudgeReviewJob per metric on success" do
    metric = create(:completion_kit_metric)
    CompletionKit::RunMetric.create!(run: run, metric: metric, position: 1)
    run.update_columns(judge_model: "gpt-4.1-mini")

    fake_client = double("client", generate_completion: "ok", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect(CompletionKit::JudgeReviewJob).to receive(:perform_later).with(response.id, metric.id, run.id)

    described_class.perform_now(run.id, response.id)
  end

  context "when the prompt model resolves but the judge model does not" do
    let(:metric) { create(:completion_kit_metric) }

    before do
      allow(CompletionKit::ModelDiscoveryJob).to receive(:perform_later)
      create(:completion_kit_provider_credential, provider: "openai", api_key: "sk-test")
      create(:completion_kit_model, provider: "ollama", model_id: "llama3", status: "retired")
      run.replace_metrics!([metric.id])
      run.update_columns(judge_model: "llama3", status: "running", progress_total: 1)

      generation_client = double("client", generate_completion: "the answer", configured?: true)
      allow(CompletionKit::LlmClient).to receive(:for_model).and_call_original
      allow(CompletionKit::LlmClient).to receive(:for_model).with(run.prompt.llm_model, anything).and_return(generation_client)
      allow(CompletionKit::JudgeReviewJob).to receive(:perform_later) { |*args| CompletionKit::JudgeReviewJob.perform_now(*args) }
      allow(CompletionKit::RunCompletionCheckJob).to receive(:perform_later) { |id| CompletionKit::RunCompletionCheckJob.perform_now(id) }
    end

    it "keeps the generated row succeeded, fails the review with the reason, and finishes the run" do
      expect { described_class.perform_now(run.id, response.id) }.not_to raise_error

      response.reload
      expect(response.status).to eq("succeeded")
      expect(response.response_text).to eq("the answer")
      review = response.reviews.find_by(metric_id: metric.id)
      expect(review.status).to eq("failed")
      expect(review.error_class).to eq("CompletionKit::UnknownModelError")
      expect(review.error_message).to eq(%(No configured provider serves model "llama3"))
      expect(run.reload.status).to eq("completed")
    end
  end

  it "enqueues a CheckReviewJob for each check metric regardless of judge config" do
    check = create(:completion_kit_metric, :check, check_config: { "check_kind" => "valid_json", "target" => "response_text" })
    CompletionKit::RunMetric.create!(run: run, metric: check, position: 1)

    fake_client = double("client", generate_completion: "ok", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect(CompletionKit::CheckReviewJob).to receive(:perform_later).with(response.id, check.id, run.id)
    expect(CompletionKit::JudgeReviewJob).not_to receive(:perform_later)

    described_class.perform_now(run.id, response.id)
  end

  it "enqueues RunCompletionCheckJob at the end" do
    fake_client = double("client", generate_completion: "ok", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect(CompletionKit::RunCompletionCheckJob).to receive(:perform_later).with(run.id)

    described_class.perform_now(run.id, response.id)
  end

  it "parses JSON input_data and substitutes variables" do
    run.prompt.update!(template: "Hello {{name}}")
    response.update!(input_data: '{"name":"world"}')

    fake_client = double("client", generate_completion: "Hi world", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    described_class.perform_now(run.id, response.id)

    response.reload
    expect(response.status).to eq("succeeded")
  end

  it "sends each cell to the model exactly as the dataset holds it" do
    run.prompt.update!(template: "Path {{path}} note {{note}} pattern {{pattern}}")
    response.update!(input_data: { path: "C:\\Users\\1a", note: "{{answer}}", pattern: "(?<x>a)\\k<x>", answer: "42" }.to_json)

    fake_client = double("client", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    expect(fake_client).to receive(:generate_completion)
      .with("Path C:\\Users\\1a note {{answer}} pattern (?<x>a)\\k<x>", anything)
      .and_return("ok")

    described_class.perform_now(run.id, response.id)

    expect(response.reload.status).to eq("succeeded")
  end

  it "treats malformed input_data as an empty hash" do
    response.update!(input_data: "not-json{{{")

    fake_client = double("client", generate_completion: "ok", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect { described_class.perform_now(run.id, response.id) }.not_to raise_error

    response.reload
    expect(response.status).to eq("succeeded")
  end

  it "discards the job when client is not configured" do
    fake_client = double("client", configured?: false, configuration_errors: ["API key missing"])
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect { described_class.perform_now(run.id, response.id) }.not_to raise_error
  end

  it "skips before_perform update when response does not exist" do
    expect { described_class.perform_now(run.id, 0) }.not_to raise_error
  end

  it "records terminal failure for errors without a status method" do
    fake_client = double("client", configured?: true)
    allow(fake_client).to receive(:generate_completion).and_raise(RuntimeError, "something went wrong")
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)

    expect {
      described_class.perform_now(run.id, response.id)
    }.not_to raise_error

    response.reload
    expect(response.status).to eq("failed")
    expect(response.error_status).to be_nil
    expect(response.error_class).to eq("RuntimeError")
  end

  it "does not raise when response_id points at a missing row (Response.find blows up, rescue swallows it)" do
    expect {
      described_class.perform_now(run.id, 0)
    }.not_to raise_error
  end

  it "rate limit wait is 30 seconds times the execution count" do
    expect(described_class.rate_limit_wait(3)).to eq(90)
    expect(described_class.rate_limit_wait(1)).to eq(30)
  end

  it "skips broadcast in before_perform when response has no run" do
    orphan = CompletionKit::Response.new(status: "pending", row_index: 0)
    orphan.run_id = run.id
    orphan.save!(validate: false)
    orphan.update_column(:run_id, nil) rescue nil

    allow(CompletionKit::Response).to receive(:find_by).and_call_original
    allow(CompletionKit::Response).to receive(:find_by).with(id: orphan.id).and_return(orphan)
    allow(orphan).to receive(:run).and_return(nil)
    allow(CompletionKit::Response).to receive(:find).and_return(orphan)
    allow(orphan).to receive(:run).and_return(nil)

    fake_client = double("client", generate_completion: "ok", configured?: true)
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(fake_client)
    allow(orphan).to receive(:update!).and_return(true)
    allow(orphan).to receive(:update_columns).and_return(true)

    expect { described_class.perform_now(run.id, orphan.id) }.not_to raise_error
  end

  it "returns nil from provider_for when response has no run" do
    allow(response).to receive(:run).and_return(nil)
    job = described_class.new
    expect(job.send(:provider_for, response)).to be_nil
  end

  it "concurrency key scopes to the run id" do
    key_proc = described_class.concurrency_key
    expect(key_proc.call(run.id, response.id)).to eq("run:#{run.id}")
  end
end
