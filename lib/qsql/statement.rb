# frozen_string_literal: true

require "digest"
require "json"

module Q
  Column = Struct.new(:name, :type, :nullable)
  Param  = Struct.new(:name, :type)

  # One concrete SQL text that PostgreSQL prepares: a query with a fixed set of optional parts.
  class Statement

    attr_reader :query, :parts, :sql, :pg_name, :params, :columns, :param_map, :result_map, :row_class

    def initialize(query, parts)
      @query = query
      @parts = parts
      @plans = {}
    end

    def label = @parts.empty? ? @query.name : "#{@query.name}[#{@parts.join(',')}]"
    def compiled? = !@params.nil?
    def custom_plan? = @query.custom_plan?
    def plans = @plans.values

    # Until compiled, the first call compiles and then re-dispatches to the generated method.
    def call(db, **binds)
      compile!(db)
      call(db, **binds)
    end

    # A load plan: this statement plus associations. Build it once and keep it in a constant.
    def with(*names)
      @plans[names] ||= Plan.new(self, names.map { |name| @query.association(name) })
    end

    def compile!(db)
      return self if compiled?
      LOCK.synchronize do
        next if compiled?
        @query.seal!
        body, names = SQL.number_binds(@query.sql_for(@parts))
        reserved = names.map(&:to_s) & SQL::RUBY_KEYWORDS
        fail!("bind :#{reserved.first} is a reserved word in Ruby; rename it") if reserved.any?
        # The name leads the text, so it shows up in pg_stat_statements and the slow query log.
        @sql = "/* #{label} */ #{body}"
        @pg_name = "q_#{Digest::SHA1.hexdigest(@sql)[0, 16]}"

        described = describe(db)
        encoders = names.each_index.map { |i| db.types.encoder(described.paramtype(i)) }
        @param_map = PG::TypeMapByColumn.new(encoders)
        @result_map = db.types.results.build_column_map(described)
        @columns = Schema.columns(db, self, described)
        params = names.each_index.map { |i| Param.new(names[i], db.types.name(described.paramtype(i))) }
        define_call(params)
        @params = params
      end
      self
    end

    def fail!(message)
      raise DefinitionError, "#{label} (#{@query.location}): #{message}"
    end

    private

    # The unnamed prepared statement: described, then replaced by the next one. Nothing to clean up.
    def describe(db)
      db.pg.prepare("", @sql)
      db.pg.describe_prepared("")
    end

    # Explicit keywords: Ruby reports a missing or unknown bind by name, and no Hash is allocated.
    INTEGERS = %w[int2 int4 int8].freeze

    def define_call(params)
      names = params.map(&:name)
      keywords = names.map { |name| "#{name}:" }.join(", ")
      strict = params.filter_map do |param|
        if INTEGERS.include?(param.type)
          "#{param.name} = Q.int(:#{param.name}, #{param.name}) unless Integer === #{param.name}"
        elsif INTEGERS.include?(param.type.delete_suffix("[]"))
          "#{param.name} = Q.ints(:#{param.name}, #{param.name})"
        end
      end
      @row_class = @query.row_class_for(self)
      body =
        case @query.arity
        when :many   then "@row_class.load(result)"
        when :one    then "@row_class.load(result).first"
        when :tuples then "result.values"
        when :column then "result.column_values(0)"
        when :value  then "result.ntuples.zero? ? nil : result.getvalue(0, 0)"
        when :exec   then "result.cmd_tuples"
        end
      instance_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def call(db#{", #{keywords}" unless names.empty?})
          #{strict.join("\n          ")}
          result = db.exec(self, [#{names.join(', ')}])
          #{body}
        ensure
          result&.clear
        end
      RUBY
    end
  end

  # A named query. It is itself the statement with no optional parts.
  class Query < Statement
    attr_reader :arity, :location

    def initialize(owner, arity, sql, location)
      super(self, [])
      @owner = owner
      @arity = arity
      @template = sql.strip
      @location = "#{location.path.delete_prefix("#{Dir.pwd}/")}:#{location.lineno}"
      @optionals = {}
      @associations = {}
      @variants = { [] => self }
      @row_blocks = []
    end

    # Queries are named by the constant they are assigned to.
    def name
      @name ||= begin
        const = @owner.constants(false).find { |c| @owner.const_get(c).equal?(self) }
        const or raise DefinitionError, "query at #{@location} must be assigned to a constant"
        "#{@owner.name}::#{const}"
      end
    end

    # Declare SQL that replaces the /*name*/ marker when the variant asks for it.
    def optional(name, sql)
      definable!
      @template.include?("/*#{name}*/") or raise DefinitionError, "#{@location}: no /*#{name}*/ marker in the SQL"
      @optionals[name] = sql.strip
      self
    end

    # The statement with these optional parts switched on. Each variant is prepared separately.
    def variant(*names)
      names = names.sort
      @variants[names] || LOCK.synchronize do
        unknown = names - @optionals.keys
        unknown.empty? or raise DefinitionError, "#{name}: unknown optional part #{unknown.first.inspect}; declared: #{@optionals.keys.inspect}"
        @variants[names] ||= Statement.new(self, names)
      end
    end

    # Load children with one extra statement: WHERE foreign_key = ANY(:bind).
    def has_many(name, child, foreign_key:, key: :id, bind: nil, pluck: nil)
      definable!
      @associations[name] = Association.new(self, name, child, key, foreign_key, bind, pluck)
      self
    end

    # Plan every call with its real values instead of reusing one prepared plan. Use it when the
    # best plan depends on the values: skewed data, or a LIMIT that swings from 1 to 10,000.
    # It costs a parse and a plan per call.
    def custom_plan
      definable!
      @custom_plan = true
      self
    end

    def custom_plan? = @custom_plan

    # Add plain Ruby methods to the generated row class.
    def row(&block)
      definable!
      @row_blocks << block
      self
    end

    def association(name)
      @associations.fetch(name) do
        raise DefinitionError, "#{self.name}: no association #{name.inspect}; declared: #{@associations.keys.inspect}"
      end
    end

    def associations = @associations

    # Every variant. The checker and boot! walk all of them.
    def all_statements
      @optionals.size <= 8 or raise DefinitionError, "#{name}: #{@optionals.size} optional parts is #{2**@optionals.size} statements; split the query"
      keys = @optionals.keys.sort
      (0..keys.size).flat_map { |n| keys.combination(n).map { |parts| variant(*parts) } }
    end

    def sql_for(parts)
      @optionals.reduce(@template) do |sql, (name, part)|
        next sql.gsub("/*#{name}*/") { part } if parts.include?(name)
        # A marker alone on its line takes the line with it.
        sql.gsub(%r{^[ \t]*/\*#{name}\*/[ \t]*\n|/\*#{name}\*/}, "")
      end
    end

    # All variants share one row class, so they must return the same columns.
    def row_class_for(statement)
      return unless %i[many one].include?(@arity)
      shape = statement.columns.map { |c| [c.name, c.type] }
      if @row_class
        shape == @row_shape or statement.fail!("returns different columns than #{name}; optional parts must not change the SELECT list")
      else
        @row_shape = shape
        @row_source = Row.source(self, statement.columns)
        @row_class = Row.build(self, @row_source, @row_blocks)
      end
      @row_class
    end

    def row_source = @row_source

    def seal! = @sealed = true

    private

    def definable!
      raise DefinitionError, "#{name} is already compiled; declare everything before Q.boot!" if @sealed
    end
  end

  # A statement plus the associations to load with it.
  class Plan
    def initialize(statement, associations)
      @statement = statement
      @associations = associations
    end

    def call(db, **binds)
      compile!(db)
      call(db, **binds)
    end

    def compile!(db)
      LOCK.synchronize do
        @statement.compile!(db)
        %i[many one].include?(@statement.query.arity) or @statement.fail!("associations need a many or one query")
        @associations.each { |association| association.compile!(db) }
        names = @statement.params.map(&:name)
        loads = @associations.each_index.map { |i| "@associations[#{i}].load(db, rows)" }
        many = @statement.query.arity == :many
        instance_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          def call(db#{names.map { |n| ", #{n}:" }.join})
            found = @statement.call(db#{names.map { |n| ", #{n}: #{n}" }.join})
            #{many ? 'rows = found' : 'return unless found; rows = [found]'}
            #{loads.join("\n            ")}
            found
          end
        RUBY
      end
      self
    end
  end

  module Schema
    OUTER_JOIN = /\b(?:left|right|full)\b/i

    # Result columns with types from Describe and nullability from the catalog.
    # Force it either way with an alias: AS "name?" is nullable, AS "name!" is not.
    def self.columns(db, statement, described)
      nulled = nil
      seen = {}
      (0...described.nfields).map do |i|
        raw = described.fname(i)
        name = raw.delete_suffix("?").delete_suffix("!")
        name.match?(/\A[a-z_][a-z0-9_]*\z/) or statement.fail!("column #{i + 1} is named #{raw.inspect}; give it a name with AS")
        statement.fail!("column #{name} is selected twice; alias one of them") if seen[name]
        seen[name] = true
        Row.method_defined?(name) and statement.fail!("column #{name} collides with a Ruby method; alias it")
        table = described.ftable(i)
        nullable =
          if raw.end_with?("?") then true
          elsif raw.end_with?("!") then false
          elsif !db.types.not_null?(db.pg, table, described.ftablecol(i)) then true
          elsif !statement.sql.match?(OUTER_JOIN) then false
          else (nulled ||= outer_joined_tables(db, statement.sql)).include?(table)
          end
        Column.new(name, db.types.name(described.ftype(i)), nullable)
      end
    end

    EVERY_TABLE = Object.new.tap { |all| def all.include?(_) = true }

    # Table oids that sit on the nullable side of an outer join in the generic plan.
    # Every table when the plan cannot be read (PostgreSQL before 16), which errs towards nullable.
    def self.outer_joined_tables(db, sql)
      plan = JSON.parse(db.pg.exec("EXPLAIN (GENERIC_PLAN, VERBOSE, FORMAT JSON) #{sql}").getvalue(0, 0))[0]["Plan"]
      tables = []
      walk = lambda do |node, nulled|
        tables << [node["Schema"], node["Relation Name"]] if nulled && node["Relation Name"]
        (node["Plans"] || []).each do |child|
          side = child["Parent Relationship"]
          walk.(child, nulled || case node["Join Type"]
                                 when "Left" then side == "Inner"
                                 when "Right" then side == "Outer"
                                 when "Full" then true
                                 end)
        end
      end
      walk.(plan, false)
      return [] if tables.empty?
      text_array = PG::TextEncoder::Array.new
      db.pg.exec_params(<<~SQL, tables.uniq.transpose.map { |list| text_array.encode(list) }).column_values(0).map(&:to_i)
        SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE (n.nspname, c.relname) IN (SELECT * FROM unnest($1::text[], $2::text[]))
      SQL
    rescue PG::Error
      EVERY_TABLE
    end
  end
end
