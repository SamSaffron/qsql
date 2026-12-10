# frozen_string_literal: true

require "qsql"

# Everything a small forum reads and writes. The tests and benchmarks run these queries.
module Forum
  extend Qsql::Queries

  fragment :visible_to_viewer, <<~SQL
    t.visible AND t.deleted_at IS NULL
      AND (NOT c.restricted OR EXISTS (
        SELECT 1 FROM category_visibilities cv
        WHERE cv.category_id = c.id AND cv.user_id = :viewer))
  SQL

  UserById = one <<~SQL
    SELECT id, username, name, trust_level, created_at
    FROM users
    WHERE id = :id
  SQL

  LatestTopics = many <<~SQL
    SELECT t.id, t.title, c.name AS category, u.username AS author,
           t.highest_post_number, tu.last_read_post_number
    FROM topics t
    JOIN categories c ON c.id = t.category_id
    JOIN users u ON u.id = t.user_id
    LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = :viewer
    WHERE {visible_to_viewer}
      /*in_category*/
      /*by_author*/
    ORDER BY t.created_at DESC, t.id DESC
    LIMIT :limit
  SQL
  LatestTopics.optional :in_category, "AND t.category_id = :category_id"
  LatestTopics.optional :by_author,   "AND t.user_id = :author_id"

  TagNames = many <<~SQL
    SELECT tt.topic_id, tags.name
    FROM topic_tags tt
    JOIN tags ON tags.id = tt.tag_id
    WHERE tt.topic_id = ANY(:topic_ids)
    ORDER BY tt.topic_id, tt.tag_id
  SQL
  LatestTopics.has_many :tags, TagNames, foreign_key: :topic_id, pluck: :name

  LatestTopics.row do
    def unread? = last_read_post_number.nil? || last_read_post_number < highest_post_number
  end

  # Load plans are constants too.
  TopicList           = LatestTopics.with(:tags)
  TopicListInCategory = LatestTopics.variant(:in_category).with(:tags)

  # Authorize the topic for :viewer here, even if its ID is already known.
  # A topic has 2 posts or 20,000; plan with the real values.
  TopicPosts = many <<~SQL
    SELECT p.id, p.post_number, u.username, p.raw, p.like_count, p.created_at
    FROM posts p
    JOIN users u ON u.id = p.user_id
    JOIN topics t ON t.id = p.topic_id
    JOIN categories c ON c.id = t.category_id
    WHERE p.topic_id = :topic_id AND NOT p.hidden AND p.deleted_at IS NULL
      AND {visible_to_viewer}
    ORDER BY p.post_number
    LIMIT :limit
  SQL
  TopicPosts.custom_plan

  PostsAfter = many <<~SQL
    SELECT id, topic_id, post_number, user_id, raw, like_count, created_at
    FROM posts
    WHERE id > :after
    ORDER BY id
    LIMIT :limit
  SQL

  TopicIdsByAuthor = column <<~SQL
    SELECT id FROM topics WHERE user_id = :user_id ORDER BY id
  SQL

  MarkRead = value <<~SQL
    INSERT INTO topic_users (topic_id, user_id, last_read_post_number)
    VALUES (:topic_id, :viewer, :post_number)
    ON CONFLICT (topic_id, user_id) DO UPDATE
      SET last_read_post_number = GREATEST(topic_users.last_read_post_number, EXCLUDED.last_read_post_number)
    RETURNING last_read_post_number
  SQL

  RenameUser = exec <<~SQL
    UPDATE users SET name = :name WHERE id = :id
  SQL
end
