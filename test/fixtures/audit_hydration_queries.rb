# frozen_string_literal: true

require "qsql"

raise "the standalone CLI must not load Rails or Active Record" if defined?(::Rails) || defined?(::ActiveRecord)

module AuditHydrationQueries
  extend Qsql::Queries

  autoload :Topic, File.expand_path("model_must_not_load", __dir__)

  Posts = many("SELECT 1 AS post_id, 1 AS fk WHERE 1 = ANY(:topic_ids)")
  Topics = many("SELECT 1 AS topic_key WHERE 1 = ANY(:ids) /*limited*/")
    .optional(:limited, "LIMIT 1")
    .has_many(:selected_posts, Posts, key: :topic_key, foreign_key: :fk)
    .has_many(:featured_posts, Posts, key: :topic_key, foreign_key: :fk)
  ById = one("SELECT :id::int AS id")

  WithPosts = Qsql::Rails.hydrate(Topics.variant(:limited).with(:selected_posts, :featured_posts), "AuditHydrationQueries::Topic",
    columns: { id: :topic_key }, associations: {
      selected_posts: { as: :posts, columns: { id: :post_id, topic_id: :fk } },
      featured_posts: :featured
    })
  OneTopic = Qsql::Rails.hydrate(ById, "::AuditHydrationQueries::Topic")
  Foo = 42
  Disabled = false
  Bare = BasicObject.new
end
