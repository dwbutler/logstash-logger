#!/usr/bin/env rake
require "bundler/gem_tasks"
require "bundler/setup"
require 'rspec/core/rake_task'

desc "Run all specs with default options"
RSpec::Core::RakeTask.new(:spec) do |t|
  t.verbose = false
end

desc "Run specs with TCP socket"
RSpec::Core::RakeTask.new("spec:tcp") do |t|
  ENV['TYPE'] = 'tcp'
  t.verbose = false
end

desc "Run specs with UDP socket"
RSpec::Core::RakeTask.new("spec:udp") do |t|
  ENV['TYPE'] = 'udp'
  t.verbose = false
end

desc "Run the end-to-end scenarios, or only those given: rake 'e2e[stop,outage:tcp]'"
task :e2e do |_, args|
  # The app has a Gemfile of its own
  Bundler.with_unbundled_env do
    ENV['BUNDLE_GEMFILE'] = File.expand_path('e2e/Gemfile', __dir__)
    sh 'bundle check > /dev/null || bundle install'
    ruby 'e2e/run.rb', *args.extras
  end
end

task :default => ["spec:tcp", "spec:udp"]