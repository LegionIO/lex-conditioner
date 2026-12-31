#!/usr/bin/env ruby
# frozen_string_literal: true

require 'legion/logging'
require File.expand_path('lib/legion/extensions/conditioner/version', __dir__)

module Legion
  module Extensions
    module Conditioner
      module DockerRelease
        extend Legion::Logging::Helper

        def self.publish(**)
          name = 'conditioner'
          version = Legion::Extensions::Conditioner::VERSION
          image = "legionio/lex-#{name}"

          log.info "[conditioner][release] building version=#{version}"
          [
            ['docker', 'build', '--tag', "#{image}:v#{version}", __dir__],
            ['docker', 'push', "#{image}:v#{version}"],
            ['docker', 'tag', "#{image}:v#{version}", "#{image}:latest"],
            ['docker', 'push', "#{image}:latest"]
          ].each do |command|
            log.debug "[conditioner][release] action=#{command[1]}"
            next if system(*command)

            log.error "[conditioner][release] failed action=#{command[1]}"
            exit 1
          end
          log.info "[conditioner][release] published version=#{version}"
        end
      end
    end
  end
end

Legion::Extensions::Conditioner::DockerRelease.publish if $PROGRAM_NAME == __FILE__
