# frozen_string_literal: true

require 'legion/extensions/conditioner/version'
require 'legion/settings'

module Legion
  module Extensions
    module Conditioner
      DEFAULT_CONSENT_TIERS = %w[tier1 tier2 tier3].freeze

      extend Legion::Settings::Helper
      extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

      autoload :Client, 'legion/extensions/conditioner/client'
      autoload :Condition, 'legion/extensions/conditioner/helpers/condition'
      autoload :Comparator, 'legion/extensions/conditioner/helpers/comparator'
      autoload :ConfigurationError, 'legion/extensions/conditioner/configuration_error'

      def self.default_settings
        {
          allowed_operators:   %w[equal not_equal greater_than less_than greater_or_equal less_or_equal between contains
                                  starts_with ends_with matches in_set not_in_set size_equal nil not_nil is_false is_true
                                  is_string is_array is_integer empty not_empty].to_h { |name| [name.to_sym, true] },
          consent_tiers:       DEFAULT_CONSENT_TIERS.dup,
          default_domain:      'default',
          unclassified_domain: 'unclassified',
          resolutions:         { primary: 'primary', secondary: 'secondary', none: 'none' }
        }
      end
    end
  end
end

Legion::Settings.merge_settings(:extensions, conditioner: Legion::Extensions::Conditioner.default_settings)
