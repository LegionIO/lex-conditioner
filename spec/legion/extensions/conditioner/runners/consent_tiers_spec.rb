# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/conditioner/runners/consent_tiers'

RSpec.describe Legion::Extensions::Conditioner::Runners::ConsentTiers do
  let(:runner) do
    stub_const('Legion::Extensions::Conditioner::Runners::ConsentTiersHarness', Class.new do
      include Legion::Extensions::Conditioner::Runners::ConsentTiers
    end).new
  end
  let(:conditions) { { all: [{ fact: 'role', operator: 'equal', value: 'admin' }] } }

  it 'grants a requested configured tier only for passing facts' do
    Legion::Settings[:extensions][:conditioner][:consent_tiers] = %w[read write]
    result = runner.evaluate(conditions: conditions, role: 'admin', tier: 'write', task_id: 2)
    expect(result).to include(success: true, valid: true, tier: 'write', status: 'task.completed')
    expect(runner.evaluate(conditions: conditions, role: 'guest',
                           tier: 'write')).to include(success: true, valid: false, status: 'conditioner.failed', tier: nil)
  end

  it 'uses the first configured label for an absent or unknown tier only after a valid match' do
    Legion::Settings[:extensions][:conditioner][:consent_tiers] = %w[write read]
    [{}, { tier: 'root' }].each do |options|
      expect(runner.evaluate(conditions: conditions, role: 'admin', **options))
        .to include(success: true, valid: true, status: 'task.completed', tier: 'write')
    end
    expect(runner.evaluate(conditions: { all: [{}] })).to include(success: false, valid: false, status: 'conditioner.exception')
  end

  it 'keeps the frozen legacy defaults independent of runtime tier settings' do
    expect(described_class::TIERS).to eq(%w[tier1 tier2 tier3])
    expect(described_class::TIERS).to be_frozen
    Legion::Settings[:extensions][:conditioner][:consent_tiers].replace(%w[read write])

    expect(runner.evaluate(conditions: conditions, role: 'admin')).to include(valid: true, tier: 'read')
    expect(described_class::TIERS).to eq(%w[tier1 tier2 tier3])
    expect(Legion::Extensions::Conditioner.default_settings.fetch(:consent_tiers)).to eq(described_class::TIERS)
  end

  it 'fails closed for an invalid tier policy' do
    Legion::Settings[:extensions][:conditioner][:consent_tiers] = []
    expect(runner.evaluate(conditions: conditions, role: 'admin', task_id: 9)).to include(success: false, status: 'conditioner.exception')
  end
end
