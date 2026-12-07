# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.pattern = "test/*_test.rb"
  t.warning = false
end

desc "Run the benchmarks with YJIT on and off and write bench/RESULTS.md"
task :bench do
  sh "bench/run.sh"
end

task default: :test
