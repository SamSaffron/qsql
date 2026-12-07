# frozen_string_literal: true

require_relative "../../examples/forum"
require_relative "tuples"

# Qsql the way it is meant to be used: named queries, row objects, a load plan for tags.
class QsqlRunner
  ID = "qsql-rows"
  NAME = "qsql, rows + load plan"
  ROLE = "Application comparison: named row objects, unread? and attached tag arrays via a two-query load plan."

  def initialize
    @db = Qsql.connect(PG.connect)
    Qsql.boot!(@db)
  end

  def user(id)
    u = user_row(id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    sum = 0
    topic_rows(viewer, limit).each do |t|
      sum += t.id + t.title.bytesize + t.category.bytesize + t.author.bytesize + (t.unread? ? 1 : 0)
      t.tags.each { |tag| sum += tag.bytesize }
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
    topic_rows(viewer, limit).map do |t|
      [t.id, t.title, t.category, t.author, t.highest_post_number, t.last_read_post_number, t.unread?, t.tags.sort]
    end
  end

  def post_values(after, limit)
    post_rows(after, limit).map { |p| [p.id, p.topic_id, p.post_number, p.user_id, p.raw, p.like_count, p.created_at] }
  end

  private

  def user_row(id) = Forum::UserById.call(@db, id: id)
  def topic_rows(viewer, limit) = Forum::TopicList.call(@db, viewer: viewer, limit: limit)
  def post_rows(after, limit) = Forum::PostsAfter.call(@db, after: after, limit: limit)
end

# The same SQL read as plain arrays, which is how the hand-written pg runner reads it.
module ForumTuples
  extend Qsql::Queries

  User   = tuples Forum::UserById.sql_for([])
  Topics = tuples Forum::LatestTopics.sql_for([])
  Tags   = tuples Forum::TagNames.sql_for([])
  Posts  = tuples Forum::PostsAfter.sql_for([])
end

class QsqlTuplesRunner
  include TupleWork

  ID = "qsql-tuples"
  NAME = "qsql, tuples"
  ROLE = "Matched comparison: same prepared SQL, binary tuple and tag materialization, bind encoding and consumer as pg binary."

  def initialize
    @db = Qsql.connect(PG.connect)
    Qsql.boot!(@db)
    [ForumTuples::User, ForumTuples::Topics, ForumTuples::Tags, ForumTuples::Posts].each do |query|
      raise "#{query.name} must use prepared binary results for the matched benchmark" unless @db.prepare? && query.format == 1
    end
  end

  def user_values(id) = ForumTuples::User.call(@db, id: id).first

  private

  def topic_rows(viewer, limit) = ForumTuples::Topics.call(@db, viewer: viewer, limit: limit)
  def tag_rows(ids) = ForumTuples::Tags.call(@db, topic_ids: ids)
  def post_rows(after, limit) = ForumTuples::Posts.call(@db, after: after, limit: limit)
end
