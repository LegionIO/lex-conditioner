# frozen_string_literal: true

module Legion
  module Extensions
    module Conditioner
      module Actor
        class Conditioner < Legion::Extensions::Actors::Subscription
          # This stage forwards an existing destination task. It neither creates
          # another task nor completes it or expands its relationships here.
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
