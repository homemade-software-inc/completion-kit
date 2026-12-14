module CompletionKit
  module RunComparison
    module_function

    def match_rows(left_responses, right_responses)
      exact = right_responses.group_by { |response| response.input_data.to_s }
      by_row = right_responses.group_by(&:input_match_key)
      left_responses.to_h do |response|
        [response, (exact[response.input_data.to_s] || by_row[response.input_match_key])&.first]
      end
    end

    def result_change(left_passed, right_passed)
      return nil if left_passed.nil? || right_passed.nil?
      return "broke" if left_passed && !right_passed
      return "fixed" if !left_passed && right_passed

      "same"
    end

    def score_delta(left, right)
      return nil if left.nil? || right.nil?

      (right.to_f - left.to_f).round(2)
    end
  end
end
