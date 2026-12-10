# frozen_string_literal: true

require_relative "lib/qsql/version"

Gem::Specification.new do |spec|
  spec.name = "qsql"
  spec.version = Qsql::VERSION
  spec.authors = ["Sam Saffron", "Jarvis"]
  spec.summary = "A fast, agent-first data access layer for PostgreSQL"
  spec.description = "Named SQL statements, checked against the schema and compiled once into prepared statements and generated row classes."
  spec.homepage = "https://github.com/SamSaffron/qsql"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.files = Dir["lib/**/*.rb", "exe/*", "docs/*.md", "skills/**/*", "README.md", "CHANGELOG.md", "LICENSE"]
  spec.bindir = "exe"
  spec.executables = ["qsql"]
  spec.add_dependency "pg", ">= 1.5"
end
