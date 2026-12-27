#!/usr/bin/env ruby
# Runs the end-to-end scenarios: all of them, or those whose names start with
# one of the arguments. See README.md.
ENV['BUNDLE_GEMFILE'] ||= File.expand_path('Gemfile', __dir__)
require 'bundler/setup'
require_relative 'scenarios'

$stdout.sync = true

if ARGV == ['--list']
  E2E::Scenario::ALL.each { |scenario| puts "#{scenario.name.ljust(22)} #{scenario.description}" }
  exit
end

unknown = ARGV.reject { |name| E2E::Scenario::ALL.any? { |scenario| scenario.name.start_with?(name) } }
abort "No scenario is called #{unknown.join(' or ')}. --list shows them all." if unknown.any?
scenarios = E2E::Scenario::ALL.select { |scenario| ARGV.empty? || ARGV.any? { |name| scenario.name.start_with?(name) } }

gem_spec = Gem.loaded_specs.fetch('logstash-logger')
puts "logstash-logger #{gem_spec.version} from #{gem_spec.full_gem_path}"
puts "Ruby #{RUBY_VERSION}, Rails #{Gem.loaded_specs['railties'].version}, Puma #{Gem.loaded_specs['puma'].version}", ''

started = E2E.now
results = scenarios.to_h do |scenario|
  print scenario.name.ljust(22)
  scenario_started = E2E.now
  result = scenario.run
  note = result == :skipped ? 'redis-server is not installed' : format('%.1fs', E2E.now - scenario_started)
  puts "#{result.to_s.upcase} (#{note})"
  [scenario.name, result]
end

counts = results.values.tally
puts '', "#{%i[passed failed skipped].map { |result| "#{counts.fetch(result, 0)} #{result}" }.join(', ')} in #{(E2E.now - started).round}s"
failed = results.select { |_, result| result == :failed }.keys
puts "Failed: #{failed.join(', ')}" if failed.any?
exit failed.empty?
