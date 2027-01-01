# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

%w[legion-settings legion-transport].each do |name|
  path = File.expand_path("../../#{name}", __dir__)
  gem name, path: path if File.directory?(path) && File.file?(File.join(path, "#{name}.gemspec"))
end

group :test do
  gem 'rake'
  gem 'rspec', '~> 3.13'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.75'
  gem 'rubocop-legion', '~> 0.1', require: false
  gem 'rubocop-rspec'
  gem 'simplecov'
  # Build against the preview ABI used by the Ruby 4.1 CI lane.
  gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
