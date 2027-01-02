# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/conditioner/runners/conflict_resolver'

RSpec.describe Legion::Extensions::Conditioner::Runners::ConflictResolver do
  let(:runner) do
    stub_const('Legion::Extensions::Conditioner::Runners::ConflictResolverHarness', Class.new do
      include Legion::Extensions::Conditioner::Runners::ConflictResolver
    end).new
  end
  let(:primary) { { all: [{ fact: 'score', operator: 'greater_than', value: 50 }] } }
  let(:secondary) { { all: [{ fact: 'score', operator: 'greater_than', value: 20 }] } }

  it 'prefers primary when both alternatives match' do
    result = runner.resolve(conditions: primary, competing_conditions: secondary, score: 80, task_id: 3)
    expect(result).to include(success: true, valid: true, resolution: 'primary', status: 'task.completed')
  end

  it 'selects a matching secondary after primary rejection' do
    result = runner.resolve(conditions: primary, competing_conditions: secondary, score: 30, task_id: 4)
    expect(result).to include(success: true, valid: true, resolution: 'secondary', status: 'task.completed')
  end

  it 'reports a successful evaluation with no selection when neither alternative matches' do
    expect(runner.resolve(conditions: primary, competing_conditions: secondary,
                          score: 10)).to include(success: true, valid: false, status: 'conditioner.failed', resolution: 'none')
  end

  it 'applies configured outcome labels without using labels as decisions' do
    Legion::Settings[:extensions][:conditioner][:resolutions] = { primary: 'preferred', secondary: 'alternate', none: 'rejected' }
    expect(runner.resolve(conditions: primary, score: 80)).to include(valid: true, resolution: 'preferred')
    expect(runner.resolve(conditions: primary, score: 10)).to include(valid: false, resolution: 'rejected')
  end

  it 'ignores an unused malformed secondary when the primary matches' do
    expect(runner.resolve(conditions: primary, competing_conditions: {}, score: 80, task_id: 8))
      .to include(success: true, valid: true, resolution: 'primary')
  end

  it 'rejects a malformed secondary when the primary does not match' do
    expect(runner.resolve(conditions: primary, competing_conditions: {}, score: 10, task_id: 8))
      .to include(success: false, status: 'conditioner.exception')
  end
end
