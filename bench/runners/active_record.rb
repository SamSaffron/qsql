# frozen_string_literal: true

require "active_record"
require_relative "tuples"

module AR
  class Record < ActiveRecord::Base
    self.abstract_class = true
  end

  class User < Record; end
  class Category < Record; end
  class Tag < Record; end

  class TopicTag < Record
    belongs_to :tag
  end

  class TopicUser < Record; end

  class Topic < Record
    belongs_to :category
    belongs_to :user
    has_many :topic_tags
    has_many :tags, through: :topic_tags
    scope :visible_to, lambda { |viewer|
      joins(:category).where(visible: true, deleted_at: nil).where(<<~SQL, viewer)
        NOT categories.restricted OR EXISTS (
          SELECT 1 FROM category_visibilities cv WHERE cv.category_id = categories.id AND cv.user_id = ?)
      SQL
    }
  end

  class Post < Record
    belongs_to :user
  end

  def self.connect
    Record.establish_connection(adapter: "postgresql", host: ENV.fetch("PGHOST"), port: ENV.fetch("PGPORT"),
                                database: ENV.fetch("PGDATABASE"), username: ENV.fetch("PGUSER"))
  end
end

# The way most Rails code is written: models, scopes and preload.
class ActiveRecordRunner
  ID = "ar-models"
  NAME = "ActiveRecord, models + preload"
  ROLE = "Application comparison: full models, scopes and association preload, plus one read-state query."

  def initialize = AR.connect

  def user(id)
    u = user_row(id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    topics = topic_rows(viewer, limit)
    read = read_states(topics, viewer)
    sum = 0
    topics.each do |t|
      last_read = read[t.id]
      sum += t.id + t.title.bytesize + t.category.name.bytesize + t.user.username.bytesize + (last_read.nil? || last_read < t.highest_post_number ? 1 : 0)
      t.tags.each { |tag| sum += tag.name.bytesize }
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    post_relation(after, limit).each do |p|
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
    read = read_states(topics, viewer)
    topics.map do |t|
      last_read = read[t.id]
      [t.id, t.title, t.category.name, t.user.username, t.highest_post_number, last_read,
       TopicValues.unread?(t.highest_post_number, last_read), t.tags.map(&:name).sort]
    end
  end

  def post_values(after, limit)
    post_relation(after, limit).map { |p| [p.id, p.topic_id, p.post_number, p.user_id, p.raw, p.like_count, p.created_at] }
  end

  private

  def user_row(id) = AR::User.find(id)

  def topic_rows(viewer, limit)
    AR::Topic.visible_to(viewer).order(created_at: :desc, id: :desc).limit(limit).preload(:user, :category, :tags).to_a
  end

  def read_states(topics, viewer)
    AR::TopicUser.where(topic_id: topics.map(&:id), user_id: viewer).pluck(:topic_id, :last_read_post_number).to_h
  end

  def post_relation(after, limit) = AR::Post.where("id > ?", after).order(:id).limit(limit)
end

# ActiveRecord written for speed: the same joins as the SQL runners, read with pluck. No models are built.
class ActiveRecordPluckRunner
  include TupleWork

  ID = "ar-pluck"
  NAME = "ActiveRecord, joins + pluck"
  ROLE = "Application comparison: projected joins via pick/pluck, no models, uses the array consumer."

  def initialize = AR.connect

  def user_values(id) = AR::User.where(id: id).pick(:id, :username, :name, :trust_level, :created_at)

  private

  def topic_rows(viewer, limit)
    AR::Topic.visible_to(viewer).joins(:user)
             .joins(AR::Topic.sanitize_sql(["LEFT JOIN topic_users tu ON tu.topic_id = topics.id AND tu.user_id = ?", viewer]))
             .order(created_at: :desc, id: :desc).limit(limit)
             .pluck(:id, :title, "categories.name", "users.username", :highest_post_number, "tu.last_read_post_number")
  end

  def tag_rows(ids)
    AR::TopicTag.joins(:tag).where(topic_id: ids).order(:topic_id, :tag_id).pluck(:topic_id, "tags.name")
  end

  def post_rows(after, limit)
    AR::Post.where("id > ?", after).order(:id).limit(limit)
            .pluck(:id, :topic_id, :post_number, :user_id, :raw, :like_count, :created_at)
  end
end
