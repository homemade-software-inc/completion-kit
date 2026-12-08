require "rails_helper"

RSpec.describe CompletionKit::PromptImprovementService do
  let(:prompt) { create(:completion_kit_prompt, template: "Summarize the latest update", llm_model: "gpt-4.1") }
  let(:run) { create(:completion_kit_run, prompt: prompt) }
  let(:client) { instance_double(CompletionKit::LlmClient) }

  before do
    allow(CompletionKit::LlmClient).to receive(:for_model).and_return(client)
    allow(CompletionKit::ApiConfig).to receive(:for_model).and_return({ api_key: "test" })
  end

  describe "#suggest" do
    it "returns parsed reasoning and suggested template from a well-formed LLM response" do
      resp1 = create(:completion_kit_response, run: run, response_text: "Good output", input_data: '{"text":"hello"}', expected_output: "Expected")
      metric = create(:completion_kit_metric, name: "Clarity")
      create(:completion_kit_review, response: resp1, metric: metric, metric_name: "Clarity", ai_score: 3.0, ai_feedback: "Needs work")

      allow(client).to receive(:generate_completion).and_return(<<~LLM)
        REASONING:
        - The prompt lacks specificity
        - Adding context improves results

        IMPROVED_PROMPT:
        Please summarize the following text concisely: {{text}}
      LLM

      result = described_class.new(run).suggest

      expect(result["reasoning"]).to include("prompt lacks specificity")
      expect(result["suggested_template"]).to include("{{text}}")
      expect(result["original_template"]).to eq("Summarize the latest update")
    end

    it "handles LLM response missing REASONING/IMPROVED_PROMPT sections" do
      create(:completion_kit_response, run: run, response_text: "Output")

      allow(client).to receive(:generate_completion).and_return("Just a plain text response with no sections")

      result = described_class.new(run).suggest

      expect(result["reasoning"]).to eq("No reasoning provided.")
      expect(result["suggested_template"]).to eq("Just a plain text response with no sections")
    end

    it "offers no rewrite when the provider returns an error" do
      allow(client).to receive(:generate_completion).and_return("Error: response incomplete (max_tokens). Increase max_tokens=4096")

      expect(described_class.new(run).suggest["suggested_template"]).to be_nil
    end

    it "renders check reviews as PASS or FAIL, not as an N/5 score" do
      resp = create(:completion_kit_response, run: run, response_text: "Output", input_data: nil, expected_output: nil)
      pass_metric = create(:completion_kit_metric, :check, name: "Valid JSON")
      fail_metric = create(:completion_kit_metric, :check, name: "Has TOKEN")
      create(:completion_kit_review, :check, response: resp, metric: pass_metric, metric_name: "Valid JSON",
             metric_version: CompletionKit::MetricVersion.ensure_current_for(pass_metric), passed: true)
      create(:completion_kit_review, :check, response: resp, metric: fail_metric, metric_name: "Has TOKEN",
             metric_version: CompletionKit::MetricVersion.ensure_current_for(fail_metric), passed: false)

      allow(client).to receive(:generate_completion) do |meta_prompt, **_opts|
        expect(meta_prompt).to include("Valid JSON: PASS")
        expect(meta_prompt).to include("Has TOKEN: FAIL")
        expect(meta_prompt).not_to match(%r{Valid JSON: \d})
        "REASONING:\n- ok\n\nIMPROVED_PROMPT:\nBetter {{text}}"
      end

      described_class.new(run).suggest
    end

    it "includes metric averages and overall score in the meta-prompt" do
      resp1 = create(:completion_kit_response, run: run, response_text: "Output", input_data: nil, expected_output: nil)
      metric = create(:completion_kit_metric, name: "Quality")
      create(:completion_kit_review, response: resp1, metric: metric, metric_name: "Quality", ai_score: 4.5, ai_feedback: "Great")

      allow(client).to receive(:generate_completion) do |meta_prompt, **_opts|
        expect(meta_prompt).to include("Overall Score:")
        expect(meta_prompt).to include("Metric Averages")
        expect(meta_prompt).to include("Quality")
        "REASONING:\n- Good\n\nIMPROVED_PROMPT:\nBetter {{text}}"
      end

      described_class.new(run).suggest
    end
  end
end
