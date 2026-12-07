# frozen_string_literal: true

require "mini_sql"
require_relative "tuples"

class MiniSqlRunner
  ID = "mini-sql"
  ROLE = "Application comparison: prepared SQL, row objects, tag tuples summed by topic."
  NAME = "mini_sql, prepared"

  USER = "SELECT id, username, name, trust_level, created_at FROM users WHERE id = :id"
  TOPICS = <<~SQL
    SELECT t.id, t.title, c.name AS category, u.username AS author, t.highest_post_number, tu.last_read_post_number
    FROM topics t JOIN categories c ON c.id = t.category_id JOIN users u ON u.id = t.user_id
    LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = :viewer
    WHERE t.visible AND t.deleted_at IS NULL AND (NOT c.restricted OR EXISTS (
      SELECT 1 FROM category_visibilities cv WHERE cv.category_id = c.id AND cv.user_id = :viewer))
    ORDER BY t.created_at DESC, t.id DESC LIMIT :limit
  SQL
  TAGS = "SELECT tt.topic_id, tags.name FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id WHERE tt.topic_id = ANY(:ids::int[]) ORDER BY tt.topic_id, tt.tag_id"
  POSTS = "SELECT id, topic_id, post_number, user_id, raw, like_count, created_at FROM posts WHERE id > :after ORDER BY id LIMIT :limit"

  def initialize
    @sql = MiniSql::Connection.get(PG.connect).prepared
    @ints = PG::TextEncoder::Array.new(elements_type: PG::TextEncoder::Integer.new, needs_quotation: false)
  end

  def user(id)
    u = user_row(id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    topics = topic_rows(viewer, limit)
    tags = Hash.new(0)
    tag_rows(topics.map(&:id)).each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      unread = t.last_read_post_number.nil? || t.last_read_post_number < t.highest_post_number
      sum += t.id + t.title.bytesize + t.category.bytesize + t.author.bytesize + tags[t.id] + (unread ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    post_rows(after, limit).each do |p|
      sum += p.id + p.topic_id + p.post_number + p.user_id + p.raw.bytesize + p.like_count + p.created_at.to_i
    end
    sum
  end

  def user_values(id)
    u = user_row(id)
    [u.id, u.username, u.name, u.trust_level, u.created_at]
  end

  def topic_values(viewer, limit)
    topics = topic_rows(viewer, limit)
    rows = topics.map { |t| [t.id, t.title, t.category, t.author, t.highest_post_number, t.last_read_post_number] }
    TopicValues.join(rows, tag_rows(topics.map(&:id)))
  end

  def post_values(after, limit)
    post_rows(after, limit).map { |p| [p.id, p.topic_id, p.post_number, p.user_id, p.raw, p.like_count, p.created_at] }
  end

  private

  def user_row(id) = @sql.query(USER, id: id).first
  def topic_rows(viewer, limit) = @sql.query(TOPICS, viewer: viewer, limit: limit)
  def tag_rows(ids) = @sql.query_array(TAGS, ids: @ints.encode(ids))
  def post_rows(after, limit) = @sql.query(POSTS, after: after, limit: limit)
end
