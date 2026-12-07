# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.pattern = "test/*_test.rb"
  t.warning = false
end

desc "Run the full benchmark suite without changing the published report"
task :bench do
  sh "bench/run.sh run"
end

namespace :bench do
  desc "Run the full benchmark suite and update bench/RESULTS.md"
  task :publish do
    sh "bench/run.sh publish"
  end

  desc "Check benchmark correctness with a short run (not for timing)"
  task :smoke do
    sh "bench/run.sh smoke"
  end
end

task default: :test
