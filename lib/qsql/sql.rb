# frozen_string_literal: true

require "set"

module Qsql
  # The one place SQL text is read. Everything that is rewritten (binds, fragments, optional markers)
  # goes through this lexer, so nothing inside a string, identifier or comment is ever touched.
  module SQL
    TOKEN = /
        (?<string>     (?<![A-Za-z0-9_])[eE]'(?:[^'\\]|\\.|'')*' | '(?:[^']|'')*' )
      | (?<identifier> "(?:[^"]|"")*" )
      | (?<line>       --[^\n]* )
      | (?<block>      \/\*(?:[^*\/]|\*(?!\/)|\/(?!\*)|\g<block>)*\*\/ )
      | (?<dollar>     \$(?<tag>(?:[A-Za-z_]\w*)?)\$.*?\$\k<tag>\$ )
      | (?<cast>       :: )
      | (?<positional> \$\d+ )
      | (?<fragment>   \{(?<fragment_name>\w+)\} )
      | (?<bind>       (?<![\w:]):(?<bind_name>[a-z_]\w*) )
    /mx

    # Names that cannot be Ruby keyword arguments, plus the two locals the generated code uses.
    RESERVED = %w[
      alias and begin break case class def defined do else elsif end ensure false for if in module
      next nil not or redo rescue retry return self super then true undef unless until when while yield
      __FILE__ __LINE__ __ENCODING__ db result _1 _2 _3 _4 _5 _6 _7 _8 _9
    ].freeze

    # Replace {name} with its fragment.
    def self.expand(sql, fragments)
      sql.gsub(TOKEN) do
        name = $~[:fragment_name] or next $&
        fragments.fetch(name) { raise DefinitionError, "unknown fragment {#{name}}; declared: #{fragments.keys.inspect}" }
      end
    end

    # Is there a /*name*/ marker outside strings and other comments?
    def self.marker?(sql, name)
      sql.scan(TOKEN) { return true if $~[:block] == "/*#{name}*/" }
      false
    end

    # All /*name*/ markers outside strings, identifiers and other comments, in appearance order.
    def self.markers(sql)
      found = []
      sql.scan(TOKEN) do
        name = $~[:block]&.[](%r{\A/\*(\w+)\*/\z}, 1)
        found << name if name && !found.include?(name)
      end
      found
    end

    # Switch each /*name*/ marker on (its SQL) or off. An off marker alone on its line takes the line with it.
    def self.switch(sql, markers, replacements)
      switched = sql.gsub(TOKEN) do
        name = $~[:block]&.[](%r{\A/\*(\w+)\*/\z}, 1)&.to_sym
        next $& unless markers.include?(name)
        replacements.fetch(name, "\0")
      end
      switched.gsub(/^[ \t]*\0[ \t]*\n/, "").delete("\0")
    end

    # Strip comments, literals, quoted identifiers and binds for keyword scans.
    def self.code(sql)
      sql.gsub(TOKEN) { $~[:cast] ? $& : " " }
    end

    # Statements that start with these only read, unless they also modify rows or lock them.
    READS = %w[select values table with explain show declare fetch move close].to_set.freeze
    SET_OPS = %w[union intersect except].to_set.freeze
    STRING_FOR_FUNCS = %w[substring overlay].to_set.freeze
    ANALYZE_SPELLING = %w[analyze analyse].to_set.freeze
    private_constant :SET_OPS, :STRING_FOR_FUNCS, :ANALYZE_SPELLING

    # nil for a read, else the word that makes it a write. Decided from the SQL, not from how the
    # query is declared: an UPDATE ... RETURNING read with `one` is still a write, and so is a SELECT
    # that takes row locks (FOR UPDATE/SHARE), which PostgreSQL refuses in a read-only transaction.
    # A function that writes (SELECT nextval(...)) cannot be seen from the text.
    def self.write_reason(sql)
      cleaned = sql.gsub(TOKEN) do
        if $~[:line] || $~[:block]
          " "
        elsif $~[:cast]
          " :: "
        else
          " 0 "
        end
      end
      tokens = cleaned.scan(/[[:alpha:]_][[:alnum:]_$]*|\d[\d_]*(?:\.[\d_]*)?(?:e[+-]?[\d_]+)?|\.\d[\d_]*(?:e[+-]?[\d_]+)?|::|[();,.*]/i).map!(&:downcase)
      statement = []
      tokens.each do |token|
        if token == ";"
          reason = statement_write_reason(statement)
          return reason if reason
          statement.clear
        else
          statement << token
        end
      end
      statement_write_reason(statement)
    end

    def self.statement_write_reason(tokens)
      return nil if tokens.empty?

      if tokens.first == "("
        close = matching_paren(tokens, 0) or return "("
        reason = statement_write_reason(tokens[1...close])
        return reason if reason
        rest = tokens[(close + 1)..]
        return nil if rest.empty?
        if SET_OPS.include?(rest.first)
          idx = %w[all distinct].include?(rest[1]) ? 2 : 1
          return statement_write_reason(rest[idx..])
        end
        return scan_query_tokens(rest, check_into: false)
      end

      first = tokens.first
      return first.upcase unless READS.include?(first)

      case first
      when "explain"
        explain_write_reason(tokens)
      when "with"
        with_write_reason(tokens)
      when "declare"
        declare_write_reason(tokens)
      when "select", "values", "table"
        scan_query_tokens(tokens, check_into: first == "select")
      end
    end
    private_class_method :statement_write_reason

    def self.explain_write_reason(tokens)
      i = 1
      analyze = false
      if tokens[i] == "("
        close = matching_paren(tokens, i) or return "EXPLAIN"
        analyze = tokens[(i + 1)...close].any? { |token| ANALYZE_SPELLING.include?(token) }
        i = close + 1
      else
        while ANALYZE_SPELLING.include?(tokens[i]) || tokens[i] == "verbose"
          analyze = true if ANALYZE_SPELLING.include?(tokens[i])
          i += 1
        end
      end
      inner = tokens[i..]
      return "EXPLAIN" if inner.nil? || inner.empty?
      statement_write_reason(inner) || (analyze ? "EXPLAIN ANALYZE" : nil)
    end
    private_class_method :explain_write_reason

    def self.declare_write_reason(tokens)
      i = 1
      return "DECLARE" unless tokens[i]
      i += 1 # cursor name
      while i < tokens.size
        if tokens[i] == "no" && tokens[i + 1] == "scroll"
          i += 2
        elsif %w[binary asensitive insensitive scroll].include?(tokens[i])
          i += 1
        else
          break
        end
      end
      return "DECLARE" unless tokens[i] == "cursor"
      i += 1
      if tokens[i] == "without" && tokens[i + 1] == "hold"
        i += 2
      elsif tokens[i] == "with" && tokens[i + 1] == "hold"
        return "DECLARE"
      end
      return "DECLARE" unless tokens[i] == "for"
      inner = tokens[(i + 1)..]
      return "DECLARE" if inner.nil? || inner.empty?
      statement_write_reason(inner)
    end
    private_class_method :declare_write_reason

    def self.with_write_reason(tokens)
      i = tokens[1] == "recursive" ? 2 : 1
      loop do
        return "WITH" unless tokens[i]
        i += 1 # CTE name
        if tokens[i] == "("
          close = matching_paren(tokens, i) or return "WITH"
          i = close + 1
        end
        return "WITH" unless tokens[i] == "as"
        i += 1
        i += 1 if tokens[i] == "not" && tokens[i + 1] == "materialized"
        i += 1 if tokens[i] == "materialized"
        return "WITH" unless tokens[i] == "("
        close = matching_paren(tokens, i) or return "WITH"
        reason = statement_write_reason(tokens[(i + 1)...close])
        return reason if reason
        i = close + 1

        if tokens[i] == "search"
          return "WITH" unless %w[breadth depth].include?(tokens[i + 1]) && tokens[i + 2] == "first" && tokens[i + 3] == "by"
          j = i + 4
          return "WITH" unless tokens[j]
          j += 1
          j += 2 while tokens[j] == ","
          return "WITH" unless tokens[j] == "set" && tokens[j + 1]
          i = j + 2
        end

        if tokens[i] == "cycle"
          j = i + 1
          return "WITH" unless tokens[j]
          j += 1
          j += 2 while tokens[j] == ","
          return "WITH" unless tokens[j] == "set" && tokens[j + 1]
          j += 2
          if tokens[j] == "to"
            j += 1
            j += 1 while j < tokens.size && tokens[j] != "default"
            return "WITH" unless tokens[j] == "default"
            j += 1
            j += 1 while j < tokens.size && tokens[j] != "using"
          end
          return "WITH" unless tokens[j] == "using" && tokens[j + 1]
          i = j + 2
        end

        break unless tokens[i] == ","
        i += 1
      end
      rest = tokens[i..]
      return "WITH" if rest.nil? || rest.empty?
      statement_write_reason(rest)
    end
    private_class_method :with_write_reason

    def self.scan_query_tokens(tokens, check_into:)
      stack = []
      i = 0
      while i < tokens.size
        tok = tokens[i]
        if tok == "("
          prev = i.positive? ? tokens[i - 1] : nil
          if tokens[i + 1] == "with" && (close = matching_paren(tokens, i))
            reason = with_write_reason(tokens[(i + 1)...close])
            return reason if reason
            i = close + 1
            next
          end
          stack << (STRING_FOR_FUNCS.include?(prev) ? :string_func : :other)
        elsif tok == ")"
          stack.pop
        elsif i.zero? || tokens[i - 1] != "."
          if check_into && tok == "into" && stack.empty?
            return "SELECT INTO"
          elsif tok == "for" && stack.last != :string_func
            if tokens[i + 1] == "update" || (tokens[i + 1] == "no" && tokens[i + 2] == "key" && tokens[i + 3] == "update")
              return "UPDATE"
            elsif tokens[i + 1] == "share" || (tokens[i + 1] == "key" && tokens[i + 2] == "share")
              return "FOR SHARE"
            end
          end
        end
        i += 1
      end
      nil
    end
    private_class_method :scan_query_tokens

    def self.matching_paren(tokens, open_index)
      depth = 0
      i = open_index
      while i < tokens.size
        if tokens[i] == "("
          depth += 1
        elsif tokens[i] == ")"
          depth -= 1
          return i if depth.zero?
        end
        i += 1
      end
      nil
    end
    private_class_method :matching_paren

    # Session control must use a separate, synchronous boundary, not a named statement.
    def self.session_reset?(sql)
      sql.gsub(TOKEN) { $~[:line] || $~[:block] ? " " : $& }
        .match?(/\A[\s;]*(?:DISCARD|DEALLOCATE(?:\s+PREPARE)?)\s+ALL[\s;]*\z/i)
    end

    # Turn :name into $1, $2 ... => [sql, [names]]
    def self.number_binds(sql)
      names = []
      numbered = sql.gsub(TOKEN) do
        raise DefinitionError, "found #{$&}; use :named binds only" if $~[:positional]
        name = $~[:bind_name]&.to_sym or next $&
        names << name unless names.include?(name)
        "$#{names.index(name) + 1}"
      end
      reserved = names.map(&:to_s) & RESERVED
      raise DefinitionError, "bind :#{reserved.first} is a reserved word in Ruby; rename it" if reserved.any?
      [numbered, names]
    end
  end
end
