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

    # Switch each /*name*/ marker on (its SQL) or off. An off marker alone on its line takes the line with it.
    def self.switch(sql, markers, replacements)
      switched = sql.gsub(TOKEN) do
        name = $~[:block]&.[](%r{\A/\*(\w+)\*/\z}, 1)&.to_sym
        next $& unless markers.include?(name)
        replacements.fetch(name, "\0")
      end
      switched.gsub(/^[ \t]*\0[ \t]*\n/, "").delete("\0")
    end

    # Statements that start with these only read, unless they also modify rows or lock them.
    READS = %w[select values table with explain show set reset begin start commit end rollback abort
               savepoint release declare fetch move close listen unlisten prepare discard].to_set.freeze
    MODIFIES = %w[insert update delete merge].to_set.freeze

    # nil for a read, else the word that makes it a write. Decided from the SQL, not from how the
    # query is declared: an UPDATE ... RETURNING read with `one` is still a write, and so is a SELECT
    # that takes row locks (FOR UPDATE/SHARE), which PostgreSQL refuses in a read-only transaction.
    # A function that writes (SELECT nextval(...)) cannot be seen from the text.
    def self.write_reason(sql)
      words = sql.gsub(TOKEN) { $~[:bind] || $~[:cast] || $~[:positional] || $~[:fragment] ? $& : " " }.scan(/[A-Za-z_][A-Za-z0-9_$]*/).map(&:downcase)
      first = words.first or return nil
      return first.upcase unless READS.include?(first)
      words.each_with_index do |word, i|
        return word.upcase if MODIFIES.include?(word)
        return "SELECT INTO" if word == "into" && %w[select with explain].include?(first)
        return "FOR SHARE" if word == "share" && (words[i - 1] == "for" || (i >= 2 && words[i - 2, 2] == %w[for key]))
      end
      nil
    end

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
