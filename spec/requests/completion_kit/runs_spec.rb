require "rails_helper"

RSpec.describe "CompletionKit runs", type: :request do
  let!(:prompt) { create(:completion_kit_prompt, name: "Prompt A", template: "Static prompt without variables") }
  let(:base_path) { "/completion_kit/runs" }

  def submitted_pairs(html)
    form = Nokogiri::HTML5(html).at_css("form[action^='#{base_path}/']")
    form.css("input, select, textarea").filter_map do |field|
      name = field["name"]
      next if name.blank? || %w[submit button].include?(field["type"])
      next if %w[checkbox radio].include?(field["type"]) && !field.key?("checked")

      value = case field.name
              when "select" then (field.at_css("option[selected]") || field.at_css("option"))["value"].to_s
              when "textarea" then field.text
              else field["value"].to_s
              end
      [name, value]
    end
  end

  def resubmit_edit_form(run, changes)
    get "#{base_path}/#{run.id}/edit"
    pairs = submitted_pairs(response.body).map { |name, value| [name, changes.fetch(name, value)] }
    post "#{base_path}/#{run.id}", params: URI.encode_www_form(pairs), headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
  end

  it "clears a run's metrics when every metric box is unticked on the edit form" do
    metric = create(:completion_kit_metric)
    run = create(:completion_kit_run, prompt: prompt)
    run.replace_metrics!([metric.id])

    get "#{base_path}/#{run.id}/edit"
    pairs = submitted_pairs(response.body).reject { |name, value| name == "run[metric_ids][]" && value.present? }
    post "#{base_path}/#{run.id}", params: URI.encode_www_form(pairs), headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

    expect(run.reload.metrics).to be_empty
  end

  it "renders index, show, new, and edit pages" do
    run = create(:completion_kit_run, prompt: prompt, name: "Run A")

    get base_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Run A")

    get "#{base_path}/#{run.id}"
    expect(response).to have_http_status(:ok)

    get "#{base_path}/new", params: { prompt_id: prompt.id }
    expect(response).to have_http_status(:ok)

    get "#{base_path}/#{run.id}/edit"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Run A")
  end

  it "shows a neutral empty state, not the new-user CTA, when the display scope returns nothing" do
    create(:completion_kit_run, prompt: prompt, name: "Old Run", created_at: 90.days.ago)
    CompletionKit.config.runs_display_scope = -> { where(created_at: 30.days.ago..) }

    get base_path

    expect(response.body).not_to include("Create your first run")
    expect(response.body).to include("No runs to show")
  ensure
    CompletionKit.config.runs_display_scope = nil
  end

  it "still shows the new-user empty state for a genuinely empty workspace" do
    get base_path

    expect(response.body).to include("No runs yet")
    expect(response.body).to include("Create your first run")
  end

  it "filters the index list through a host-configured runs_display_scope" do
    create(:completion_kit_run, prompt: prompt, name: "Recent Run")
    create(:completion_kit_run, prompt: prompt, name: "Old Run", created_at: 90.days.ago)
    CompletionKit.config.runs_display_scope = -> { where(created_at: 30.days.ago..) }

    get base_path

    expect(response.body).to include("Recent Run")
    expect(response.body).not_to include("Old Run")
  ensure
    CompletionKit.config.runs_display_scope = nil
  end

  it "passes the shown (post-scope) runs to the host-configured runs_display_footer_partial as a local" do
    create(:completion_kit_run, prompt: prompt, name: "Recent A")
    create(:completion_kit_run, prompt: prompt, name: "Recent B")
    create(:completion_kit_run, prompt: prompt, name: "Old Run", created_at: 90.days.ago)
    CompletionKit.config.runs_display_scope = -> { where(created_at: 30.days.ago..) }
    CompletionKit.config.runs_display_footer_partial = "spec_host/runs_footer"

    get base_path

    expect(response.body).to include("spec-host-runs-footer: 2 runs in view")
  ensure
    CompletionKit.config.runs_display_footer_partial = nil
    CompletionKit.config.runs_display_scope = nil
  end

  it "excludes runs hidden by runs_display_scope from the compare picker" do
    dataset = create(:completion_kit_dataset)
    anchor = create(:completion_kit_run, prompt: prompt, dataset: dataset, status: "completed")
    create(:completion_kit_run, prompt: prompt, dataset: dataset, name: "Old Candidate", created_at: 90.days.ago, status: "completed")
    CompletionKit.config.runs_display_scope = -> { where(created_at: 30.days.ago..) }

    get "#{base_path}/#{anchor.id}/compare"

    expect(response.body).not_to include("Old Candidate")
  ensure
    CompletionKit.config.runs_display_scope = nil
  end

  it "renders Pass/Fail and a Broke badge for a check that regressed across runs" do
    dataset = create(:completion_kit_dataset, csv_data: "input\nhi\n")
    left = create(:completion_kit_run, prompt: prompt, dataset: dataset, status: "completed")
    right = create(:completion_kit_run, prompt: prompt, dataset: dataset, status: "completed")
    check = create(:completion_kit_metric, :check)
    v1 = CompletionKit::MetricVersion.ensure_current_for(check)
    left_response = create(:completion_kit_response, run: left, input_data: "hi", response_text: '{"ok":1}')
    right_response = create(:completion_kit_response, run: right, input_data: "hi", response_text: "not json")
    create(:completion_kit_review, :check, response: left_response, metric: check, metric_name: check.name, metric_version_id: v1.id, passed: true)
    create(:completion_kit_review, :check, response: right_response, metric: check, metric_name: check.name, metric_version_id: v1.id, passed: false)

    get "#{base_path}/#{left.id}/compare", params: { with: right.id }

    expect(response.body).to include("Pass")
    expect(response.body).to include("Fail")
    expect(response.body).to include("Broke")
  end

  it "pairs a row saved with a padded column name with the same row saved without it" do
    left = create(:completion_kit_run, status: "completed")
    right = create(:completion_kit_run, status: "completed")
    left_response = create(:completion_kit_response, run: left, input_data: { "q" => "What?", " notes" => "hi" }.to_json)
    right_response = create(:completion_kit_response, run: right, input_data: { "q" => "What?", "notes" => "hi" }.to_json)

    get "#{base_path}/#{left.id}/compare", params: { with: right.id }
    expect(response.body).not_to include("No matching response")

    allow(CompletionKit.config).to receive(:api_token).and_return("test-token")
    get "/completion_kit/api/v1/runs/#{left.id}/compare", params: { with: right.id }, headers: { "Authorization" => "Bearer test-token" }
    expect(response.parsed_body["rows"].sole).to include("left_response_id" => left_response.id, "right_response_id" => right_response.id)
  end

  it "renders placeholders for a one-sided check row in compare" do
    dataset = create(:completion_kit_dataset, csv_data: "input\nhi\n")
    left = create(:completion_kit_run, prompt: prompt, dataset: dataset, status: "completed")
    right = create(:completion_kit_run, prompt: prompt, dataset: dataset, status: "completed")
    check = create(:completion_kit_metric, :check)
    v1 = CompletionKit::MetricVersion.ensure_current_for(check)
    left_response = create(:completion_kit_response, run: left, input_data: "hi", response_text: "x")
    create(:completion_kit_response, run: right, input_data: "hi", response_text: "y")
    create(:completion_kit_review, :check, response: left_response, metric: check, metric_name: check.name, metric_version_id: v1.id, passed: true)

    get "#{base_path}/#{left.id}/compare", params: { with: right.id }

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Pass")
  end

  it "does not seed new-run tags from a run hidden by runs_display_scope" do
    create(:completion_kit_run, prompt: prompt, created_at: 90.days.ago, tag_names: ["stale"])
    CompletionKit.config.runs_display_scope = -> { where(created_at: 30.days.ago..) }

    get "#{base_path}/new", params: { prompt_id: prompt.id }

    expect(response.body).not_to match(/value="stale"[^>]*\bchecked\b/)
  ensure
    CompletionKit.config.runs_display_scope = nil
  end

  it "renders the new-run form with no prompt preselected" do
    get "#{base_path}/new"
    expect(response).to have_http_status(:ok)
  end

  it "surfaces the answer-key column field and marks metrics that grade against expected" do
    create(:completion_kit_metric, :check, name: "VIN match",
      check_config: { "check_kind" => "equals", "target" => "response_text", "compare_to" => "expected" })
    create(:completion_kit_metric, name: "Helpfulness")

    get "#{base_path}/new"

    expect(response.body).to include('id="run_expected_column"')
    expect(response.body).to include("Answer-key column")
    expect(response.body).to include('data-compare-expected="1"')
    expect(response.body).to include('data-compare-expected="0"')
  end

  it "asks for a judge model only when a selected metric needs one" do
    judge = create(:completion_kit_metric, name: "Helpfulness")
    check = create(:completion_kit_metric, :check, name: "Shape")

    get "#{base_path}/new"

    page = Nokogiri::HTML5(response.body)
    expect(page.at_css("#run_metric_#{judge.id}").ancestors("label").first["data-needs-judge"]).to eq("1")
    expect(page.at_css("#run_metric_#{check.id}").ancestors("label").first["data-needs-judge"]).to eq("0")
    script = CompletionKit::Engine.root.join("app/assets/javascripts/completion_kit/application.js").read
    expect(script).to include("var metricsUnpaired = judgeListed && !judge && judgedMetrics.length > 0;")
    expect(script).to include("Checks need no judge, so this run will not use it.")
  end

  it "skips the empty metrics-hint placeholder when there are no metrics" do
    get "#{base_path}/new"
    expect(response.body).not_to include('id="metrics-hint"')
    expect(response.body).to include("No metrics yet")
  end

  it "still renders the metrics-hint placeholder when there are metrics (the JS populates it)" do
    create(:completion_kit_metric)
    get "#{base_path}/new"
    expect(response.body).to include('id="metrics-hint"')
  end

  it "renders the new-run form when the prompt has no prior runs" do
    fresh = create(:completion_kit_prompt, name: "Untouched Prompt")
    get "#{base_path}/new", params: { prompt_id: fresh.id }
    expect(response).to have_http_status(:ok)
  end

  it "inherits tags from the most recent run of the prompt family on the new-run form" do
    create(:completion_kit_run, prompt: prompt, tag_names: ["real estate", "priority"])

    get "#{base_path}/new", params: { prompt_id: prompt.id }

    expect(response).to have_http_status(:ok)
    expect(response.body).to match(/<input(?=[^>]*name="run\[tag_names\]\[\]")(?=[^>]*value="real estate")(?=[^>]*\bchecked\b)/)
    expect(response.body).to match(/<input(?=[^>]*name="run\[tag_names\]\[\]")(?=[^>]*value="priority")(?=[^>]*\bchecked\b)/)
  end

  it "paginates the responses table for a large (gradable) run and clamps out-of-range pages" do
    run = create(:completion_kit_run, prompt: prompt, name: "Big Run", status: "completed")
    now = Time.current
    attrs = (0...101).map { |i| { run_id: run.id, status: "succeeded", row_index: i, response_text: "row #{i}", attempts: 0, created_at: now, updated_at: now } }
    CompletionKit::Response.insert_all(attrs)
    allow_any_instance_of(CompletionKit::Run).to receive(:gradable?).and_return(true)

    get "#{base_path}/#{run.id}"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Page 1 of 2")
    expect(response.body).to include("101 responses")

    get "#{base_path}/#{run.id}", params: { page: 2 }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Page 2 of 2")

    get "#{base_path}/#{run.id}", params: { page: 999 }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Page 2 of 2")

    get "#{base_path}/#{run.id}", params: { page: ["1"] }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Page 1 of 2")
  end

  it "renders the responses table without a per-row query (no N+1 on fully_reviewed?)" do
    metric = create(:completion_kit_metric)
    build_run = ->(row_count) do
      run = create(:completion_kit_run, prompt: prompt, status: "completed")
      run.replace_metrics!([metric.id])
      row_count.times do |i|
        resp = create(:completion_kit_response, run: run, status: "succeeded", row_index: i, response_text: "body #{i}")
        create(:completion_kit_review, response: resp, metric: metric, metric_name: "Quality", status: "succeeded", ai_score: 4.0)
      end
      run
    end
    small = build_run.call(2)
    large = build_run.call(8)

    query_count = ->(run) do
      count = 0
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*args|
        payload = ActiveSupport::Notifications::Event.new(*args).payload
        count += 1 unless payload[:name].to_s.match?(/SCHEMA|TRANSACTION/) || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|SAVEPOINT|RELEASE)/i)
      end
      get "#{base_path}/#{run.id}"
      ActiveSupport::Notifications.unsubscribe(sub)
      count
    end

    large_count = query_count.call(large)
    small_count = query_count.call(small)
    expect(response).to have_http_status(:ok)
    expect(large_count).to eq(small_count)
  end

  it "renders the runs index in a bounded number of queries as runs grow (no per-run summary N+1)" do
    metric = create(:completion_kit_metric)
    check = create(:completion_kit_metric, :check)
    add_run = ->(k) do
      run = create(:completion_kit_run, prompt: prompt, status: "completed", name: "Run #{k}")
      run.replace_metrics!([metric.id, check.id])
      3.times do |i|
        resp = create(:completion_kit_response, run: run, status: "succeeded", row_index: i, response_text: "b#{i}")
        create(:completion_kit_review, response: resp, metric: metric, metric_name: "Quality", ai_score: 4.0)
        create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: i.even?)
      end
    end

    index_queries = -> do
      count = 0
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*args|
        payload = ActiveSupport::Notifications::Event.new(*args).payload
        count += 1 unless payload[:name].to_s.match?(/SCHEMA|TRANSACTION/) || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|SAVEPOINT|RELEASE)/i)
      end
      get base_path
      ActiveSupport::Notifications.unsubscribe(sub)
      count
    end

    2.times { |k| add_run.call(k) }
    small = index_queries.call
    4.times { |k| add_run.call(k + 2) }
    large = index_queries.call

    expect(response).to have_http_status(:ok)
    expect(large).to eq(small)
  end

  it "sorts responses by rubric score when the run is gradable" do
    run = create(:completion_kit_run, prompt: prompt, name: "Run A")
    r1 = create(:completion_kit_response, run: run)
    r2 = create(:completion_kit_response, run: run)
    create(:completion_kit_review, response: r1, ai_score: 4.0)
    create(:completion_kit_review, response: r2, ai_score: 2.0)

    allow_any_instance_of(CompletionKit::Run).to receive(:gradable?).and_return(true)

    get "#{base_path}/#{run.id}", params: { sort: "score_asc" }
    expect(response).to have_http_status(:ok)

    get "#{base_path}/#{run.id}", params: { sort: "score_desc" }
    expect(response).to have_http_status(:ok)
  end

  it "surfaces responses with failed checks first in the composite worst-first order" do
    check = create(:completion_kit_metric, :check)
    run = create(:completion_kit_run, prompt: prompt, name: "Check run")
    run.replace_metrics!([check.id])
    clean = create(:completion_kit_response, run: run, response_text: "ok one")
    broken = create(:completion_kit_response, run: run, response_text: "ok two")
    create(:completion_kit_review, :check, response: clean, metric: check, metric_name: check.name, passed: true)
    create(:completion_kit_review, :check, response: broken, metric: check, metric_name: check.name, passed: false)

    get "#{base_path}/#{run.id}", params: { sort: "score_asc" }

    expect(response).to have_http_status(:ok)
    expect(response.body.index("response_#{broken.id}")).to be < response.body.index("response_#{clean.id}")
  end

  it "orders responses by id when the run is not gradable" do
    run = create(:completion_kit_run, prompt: prompt, name: "Run A")
    create(:completion_kit_response, run: run)

    allow_any_instance_of(CompletionKit::Run).to receive(:gradable?).and_return(false)

    get "#{base_path}/#{run.id}"
    expect(response).to have_http_status(:ok)
  end

  it "renders check pass-rate pips and a pass-rate badge on the index for a mixed run" do
    llm = create(:completion_kit_metric, name: "Quality")
    check = create(:completion_kit_metric, :check, name: "Valid JSON")
    run = create(:completion_kit_run, prompt: prompt, name: "Mixed index run")
    run.replace_metrics!([llm.id, check.id])
    resp = create(:completion_kit_response, run: run)
    create(:completion_kit_review, response: resp, metric: llm, metric_name: "Quality", ai_score: 4.0)
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: true)

    get base_path

    expect(response.body).to include("Mixed index run")
    expect(response.body).to include("Valid JSON")
    expect(response.body).to include("100%")
  end

  it "renders only a pass-rate badge on the index for a check-only run" do
    check = create(:completion_kit_metric, :check, name: "JSON only")
    run = create(:completion_kit_run, prompt: prompt, name: "Checks only index")
    run.replace_metrics!([check.id])
    resp = create(:completion_kit_response, run: run)
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "JSON only", passed: false)

    get base_path

    expect(response.body).to include("Checks only index")
    expect(response.body).to include("0%")
  end

  it "renders check pips, a pass-rate fraction, and grading cells on the run page for a mixed run" do
    llm = create(:completion_kit_metric, name: "Quality")
    check = create(:completion_kit_metric, :check, name: "Valid JSON")
    run = create(:completion_kit_run, prompt: prompt, name: "Mixed show", status: "completed", progress_total: 1)
    run.replace_metrics!([llm.id, check.id])
    resp = create(:completion_kit_response, run: run, status: "succeeded", response_text: "ok")
    create(:completion_kit_review, response: resp, metric: llm, metric_name: "Quality", ai_score: 4.0)
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: true)

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Pass")
    expect(response.body).to include("1/1")
    expect(response.body).to include(">Checks passed</p>")
    expect(response.body).to include(">Avg score</p>")
  end

  it "lets a run's judge average and checks chip wrap inside the runs list score cell" do
    llm = create(:completion_kit_metric, name: "Quality")
    check = create(:completion_kit_metric, :check, name: "Valid JSON")
    run = create(:completion_kit_run, prompt: prompt, name: "Mixed list", status: "completed", progress_total: 1)
    run.replace_metrics!([llm.id, check.id])
    resp = create(:completion_kit_response, run: run, status: "succeeded", response_text: "ok")
    create(:completion_kit_review, response: resp, metric: llm, metric_name: "Quality", ai_score: 4.0)
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: true)

    get base_path

    cell = Nokogiri::HTML5(response.body).css(".ck-runs-table tbody tr").find { |row| row.text.include?("Mixed list") }.css("td")[3]
    expect(cell.css("> .ck-chip-row > .ck-badge").map { |badge| badge.text.strip }).to eq(%w[4.0 100%])
  end

  it "renders a Fail pip and a fraction on the run page for a failing check response" do
    check = create(:completion_kit_metric, :check, name: "Valid JSON")
    run = create(:completion_kit_run, prompt: prompt, name: "Failing show", status: "completed", progress_total: 1)
    run.replace_metrics!([check.id])
    resp = create(:completion_kit_response, run: run, status: "succeeded", response_text: "ok")
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: false)

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Fail")
    expect(response.body).to include("0/1")
  end

  it "shows the judge avg cell and hides the checks cell on an llm-only run status panel" do
    llm = create(:completion_kit_metric, name: "Quality")
    run = create(:completion_kit_run, prompt: prompt, name: "LLM panel", status: "completed", progress_total: 1, judge_model: "gpt-4o")
    run.replace_metrics!([llm.id])
    resp = create(:completion_kit_response, run: run, status: "succeeded", response_text: "ok")
    create(:completion_kit_review, response: resp, metric: llm, metric_name: "Quality", ai_score: 4.0)

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include(">Avg score</p>")
    expect(response.body).not_to include(">Checks passed</p>")
  end

  it "shows a pending pip, an em-dash checks cell, and no judge avg cell for a check-only run still grading" do
    check = create(:completion_kit_metric, :check, name: "Valid JSON")
    run = create(:completion_kit_run, prompt: prompt, name: "Checks grading", status: "running", progress_total: 1)
    run.replace_metrics!([check.id])
    resp = create(:completion_kit_response, run: run, status: "succeeded", response_text: "ok")
    create(:completion_kit_review, :check, response: resp, metric: check, metric_name: "Valid JSON", passed: nil, status: "pending")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("ck-metric-pip--pending")
    expect(response.body).to include(">Checks passed</p>")
    expect(response.body).not_to include(">Avg score</p>")
  end

  it "renders the show page with pending, retrying, and failed response rows" do
    run = create(:completion_kit_run, prompt: prompt, status: "running")
    create(:completion_kit_response, :pending, run: run)
    create(:completion_kit_response, :retrying, run: run)
    create(:completion_kit_response, :failed, run: run)

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Queued")
    expect(response.body).to include("Retrying")
    expect(response.body).to include("ck-chip--retry")
  end

  it "renders a failed response row with provider error details" do
    run = create(:completion_kit_run, prompt: prompt)
    create(:completion_kit_response, :failed, run: run, error_provider: "openai", error_status: 429, error_message: "Rate limit exceeded")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Openai")
    expect(response.body).to include("429")
    expect(response.body).to include("Rate limit exceeded")
  end

  it "renders succeeded response with judging chip when run is still running and a judge is configured" do
    metric = create(:completion_kit_metric)
    run = create(:completion_kit_run, prompt: prompt, status: "running")
    run.replace_metrics!([metric.id])
    create(:completion_kit_response, run: run, status: "succeeded", response_text: "Output text")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Judging")
  end

  it "renders Done chip on succeeded responses when the run has no judge configured" do
    run = create(:completion_kit_run, prompt: prompt, status: "completed")
    create(:completion_kit_response, run: run, status: "succeeded", response_text: "Output text")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Done")
  end

  it "marks the row failed instead of Done when a review failed on a succeeded response" do
    metric = create(:completion_kit_metric)
    run = create(:completion_kit_run, prompt: prompt, status: "completed")
    run.replace_metrics!([metric.id])
    row = create(:completion_kit_response, run: run, status: "succeeded", response_text: "Output text")
    version = CompletionKit::MetricVersion.ensure_current_for(metric)
    row.reviews.create!(metric: metric, metric_name: metric.name, metric_version_id: version.id, status: "failed", error_message: "timeout")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("ck-chip ck-chip--danger\">Failed</span>")
    expect(response.body).not_to include(">Done<")
  end

  it "offers to retry scoring, not generation, when only a review failed" do
    metric = create(:completion_kit_metric)
    run = create(:completion_kit_run, prompt: prompt, status: "completed", judge_model: "gpt-4o", progress_total: 1, progress_current: 1)
    run.replace_metrics!([metric.id])
    row = create(:completion_kit_response, run: run, status: "succeeded", response_text: "Output text")
    version = CompletionKit::MetricVersion.ensure_current_for(metric)
    row.reviews.create!(metric: metric, metric_name: metric.name, metric_version_id: version.id, status: "failed", error_message: "timeout")

    get "#{base_path}/#{run.id}"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Retry scoring on 1 response")
    expect(response.body).to include("ck-button ck-button--secondary")
  end

  it "creates a run with valid params" do
    dataset = create(:completion_kit_dataset)

    expect do
      post base_path, params: { run: { prompt_id: prompt.id, dataset_id: dataset.id } }
    end.to change(CompletionKit::Run, :count).by(1)

    expect(response).to redirect_to(%r{/completion_kit/runs/\d+})
  end

  it "creates a judge-only run with no prompt and an output_column" do
    dataset = create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n")

    expect do
      post base_path, params: { run: { name: "Judge baseline", dataset_id: dataset.id, output_column: "actual_output" } }
    end.to change(CompletionKit::Run, :count).by(1)

    run = CompletionKit::Run.order(:id).last
    expect(run.prompt_id).to be_nil
    expect(run.output_column).to eq("actual_output")
    expect(run).to be_judge_only
  end

  it "persists an expected_column answer-key override from the form" do
    prompt = create(:completion_kit_prompt, template: "Static")
    dataset = create(:completion_kit_dataset, csv_data: "input,true_vin\nhi,X1\n")

    post base_path, params: { run: { name: "Ground truth", prompt_id: prompt.id, dataset_id: dataset.id, expected_column: "true_vin" } }

    expect(CompletionKit::Run.order(:id).last.expected_column).to eq("true_vin")
  end

  it "rejects a run whose expected_column is not a dataset column" do
    prompt = create(:completion_kit_prompt, template: "Static")
    dataset = create(:completion_kit_dataset, csv_data: "input,true_vin\nhi,X1\n")

    expect do
      post base_path, params: { run: { name: "Bad key", prompt_id: prompt.id, dataset_id: dataset.id, expected_column: "gold" } }
    end.not_to change(CompletionKit::Run, :count)
    expect(response.body).to include("is not a column")
  end

  it "rejects a judge-only run when the dataset lacks the output_column" do
    dataset = create(:completion_kit_dataset, csv_data: "input,response\nhi,hello\n")

    post base_path, params: { run: { name: "Bad column", dataset_id: dataset.id, output_column: "actual_output" } }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("is not a column on dataset")
  end

  it "creates a run with metric_ids" do
    metric = create(:completion_kit_metric)

    expect do
      post base_path, params: { run: { prompt_id: prompt.id, metric_ids: [metric.id] } }
    end.to change(CompletionKit::Run, :count).by(1)

    run = CompletionKit::Run.last
    expect(run.metric_ids).to eq([metric.id])
    expect(response).to redirect_to(%r{/completion_kit/runs/\d+})
  end

  it "renders new when create is invalid" do
    post base_path, params: { run: { prompt_id: nil } }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("prevented this run from being saved")
  end

  describe "the Score existing outputs option" do
    let(:scoring_dataset) { create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n") }

    def judge_only_box
      Nokogiri::HTML5(response.body).at_css("input[type='checkbox'][name='run[judge_only]']")
    end

    it "drops a submitted prompt when ticked, so the run scores the dataset column" do
      post base_path, params: { run: { name: "Scored", judge_only: "1", prompt_id: prompt.id, dataset_id: scoring_dataset.id, output_column: "actual_output" } }

      run = CompletionKit::Run.order(:id).last
      expect(response).to redirect_to("#{base_path}/#{run.id}")
      expect(run.prompt_id).to be_nil
      expect(run).to be_judge_only
    end

    it "forks a run with results into a scoring-only run when ticked on edit" do
      run = create(:completion_kit_run, prompt: prompt, dataset: scoring_dataset, output_column: "actual_output", name: "Generated")
      run.responses.create!(response_text: "Some output")

      expect do
        patch "#{base_path}/#{run.id}", params: { run: { name: "Generated", judge_only: "1", prompt_id: prompt.id, dataset_id: scoring_dataset.id, output_column: "actual_output" } }
      end.to change(CompletionKit::Run, :count).by(1)

      fork = CompletionKit::Run.order(:id).last
      expect(fork.prompt_id).to be_nil
      expect(run.reload.prompt_id).to eq(prompt.id)
    end

    it "keeps the box ticked when a ticked create fails" do
      bare_dataset = create(:completion_kit_dataset, csv_data: "input,response\nhi,hello\n")

      post base_path, params: { run: { name: "Bad column", judge_only: "1", prompt_id: "", dataset_id: bare_dataset.id, output_column: "actual_output" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(judge_only_box.key?("checked")).to be(true)
    end

    it "leaves the box unticked when an unticked create fails" do
      post base_path, params: { run: { prompt_id: "" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(judge_only_box.key?("checked")).to be(false)
    end

    it "carries a judge hint for scoring existing outputs beside the one for generating" do
      get "#{base_path}/new"

      expect(Nokogiri::HTML5(response.body).at_css("#run_judge_only")).to be_present
      script = CompletionKit::Engine.root.join("app/assets/javascripts/completion_kit/application.js").read
      expect(script).to include("judgeOnly ? 'Existing outputs will be judged automatically.' : 'Responses will be generated then judged automatically.'")
    end

    context "when the host app raises on unpermitted parameters" do
      around do |example|
        original = ActionController::Parameters.action_on_unpermitted_parameters
        ActionController::Parameters.action_on_unpermitted_parameters = :raise
        example.run
      ensure
        ActionController::Parameters.action_on_unpermitted_parameters = original
      end

      it "creates a scoring-only run when ticked" do
        post base_path, params: { run: { name: "Scored", judge_only: "1", prompt_id: "", dataset_id: scoring_dataset.id, output_column: "actual_output", expected_column: "", max_tokens: "", judge_model: "", tag_names: [""] } }

        run = CompletionKit::Run.order(:id).last
        expect(response).to redirect_to("#{base_path}/#{run.id}")
        expect(run).to be_judge_only
      end

      it "saves an edit of a scoring-only run with the box still ticked" do
        run = create(:completion_kit_run, prompt: nil, dataset: scoring_dataset, output_column: "actual_output", name: "Scored")

        patch "#{base_path}/#{run.id}", params: { run: { name: "Renamed", judge_only: "1", prompt_id: "", dataset_id: scoring_dataset.id, output_column: "actual_output" } }

        expect(response).to redirect_to("#{base_path}/#{run.id}")
        expect(run.reload.name).to eq("Renamed")
      end

      it "saves the edit form of a scoring-only run exactly as the browser submits it" do
        run = create(:completion_kit_run, prompt: nil, dataset: scoring_dataset, output_column: "actual_output", name: "Scored")
        run.replace_metrics!([create(:completion_kit_metric).id])

        resubmit_edit_form(run, "run[name]" => "Renamed")

        expect(response).to redirect_to("#{base_path}/#{run.id}")
        expect(run.reload.name).to eq("Renamed")
        expect(run).to be_judge_only
      end
    end
  end

  describe "the judge model select" do
    let(:dataset) { create(:completion_kit_dataset) }

    def judge_select
      Nokogiri::HTML5(response.body).at_css("select#run_judge_model")
    end

    def selected_judge
      option = judge_select.at_css("option[selected]")
      [option.text, option["value"]]
    end

    def judge_error
      Nokogiri::HTML5(response.body).at_css("#run_judge_model_error")
    end

    it "keeps a rejected judge selected, marked unavailable, with the error beside the select on create" do
      post base_path, params: { run: { prompt_id: prompt.id, dataset_id: dataset.id, judge_model: "ollama/llama3" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(selected_judge).to eq(["ollama/llama3 (unavailable)", "ollama/llama3"])
      expect(judge_error.text).to eq(%("ollama/llama3" is not served by any configured provider))
      expect(judge_select["aria-invalid"]).to eq("true")
      expect(judge_select["aria-describedby"]).to eq("run_judge_model_error")
    end

    it "keeps a rejected judge selected with the error beside the select when forking a run with results" do
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, judge_model: "gpt-4.1-mini")
      run.responses.create!(response_text: "Some output")

      patch "#{base_path}/#{run.id}", params: { run: { judge_model: "ollama/llama3" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(selected_judge).to eq(["ollama/llama3 (unavailable)", "ollama/llama3"])
      expect(judge_error).to be_present
      expect(run.reload.judge_model).to eq("gpt-4.1-mini")
    end

    it "shows the current judge as unavailable when it has no model row, and a save keeps it" do
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, name: "Legacy judge")
      run.update_columns(judge_model: "legacy-judge")

      get "#{base_path}/#{run.id}/edit"

      expect(selected_judge).to eq(["legacy-judge (unavailable)", "legacy-judge"])
      expect(judge_error).to be_nil
      expect(judge_select.key?("aria-invalid")).to be(false)

      patch "#{base_path}/#{run.id}", params: { run: { name: "Renamed", prompt_id: prompt.id, dataset_id: dataset.id, judge_model: "legacy-judge" } }

      expect(response).to redirect_to("#{base_path}/#{run.id}")
      expect(run.reload.judge_model).to eq("legacy-judge")
      expect(run.name).to eq("Renamed")
    end
  end

  describe "saving the edit form exactly as the browser submits it" do
    let(:dataset) { create(:completion_kit_dataset) }

    it "renames a run with results in place, keeping a judge that has no model row" do
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, name: "Legacy judge")
      run.update_columns(judge_model: "legacy-judge", output_column: nil)
      run.responses.create!(response_text: "Some output")

      expect { resubmit_edit_form(run, "run[name]" => "Renamed") }.not_to change(CompletionKit::Run, :count)

      expect(response).to redirect_to("#{base_path}/#{run.id}")
      expect(run.reload.name).to eq("Renamed")
      expect(run.judge_model).to eq("legacy-judge")
    end

    it "still forks a run with results when a scoring-only run's output column changes" do
      scoring = create(:completion_kit_dataset, csv_data: "input,actual_output,other_output\nhi,hello,hey\n")
      run = create(:completion_kit_run, prompt: nil, dataset: scoring, output_column: "actual_output", name: "Scored")
      run.responses.create!(response_text: "hello")

      expect { resubmit_edit_form(run, "run[output_column]" => "other_output") }.to change(CompletionKit::Run, :count).by(1)

      expect(CompletionKit::Run.order(:id).last.output_column).to eq("other_output")
      expect(run.reload.output_column).to eq("actual_output")
    end

    it "keeps the judge when no judge models are listed" do
      metric = create(:completion_kit_metric)
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, judge_model: "gpt-4.1-mini", name: "Hidden judge", selected_metric_ids: [metric.id])
      CompletionKit::Model.update_all(supports_judging: false)

      resubmit_edit_form(run, "run[name]" => "Renamed")

      expect(response).to redirect_to("#{base_path}/#{run.id}")
      expect(run.reload.name).to eq("Renamed")
      expect(run.judge_model).to eq("gpt-4.1-mini")
      expect(run.metric_ids).to eq([metric.id])
    end

    it "keeps a hidden judge on a run with no metrics" do
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, judge_model: "gpt-4.1-mini", name: "Hidden judge")
      CompletionKit::Model.update_all(supports_judging: false)

      get "#{base_path}/#{run.id}/edit"
      judge = Nokogiri::HTML5(response.body).at_css("input[type='hidden']#run_judge_model")
      expect(judge["value"]).to eq("gpt-4.1-mini")

      resubmit_edit_form(run, "run[name]" => "Renamed")

      expect(response).to redirect_to("#{base_path}/#{run.id}")
      expect(run.reload.name).to eq("Renamed")
      expect(run.judge_model).to eq("gpt-4.1-mini")
      expect(run.metric_ids).to be_empty
    end

    it "submits no judge from the new run form when no judge models are listed" do
      CompletionKit::Model.update_all(supports_judging: false)

      get "#{base_path}/new"

      judge = Nokogiri::HTML5(response.body).at_css("input[type='hidden']#run_judge_model")
      expect(judge["name"]).to eq("run[judge_model]")
      expect(judge["value"].to_s).to eq("")
    end

    it "forks a run with results onto another dataset, keeping a judge that has no model row" do
      other = create(:completion_kit_dataset, name: "Other")
      run = create(:completion_kit_run, prompt: prompt, dataset: dataset, name: "Legacy judge")
      run.update_columns(judge_model: "legacy-judge")
      run.responses.create!(response_text: "Some output")

      expect { resubmit_edit_form(run, "run[dataset_id]" => other.id.to_s) }.to change(CompletionKit::Run, :count).by(1)

      fork = CompletionKit::Run.order(:id).last
      expect(response).to redirect_to("#{base_path}/#{fork.id}")
      expect([fork.dataset_id, fork.judge_model]).to eq([other.id, "legacy-judge"])
      expect(run.reload.dataset_id).to eq(dataset.id)
    end
  end

  describe "metric choices on a failed save" do
    let!(:saved_metric) { create(:completion_kit_metric, name: "Saved") }
    let!(:chosen_metric) { create(:completion_kit_metric, name: "Chosen") }

    def ticked_metric_ids
      Nokogiri::HTML5(response.body).css("input[name='run[metric_ids][]'][checked]").map { |box| box["value"].to_i }
    end

    it "keeps the chosen metrics ticked when create fails" do
      post base_path, params: { run: { prompt_id: prompt.id, judge_temperature: 5, metric_ids: [chosen_metric.id] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(ticked_metric_ids).to eq([chosen_metric.id])
    end

    it "keeps the chosen metrics ticked when an in-place update fails" do
      run = create(:completion_kit_run, prompt: prompt)
      run.replace_metrics!([saved_metric.id])

      patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id, judge_temperature: 5, metric_ids: [chosen_metric.id] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(ticked_metric_ids).to eq([chosen_metric.id])
      expect(run.reload.metric_ids).to eq([saved_metric.id])
    end

    it "keeps the chosen metrics ticked when forking a run with results fails" do
      run = create(:completion_kit_run, prompt: prompt)
      run.replace_metrics!([saved_metric.id])
      run.responses.create!(response_text: "Some output")

      expect do
        patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id, judge_temperature: 5, metric_ids: [chosen_metric.id] } }
      end.not_to change(CompletionKit::Run, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(ticked_metric_ids).to eq([chosen_metric.id])
      expect(run.reload.metric_ids).to eq([saved_metric.id])
    end
  end

  describe "with prompts and datasets from another tenant" do
    let!(:foreign_prompt) { create(:completion_kit_prompt, template: "Static prompt") }
    let!(:foreign_dataset) { create(:completion_kit_dataset) }

    before { hide_outside_tenant(foreign_prompt, foreign_dataset) }

    it "refuses to create a run on another tenant's prompt" do
      scoring = create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n")

      expect do
        post base_path, params: { run: { name: "Cross", prompt_id: foreign_prompt.id, dataset_id: scoring.id } }
      end.not_to change { CompletionKit::Run.unscoped.count }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Prompt not found")
    end

    it "refuses to create a run on another tenant's dataset" do
      expect do
        post base_path, params: { run: { name: "Cross", prompt_id: prompt.id, dataset_id: foreign_dataset.id } }
      end.not_to change { CompletionKit::Run.unscoped.count }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Dataset not found")
    end

    it "refuses to move a run onto another tenant's dataset in place" do
      run = create(:completion_kit_run, prompt: prompt, name: "Mine")
      original_dataset_id = run.dataset_id

      patch "#{base_path}/#{run.id}", params: { run: { name: "Mine", prompt_id: prompt.id, dataset_id: foreign_dataset.id } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Dataset not found")
      expect(run.reload.dataset_id).to eq(original_dataset_id)
    end

    it "refuses to fork a run with results onto another tenant's prompt" do
      scoring = create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n")
      run = create(:completion_kit_run, prompt: prompt, dataset: scoring, name: "Mine")
      run.responses.create!(response_text: "Some output")

      expect do
        patch "#{base_path}/#{run.id}", params: { run: { name: "Mine", prompt_id: foreign_prompt.id, dataset_id: run.dataset_id } }
      end.not_to change { CompletionKit::Run.unscoped.count }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Prompt not found")
    end

    it "sends a rerun of a run on another tenant's prompt back with an alert" do
      scoring = create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n")
      reset_tenant_scope
      legacy = create(:completion_kit_run, prompt: foreign_prompt, dataset: scoring, status: "completed")
      hide_outside_tenant(foreign_prompt, foreign_dataset)

      expect do
        post "#{base_path}/#{legacy.id}/rerun"
      end.not_to change { CompletionKit::Run.unscoped.count }

      expect(response).to redirect_to("/completion_kit/runs/#{legacy.id}")
      expect(flash[:alert]).to eq("This run can't be rerun. Prompt not found.")
    end
  end

  describe "with metrics from another tenant" do
    let(:own_metric) { create(:completion_kit_metric, name: "Own") }
    let!(:foreign_metric) { create(:completion_kit_metric, name: "Foreign") }

    before { hide_outside_tenant(foreign_metric) }

    it "refuses to create a run on another tenant's metric and writes nothing" do
      expect do
        post base_path, params: { run: { name: "Cross", prompt_id: prompt.id, metric_ids: [own_metric.id, foreign_metric.id] } }
      end.not_to change { [CompletionKit::Run.unscoped.count, CompletionKit::RunMetric.unscoped.count] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(Nokogiri::HTML5(response.body).text).to include("Metrics include one that isn't available")
    end

    it "refuses to swap a run's metrics for another tenant's in place" do
      run = create(:completion_kit_run, prompt: prompt, name: "Mine")
      run.replace_metrics!([own_metric.id])

      patch "#{base_path}/#{run.id}", params: { run: { name: "Mine", metric_ids: [foreign_metric.id] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(Nokogiri::HTML5(response.body).text).to include("Metrics include one that isn't available")
      expect(run.run_metrics.pluck(:metric_id)).to eq([own_metric.id])
    end

    it "refuses to fork a run with results onto another tenant's metric" do
      run = create(:completion_kit_run, prompt: prompt, name: "Mine", judge_model: "gpt-4.1")
      run.replace_metrics!([own_metric.id])
      run.responses.create!(response_text: "Some output")

      expect do
        patch "#{base_path}/#{run.id}", params: { run: { name: "Mine", judge_model: "gpt-4.1-mini", metric_ids: [foreign_metric.id] } }
      end.not_to change { [CompletionKit::Run.unscoped.count, CompletionKit::RunMetric.unscoped.count] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(Nokogiri::HTML5(response.body).text).to include("Metrics include one that isn't available")
    end

    it "sends a rerun of a run carrying another tenant's metric back with an alert" do
      reset_tenant_scope
      create(:completion_kit_provider_credential)
      legacy = create(:completion_kit_run, prompt: prompt, status: "completed")
      legacy.replace_metrics!([foreign_metric.id])
      hide_outside_tenant(foreign_metric)

      expect do
        post "#{base_path}/#{legacy.id}/rerun"
      end.not_to change { CompletionKit::Run.unscoped.count }

      expect(response).to redirect_to("/completion_kit/runs/#{legacy.id}")
      expect(flash[:alert]).to eq("This run can't be rerun. Metrics include one that isn't available.")
    end
  end

  it "updates a run with valid params" do
    run = create(:completion_kit_run, prompt: prompt, name: "Old Run")
    dataset = create(:completion_kit_dataset)

    patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id, dataset_id: dataset.id } }

    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
  end

  it "updates a run with metric_ids" do
    run = create(:completion_kit_run, prompt: prompt)
    metric = create(:completion_kit_metric)

    patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id, metric_ids: [metric.id] } }

    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
    expect(run.reload.metric_ids).to eq([metric.id])
  end

  it "updates a run with responses in place when only the name changes" do
    run = create(:completion_kit_run, prompt: prompt, name: "Original")
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Renamed", prompt_id: prompt.id } }
    end.not_to change(CompletionKit::Run, :count)

    expect(run.reload.name).to eq("Renamed")
    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
  end

  it "updates a run with responses in place when only the tags change" do
    run = create(:completion_kit_run, prompt: prompt)
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id, tag_names: ["real estate"] } }
    end.not_to change(CompletionKit::Run, :count)

    expect(run.reload.tag_names).to eq(["real estate"])
    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
  end

  it "updates a run with responses in place when metrics are resubmitted unchanged" do
    metric = create(:completion_kit_metric)
    run = create(:completion_kit_run, prompt: prompt)
    run.replace_metrics!([metric.id])
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Renamed", prompt_id: prompt.id, metric_ids: [metric.id] } }
    end.not_to change(CompletionKit::Run, :count)

    expect(run.reload.name).to eq("Renamed")
  end

  it "forks a new run when the dataset changes on a run with responses" do
    run = create(:completion_kit_run, prompt: prompt, name: "Original")
    run.responses.create!(response_text: "Some output")
    new_dataset = create(:completion_kit_dataset)

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Original", prompt_id: prompt.id, dataset_id: new_dataset.id } }
    end.to change(CompletionKit::Run, :count).by(1)

    new_run = CompletionKit::Run.order(:id).last
    expect(new_run.dataset_id).to eq(new_dataset.id)
    expect(new_run.status).to eq("pending")
    expect(new_run.name).not_to eq(run.name)
    expect(response).to redirect_to("/completion_kit/runs/#{new_run.id}")
    expect(run.reload.name).to eq("Original")
  end

  it "re-renders the edit form instead of 500ing when the fork has an invalid answer-key column" do
    static = create(:completion_kit_prompt, template: "Static")
    dataset = create(:completion_kit_dataset, csv_data: "input,true_vin\nhi,X1\n")
    run = create(:completion_kit_run, prompt: static, dataset: dataset, name: "Keep")
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Keep", prompt_id: static.id, dataset_id: dataset.id, expected_column: "gold" } }
    end.not_to change(CompletionKit::Run, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("is not a column")
  end

  it "forks a new run when the judge model changes on a run with responses" do
    run = create(:completion_kit_run, prompt: prompt)
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Original", prompt_id: prompt.id, judge_model: "claude-haiku-4-5" } }
    end.to change(CompletionKit::Run, :count).by(1)

    expect(CompletionKit::Run.order(:id).last.judge_model).to eq("claude-haiku-4-5")
  end

  it "forks a new run when the temperature changes on a run with responses" do
    run = create(:completion_kit_run, prompt: prompt, temperature: 1.0)
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Original", prompt_id: prompt.id, temperature: "0.3" } }
    end.to change(CompletionKit::Run, :count).by(1)

    expect(CompletionKit::Run.order(:id).last.temperature).to eq(0.3)
  end

  describe "judge agreement on the run page" do
    before { allow(CompletionKit::ApiConfig).to receive(:valid_for_model?).and_return(true) }

    def judged_run
      metric = create(:completion_kit_metric)
      run = create(:completion_kit_run, prompt: prompt, status: "completed", judge_model: "gpt-4.1",
                   progress_total: 1, progress_current: 1)
      run.replace_metrics!([metric.id])
      response = create(:completion_kit_response, run: run)
      create(:completion_kit_review, response: response, metric: metric, metric_name: metric.name, ai_score: 4.0)
      [run, metric, response]
    end

    it "says unverified and offers the check when nobody has labelled anything" do
      run, metric, _ = judged_run

      get "#{base_path}/#{run.id}"

      expect(response.body).to include("Judge agreement")
      expect(response.body).to include("Unverified")
      expect(response.body).to include("/completion_kit/metrics/#{metric.id}#agreement")
    end

    it "shows the agreement rate and label count once the judge has been checked" do
      run, metric, resp = judged_run
      version = CompletionKit::MetricVersion.ensure_current_for(metric)
      CompletionKit::Agreement.create!(run: run, response: resp, metric: metric, metric_version: version,
                                       verdict: "agree", created_by: "spec")

      get "#{base_path}/#{run.id}"

      expect(response.body).to include("Judge agreement")
      expect(response.body).to include("1 label")
      expect(response.body).not_to include("Unverified")
    end

    it "is hidden when judge agreement is disabled" do
      run, _, _ = judged_run
      CompletionKit.config.judge_agreement_enabled = false

      get "#{base_path}/#{run.id}"

      expect(response.body).not_to include("Judge agreement")
    ensure
      CompletionKit.config.judge_agreement_enabled = true
    end
  end

  describe "score-ceiling warning" do
    def run_scored(scores)
      metric = create(:completion_kit_metric)
      run = create(:completion_kit_run, prompt: prompt, status: "completed")
      run.replace_metrics!([metric.id])
      scores.each do |score|
        response = create(:completion_kit_response, run: run)
        create(:completion_kit_review, response: response, metric: metric, metric_name: metric.name, ai_score: score)
      end
      run
    end

    it "warns and offers both next steps when scores cluster at the top" do
      run = run_scored([5.0] * 11)

      get "#{base_path}/#{run.id}"

      expect(response.body).to include("Scores are clustered near the top")
      expect(response.body).to include("#{base_path}/#{run.id}?sort=score_asc")
      expect(response.body).to include("Check the judge")
    end

    it "stays quiet when the judge discriminates" do
      run = run_scored([5.0, 4.0, 3.0, 2.0, 1.0] * 3)

      get "#{base_path}/#{run.id}"

      expect(response.body).not_to include("Scores are clustered near the top")
    end

    it "omits the calibrate action when judge agreement is disabled" do
      run = run_scored([5.0] * 11)
      CompletionKit.config.judge_agreement_enabled = false

      get "#{base_path}/#{run.id}"

      expect(response.body).to include("Scores are clustered near the top")
      expect(response.body).not_to include("Check the judge")
    ensure
      CompletionKit.config.judge_agreement_enabled = true
    end
  end

  it "forks a new run when the judge temperature changes on a run with responses" do
    run = create(:completion_kit_run, prompt: prompt, judge_temperature: 0.0)
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Original", prompt_id: prompt.id, judge_temperature: "0.5" } }
    end.to change(CompletionKit::Run, :count).by(1)

    expect(CompletionKit::Run.order(:id).last.judge_temperature).to eq(0.5)
  end

  it "forks a new run when max_tokens changes on a run with responses" do
    run = create(:completion_kit_run, prompt: prompt, max_tokens: 1024)
    run.responses.create!(response_text: "Some output")

    expect do
      patch "#{base_path}/#{run.id}", params: { run: { name: "Original", prompt_id: prompt.id, max_tokens: "2048" } }
    end.to change(CompletionKit::Run, :count).by(1)

    expect(CompletionKit::Run.order(:id).last.max_tokens).to eq(2048)
  end

  it "carries metric_ids onto the new run when updating a run with responses" do
    run = create(:completion_kit_run, prompt: prompt, name: "Original")
    run.responses.create!(response_text: "Some output")
    metric = create(:completion_kit_metric)

    patch "#{base_path}/#{run.id}", params: { run: { name: "Updated", prompt_id: prompt.id, metric_ids: [metric.id] } }

    new_run = CompletionKit::Run.order(:id).last
    expect(new_run.metric_ids).to eq([metric.id])
  end

  it "renders edit when update is invalid" do
    run = create(:completion_kit_run, prompt: prompt)

    allow_any_instance_of(CompletionKit::Run).to receive(:update) do |instance, _attrs|
      instance.errors.add(:base, "something went wrong")
      false
    end

    patch "#{base_path}/#{run.id}", params: { run: { prompt_id: prompt.id } }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("prevented this run from being saved")
  end

  it "destroys a run" do
    run = create(:completion_kit_run, prompt: prompt)

    expect do
      delete "#{base_path}/#{run.id}"
    end.to change(CompletionKit::Run, :count).by(-1)

    expect(response).to redirect_to("/completion_kit/runs")
  end

  it "calls start! and redirects on success" do
    run = create(:completion_kit_run, prompt: prompt)
    expect_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(true)
    post "#{base_path}/#{run.id}/generate"
    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
  end

  it "redirects with alert when start! fails" do
    run = create(:completion_kit_run, prompt: prompt)
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(false)
    allow_any_instance_of(CompletionKit::Run).to receive(:failure_summary).and_return("Something went wrong")
    post "#{base_path}/#{run.id}/generate"
    expect(response).to redirect_to("/completion_kit/runs/#{run.id}")
    expect(flash[:alert]).to eq("Something went wrong")
  end

  it "rerun creates a new run with the same configuration and starts it" do
    create(:completion_kit_provider_credential)
    metric = create(:completion_kit_metric)
    dataset = create(:completion_kit_dataset)
    source_run = create(:completion_kit_run, prompt: prompt, dataset: dataset, judge_model: "gpt-4.1", temperature: 0.3, max_tokens: 2048, judge_temperature: 0.2, status: "completed")
    source_run.replace_metrics!([metric.id])
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(true)

    expect { post "#{base_path}/#{source_run.id}/rerun" }
      .to change(CompletionKit::Run, :count).by(1)

    new_run = CompletionKit::Run.order(:id).last
    expect(new_run.id).not_to eq(source_run.id)
    expect(new_run.prompt_id).to eq(source_run.prompt_id)
    expect(new_run.dataset_id).to eq(source_run.dataset_id)
    expect(new_run.judge_model).to eq("gpt-4.1")
    expect(new_run.temperature).to eq(0.3)
    expect(new_run.max_tokens).to eq(2048)
    expect(new_run.judge_temperature).to eq(0.2)
    expect(new_run.metric_ids).to eq([metric.id])
    expect(response).to redirect_to("/completion_kit/runs/#{new_run.id}")
  end

  it "rerun carries over the source run's tags" do
    source_run = create(:completion_kit_run, prompt: prompt, status: "completed", tag_names: ["alpha", "beta"])
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(true)

    post "#{base_path}/#{source_run.id}/rerun"

    expect(CompletionKit::Run.order(:id).last.tag_names).to match_array(%w[alpha beta])
  end

  it "sends no temperature by default, because most current models refuse the parameter" do
    post "/completion_kit/runs", params: { run: { name: "DefaultTemp", prompt_id: prompt.id } }

    run = CompletionKit::Run.find_by!(name: "DefaultTemp")
    expect(run.temperature).to be_nil
    expect(run.generation_options(prompt)).to include(temperature: nil)
  end

  it "still honours a temperature set deliberately over the API, for models that accept one" do
    post "/completion_kit/runs", params: { run: { name: "SetTemp", prompt_id: prompt.id, temperature: "0.3" } }

    expect(CompletionKit::Run.find_by!(name: "SetTemp").temperature).to eq(0.3)
  end

  it "keeps both temperatures off the run page unless something deliberate happened" do
    run = create(:completion_kit_run, prompt: prompt, judge_model: "gpt-4.1")

    get "/completion_kit/runs/#{run.id}"

    expect(response.body).not_to include("Temperature")
    expect(response.body).not_to include("Judge temperature")
  end

  it "shows the temperature row once a run actually carries one" do
    run = create(:completion_kit_run, prompt: prompt)
    run.update_columns(temperature: 0.3)

    get "/completion_kit/runs/#{run.id}"

    expect(response.body).to include("Temperature")
  end

  it "drops the temperature controls from the run form" do
    get "/completion_kit/runs/new"

    expect(response.body).not_to include("run_temperature")
    expect(response.body).not_to include("run_judge_temperature")
  end

  it "refreshes the run config on the status poll, so a refusal chip appears without a reload" do
    run = create(:completion_kit_run, prompt: prompt, judge_model: "gpt-4.1")
    run.update_columns(judge_temperature_ignored: true)

    get "/completion_kit/runs/#{run.id}/refresh_status", headers: { "Accept" => "text/vnd.turbo-stream.html" }

    expect(response.body).to include(%(target="run_config"))
    expect(response.body).to include("refused by judge, not reproducible")
  end

  it "keeps the temperature when the omit box is present but unticked" do
    post "/completion_kit/runs", params: {
      run: { name: "KeepTemp", prompt_id: prompt.id, temperature: "0.4", omit_temperature: "0" }
    }
    expect(CompletionKit::Run.find_by!(name: "KeepTemp").temperature).to eq(0.4)
  end

  it "round-trips tag_names on create and update" do
    post "/completion_kit/runs", params: {
      run: { name: "R", prompt_id: prompt.id, tag_names: ["beta"] }
    }
    run = CompletionKit::Run.find_by!(name: "R")
    expect(run.tag_names).to eq(["beta"])

    patch "/completion_kit/runs/#{run.id}", params: {
      run: { tag_names: [] }
    }
    expect(run.reload.tag_names).to eq([])
  end

  it "rerun redirects with an alert when start! fails on the new run" do
    create(:completion_kit_provider_credential)
    source_run = create(:completion_kit_run, prompt: prompt, status: "completed")
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(false)
    allow_any_instance_of(CompletionKit::Run).to receive(:failure_summary).and_return("config gone")

    post "#{base_path}/#{source_run.id}/rerun"
    new_run = CompletionKit::Run.order(:id).last
    expect(response).to redirect_to("/completion_kit/runs/#{new_run.id}")
    expect(flash[:alert]).to eq("config gone")
  end

  it "refresh_status returns a turbo stream replacing the run status header" do
    run = create(:completion_kit_run, prompt: prompt, status: "running")
    get "#{base_path}/#{run.id}/refresh_status", headers: { "Accept" => "text/vnd.turbo-stream.html" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("turbo-stream")
    expect(response.body).to include("run_status_header")
  end

  it "suggest action creates a pending suggestion, enqueues the validating job, and redirects" do
    run = create(:completion_kit_run, prompt: prompt)

    expect { post "#{base_path}/#{run.id}/suggest" }
      .to have_enqueued_job(CompletionKit::PromptSuggestionJob)
    suggestion = CompletionKit::Suggestion.order(:id).last
    expect(suggestion).to be_pending
    expect(suggestion.original_template).to eq(prompt.template)
    expect(response).to redirect_to("/completion_kit/suggestions/#{suggestion.id}?from=run")
  end

  it "suggest action redirects with an alert for a judge-only run" do
    judge_only = create(:completion_kit_run,
                        prompt: nil,
                        dataset: create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n"),
                        output_column: "actual_output")

    expect { post "#{base_path}/#{judge_only.id}/suggest" }.not_to change(CompletionKit::Suggestion, :count)
    expect(response).to redirect_to("/completion_kit/runs/#{judge_only.id}")
    expect(flash[:alert]).to include("scores existing outputs")
  end

  it "rerun copies output_column when re-running a judge-only run" do
    dataset = create(:completion_kit_dataset, csv_data: "input,actual_output\nhi,hello\n")
    source_run = create(:completion_kit_run,
                        prompt: nil,
                        dataset: dataset,
                        output_column: "actual_output",
                        status: "completed")
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(true)

    post "#{base_path}/#{source_run.id}/rerun"

    new_run = CompletionKit::Run.order(:id).last
    expect(new_run.output_column).to eq("actual_output")
    expect(new_run.prompt_id).to be_nil
  end

  it "rerun copies expected_column onto the new run" do
    static = create(:completion_kit_prompt, template: "Static")
    dataset = create(:completion_kit_dataset, csv_data: "input,true_vin\nhi,X1\n")
    source_run = create(:completion_kit_run, prompt: static, dataset: dataset,
                        expected_column: "true_vin", status: "completed")
    allow_any_instance_of(CompletionKit::Run).to receive(:start!).and_return(true)

    post "#{base_path}/#{source_run.id}/rerun"

    expect(CompletionKit::Run.order(:id).last.expected_column).to eq("true_vin")
  end

  it "filters runs by tag" do
    marine_run = create(:completion_kit_run, prompt: prompt, name: "Shark classifier run")
    real_estate_run = create(:completion_kit_run, prompt: prompt, name: "Property listing run")
    marine_run.update!(tag_names: ["marine biology"])
    real_estate_run.update!(tag_names: ["real estate"])

    get "/completion_kit/runs?tag[]=marine biology"
    expect(response.body).to include("Shark classifier run")
    expect(response.body).not_to include("Property listing run")

    get "/completion_kit/runs?tag[]=marine biology&tag[]=real estate"
    expect(response.body).to include("Shark classifier run")
    expect(response.body).to include("Property listing run")

    get "/completion_kit/runs"
    expect(response.body).to include("Shark classifier run")
    expect(response.body).to include("Property listing run")
  end

  it "renders no filter bar when no tags exist" do
    create(:completion_kit_run, prompt: prompt, name: "Basic run")
    get "/completion_kit/runs"
    expect(response.body).not_to include("Filter by tag")
  end

  it "shows the filter bar when tags exist" do
    CompletionKit::Tag.create!(name: "z")
    create(:completion_kit_run, prompt: prompt, name: "Basic run")
    get "/completion_kit/runs"
    expect(response.body).to include("Filter by tag")
  end

end
