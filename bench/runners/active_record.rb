# frozen_string_literal: true

require "active_record"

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
  NAME = "ActiveRecord, models + preload"

  def initialize = AR.connect

  def user(id)
    u = AR::User.find(id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    topics = AR::Topic.visible_to(viewer).order(created_at: :desc, id: :desc).limit(limit).preload(:user, :category, :tags).to_a
    read = AR::TopicUser.where(topic_id: topics.map(&:id), user_id: viewer).pluck(:topic_id, :last_read_post_number).to_h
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
    AR::Post.where("id > ?", after).order(:id).limit(limit).each do |p|
      sum += p.id + p.topic_id + p.post_number + p.user_id + p.raw.bytesize + p.like_count + p.created_at.to_i
    end
    sum
  end
end

# ActiveRecord written for speed: the same joins as the SQL runners, read with pluck. No models are built.
class ActiveRecordPluckRunner
  NAME = "ActiveRecord, joins + pluck"

  def initialize = AR.connect

  def user(id)
    u = AR::User.where(id: id).pick(:id, :username, :name, :trust_level, :created_at)
    u[0] + u[1].bytesize + (u[2] ? u[2].bytesize : 0) + u[3] + u[4].to_i
  end

  def topic_list(viewer, limit)
    topics = AR::Topic.visible_to(viewer).joins(:user)
                      .joins(AR::Topic.sanitize_sql(["LEFT JOIN topic_users tu ON tu.topic_id = topics.id AND tu.user_id = ?", viewer]))
                      .order(created_at: :desc, id: :desc).limit(limit)
                      .pluck(:id, :title, "categories.name", "users.username", :highest_post_number, "tu.last_read_post_number")
    tags = Hash.new(0)
    AR::TopicTag.joins(:tag).where(topic_id: topics.map(&:first)).order(:topic_id, :tag_id).pluck(:topic_id, "tags.name")
                .each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      sum += t[0] + t[1].bytesize + t[2].bytesize + t[3].bytesize + tags[t[0]] + (t[5].nil? || t[5] < t[4] ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    AR::Post.where("id > ?", after).order(:id).limit(limit)
            .pluck(:id, :topic_id, :post_number, :user_id, :raw, :like_count, :created_at)
            .each { |p| sum += p[0] + p[1] + p[2] + p[3] + p[4].bytesize + p[5] + p[6].to_i }
    sum
  end
end
