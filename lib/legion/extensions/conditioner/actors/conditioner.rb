# frozen_string_literal: true

module Legion
  module Extensions
    module Conditioner
      module Actor
        class Conditioner < Legion::Extensions::Actors::Subscription
          check_subtask false
          generate_task false
          use_runner false

          def runner_function
            'check'
          end
        end
      end
    end
  end
end
