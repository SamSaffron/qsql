# frozen_string_literal: true

require_relative "../../examples/forum"

# Qsql the way it is meant to be used: named queries, row objects, a load plan for tags.
class QsqlRunner
  NAME = "qsql"

  def initialize
    @db = Qsql.connect(PG.connect)
    Qsql.boot!(@db)
  end

  def user(id)
    u = Forum::UserById.call(@db, id: id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    sum = 0
    Forum::TopicList.call(@db, viewer: viewer, limit: limit).each do |t|
      sum += t.id + t.title.bytesize + t.category.bytesize + t.author.bytesize + (t.unread? ? 1 : 0)
      t.tags.each { |tag| sum += tag.bytesize }
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    Forum::PostsAfter.call(@db, after: after, limit: limit).each do |p|
      sum += p.id + p.topic_id + p.post_number + p.user_id + p.raw.bytesize + p.like_count + p.created_at.to_i
    end
    sum
  end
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
  NAME = "qsql, tuples"

  def initialize
    @db = Qsql.connect(PG.connect)
    Qsql.boot!(@db)
  end

  def user(id)
    u = ForumTuples::User.call(@db, id: id).first
    u[0] + u[1].bytesize + (u[2] ? u[2].bytesize : 0) + u[3] + u[4].to_i
  end

  def topic_list(viewer, limit)
    topics = ForumTuples::Topics.call(@db, viewer: viewer, limit: limit)
    tags = Hash.new(0)
    ForumTuples::Tags.call(@db, topic_ids: topics.map(&:first)).each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      sum += t[0] + t[1].bytesize + t[2].bytesize + t[3].bytesize + tags[t[0]] + (t[5].nil? || t[5] < t[4] ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    ForumTuples::Posts.call(@db, after: after, limit: limit).each { |p| sum += p[0] + p[1] + p[2] + p[3] + p[4].bytesize + p[5] + p[6].to_i }
    sum
  end
end
