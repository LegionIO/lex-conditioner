# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/conditioner/client'

RSpec.describe Legion::Extensions::Conditioner::Condition, 'published 0.3.5 outcomes' do
  # Verified against the actual published artifact and exact main67fb540 bytes.
  # Historical source/loader are not shipped or required by these offline cases.
  let(:states) do
    [
      [{}, nil, true, false, false],
      [{ enabled: nil }, nil, true, false, false],
      [{ enabled: false }, false, false, false, false],
      [{ enabled: true }, true, true, true, true],
      [{ enabled: 0 }, 0, true, false, true],
      [{ enabled: 'ready' }, 'ready', true, false, true]
    ]
  end

  it 'preserves all scalar public verdicts, raw results and the historical diagnostic distinction' do
    states.each do |values, raw, all, any, diagnostic|
      { all: all, any: any }.each do |group, verdict|
        rule = { fact: 'enabled', operator: 'is_true' }
        condition = described_class.new(conditions: { group => [rule] }, values: values)
        expected = { valid: diagnostic, group: group, rules: [{ fact: 'enabled', operator: 'is_true', result: raw, actual: raw }] }
        expect(condition.valid?).to be(verdict)
        expect(condition.validate_test).to be(verdict)
        expect(condition.evaluate_rule(rule)).to eq(raw)
        expect(condition.explain_rule(rule)).to eq(expected[:rules].first)
        expect(condition.explain).to eq(expected)
        expect(condition.explain_test).to eq(expected)
        expect(Legion::Extensions::Conditioner::Client.new.evaluate(conditions: { group => [rule] }, values: values))
          .to eq(valid: verdict, explanation: expected)
      end
    end
  end

  it 'preserves empty and nested groups through direct and Client APIs' do
    leaf = { fact: 'enabled', operator: 'is_true' }
    cases = [[{ all: [] }, nil, true, true], [{ any: [] }, nil, false, false],
             [{ all: [{ any: [leaf] }] }, nil, false, false], [{ all: [{ any: [leaf] }] }, 0, false, true],
             [{ any: [{ all: [leaf] }] }, nil, true, false], [{ any: [{ all: [leaf] }] }, 0, true, true]]
    cases.each do |rules, value, verdict, diagnostic|
      condition = described_class.new(conditions: rules, values: { enabled: value })
      expect(condition.valid?).to be(verdict)
      expect(condition.evaluate_rule(rules)).to be(verdict)
      expect(condition.explain[:valid]).to be(diagnostic)
      expect(condition.explain_rule(rules)[:result]).to be(diagnostic)
      expect(Legion::Extensions::Conditioner::Client.new.evaluate(conditions: rules, values: { enabled: value }))
        .to include(valid: verdict, explanation: condition.explain)
    end
  end

  it 'preserves reached native errors and distinguishes short-circuited decisions from full diagnostics' do
    valid = { fact: 'enabled', operator: 'equal', value: true }
    sequences = [[:any, true], [:all, false]]
    [[nil, NoMethodError], ['bad', TypeError], [[], TypeError],
     [{ fact: 'enabled', operator: 'greater_than', value: 3 }, NoMethodError]].each do |bad, error|
      sequences.each do |group, value|
        rules = { group => [valid, bad] }
        condition = described_class.new(conditions: rules, values: { enabled: value })
        expect(condition.valid?).to be(group == :any)
        expect { condition.explain }.to raise_error(error)
        expect { Legion::Extensions::Conditioner::Client.new.evaluate(conditions: rules, values: { enabled: value }) }.to raise_error(error)
        expect { described_class.new(conditions: { group => [bad, valid] }, values: { enabled: value }).valid? }.to raise_error(error)
      end
    end
  end

  it 'evaluates each successful predicate only once across the Client public views' do
    expect(Legion::Extensions::Conditioner::Comparator).to receive(:true?).once.and_call_original
    result = Legion::Extensions::Conditioner::Client.new.evaluate(
      conditions: { any: [{ fact: 'enabled', operator: 'is_true' }] }, values: { enabled: 0 }
    )
    expect(result).to include(valid: false, explanation: include(valid: true, rules: [include(result: 0)]))
  end

  it 'keeps a later first explanation independent of an earlier memoized verdict' do
    value = +'before'
    condition = described_class.new(conditions: { all: [{ fact: 'value', operator: 'equal', value: 'after' }] }, values: { value: value })
    expect(condition.valid?).to be(false)
    value.replace('after')
    expect(condition.explain).to include(valid: true, rules: [include(actual: value, result: true)])
    expect(condition.valid?).to be(false)
    truthy = described_class.new(conditions: { all: [{ fact: 'value', operator: 'is_true' }] }, values: { value: value })
    expect(truthy.evaluate_rule(fact: 'value', operator: 'is_true')).to equal(value)
  end

  it 'does not let an earlier explanation freeze the first later verdict to stale facts' do
    value = +'before'
    condition = described_class.new(conditions: { all: [{ fact: 'value', operator: 'equal', value: 'after' }] }, values: { value: value })
    expect(condition.explain[:valid]).to be(false)
    value.replace('after')
    expect(condition.valid?).to be(true)
    expect(condition.explain[:valid]).to be(false)
  end

  it 'reads successive native operator overlays at the owning receiver without a settings snapshot' do
    condition = described_class.new(conditions: { all: [{ fact: 'enabled', operator: 'is_true' }] }, values: { enabled: true })
    expect(condition.valid?).to be(true)
    [false, true].each do |enabled|
      Legion::Settings.with_overlay(extensions: { conditioner: { allowed_operators: { is_true: enabled } } }) do
        if enabled
          expect(condition.result).to include(valid: true)
          expect(condition.valid?).to be(true)
        else
          expect { condition.result }.to raise_error(Legion::Extensions::Conditioner::ConfigurationError, /disabled/)
          expect { condition.valid? }.to raise_error(Legion::Extensions::Conditioner::ConfigurationError, /disabled/)
        end
      end
    end
    expect(Legion::Settings[:extensions][:conditioner][:allowed_operators][:is_true]).to be(true)
  end

  it 'retains leaf schema controls before invoking any predicate' do
    invalid = [
      { fact: '', operator: 'is_true' }, { fact: :enabled, operator: 'is_true' },
      { fact: 'enabled', operator: 'equal' }, { fact: 'enabled', operator: 'is_true', value: true },
      { fact: 'enabled', operator: 'matches', value: 9 }, { fact: 'enabled', operator: 'between', value: [true] },
      { fact: 'enabled', operator: 'is_true', extra: true }
    ]
    expect(Legion::Extensions::Conditioner::Comparator).not_to receive(:true?)
    invalid.each do |rule|
      expect { described_class.new(conditions: { all: [rule] }, values: { enabled: true }).validate_configuration! }
        .to raise_error(Legion::Extensions::Conditioner::ConfigurationError)
    end
  end

  it 'preserves permissive 0.3.5 decisions and diagnostics without forwarding malformed rules' do
    unknown = { fact: 'enabled', operator: 'unsupported_operator' }
    condition = described_class.new({ conditions: '{"all":[]}', values: { enabled: true } })
    expect(condition.evaluate_rule(unknown)).to be_nil
    expect(condition.explain_rule(unknown)).to eq(unknown.merge(actual: true, result: nil))
    expect(condition.validate_test({})).to eq({})
    expect { condition.explain_test({}) }.to raise_error(NoMethodError)
    expect(condition.validate_test(any: [], all: [])).to be(false)
    expect(condition.evaluate_rule(any: [], all: [])).to be(true)
    expect(condition.evaluate_rule(fact: 'absent', operator: 'equal')).to be(true)
    expect(condition.evaluate_rule(fact: 'enabled', operator: 'is_true', extra: 1)).to be(true)
    expect(condition.explain_rule(fact: 'enabled', operator: 'is_true', value: 2)).to include(result: true, value: 2)
    client = Legion::Extensions::Conditioner::Client.new
    expect(client.evaluate(conditions: { all: [unknown], any: [] }, values: { enabled: true }))
      .to include(valid: true, explanation: include(group: :all, valid: false, rules: [include(result: nil)]))
    expect(client.evaluate(conditions: { any: [{ fact: 'enabled', operator: 'is_true' }, unknown] }, values: { enabled: true }))
      .to include(valid: true, explanation: include(rules: [include(result: true), include(result: nil)]))
  end

  it 'checks the full runner configuration independently of the public decision' do
    unknown = { fact: 'enabled', operator: 'unsupported_operator' }
    [{ all: [unknown] }, { any: [unknown] }, {}, { all: [], any: [] },
     { any: [{ fact: 'enabled', operator: 'is_true' }, unknown] }].each do |rules|
      expect { described_class.new(conditions: rules, values: { enabled: true }).validate_configuration! }
        .to raise_error(Legion::Extensions::Conditioner::ConfigurationError)
    end
    Legion::Settings[:extensions][:conditioner][:allowed_operators][:is_true] = false
    expect { described_class.new(conditions: { all: [{ fact: 'enabled', operator: 'is_true' }] }, values: {}) }
      .to raise_error(Legion::Extensions::Conditioner::ConfigurationError)
  end
end
