# frozen_string_literal: true

require 'spec_helper'
require File.expand_path('../docker_deploy', __dir__)

RSpec.describe 'Docker release entry point' do
  let(:release) { Legion::Extensions::Conditioner::DockerRelease }
  let(:logger) { instance_double(Legion::Logging::Logger, info: nil, debug: nil, error: nil) }
  let(:path) { File.expand_path('../docker_deploy.rb', __dir__) }
  let(:commands) { [] }

  before do
    allow(release).to receive(:log).and_return(logger)
    allow(release).to receive(:system) do |*command|
      commands << command
      true
    end
  end

  it 'publishes the selected version in order from the repository path' do
    release.publish
    image = "legionio/lex-conditioner:v#{Legion::Extensions::Conditioner::VERSION}"
    expect(commands).to eq([
                             ['docker', 'build', '--tag', image, File.dirname(path)],
                             ['docker', 'push', image],
                             ['docker', 'tag', image, 'legionio/lex-conditioner:latest'],
                             ['docker', 'push', 'legionio/lex-conditioner:latest']
                           ])
    expect(logger).to have_received(:info).with("[conditioner][release] published version=#{Legion::Extensions::Conditioner::VERSION}")
  end

  [0, 1, 2, 3].each do |failed_index|
    it "stops after failed release operation #{failed_index + 1}" do
      allow(release).to receive(:system) do |*command|
        commands << command
        commands.size != failed_index + 1
      end
      allow(release).to receive(:exit).with(1).and_raise(SystemExit.new(1))

      expect { release.publish }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      expect(commands.size).to eq(failed_index + 1)
      expect(logger).to have_received(:error).with("[conditioner][release] failed action=#{commands.last[1]}")
      expect(logger).not_to have_received(:info).with(/published/)
    end
  end
end
