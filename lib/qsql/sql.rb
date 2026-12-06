# frozen_string_literal: true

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
      __FILE__ __LINE__ __ENCODING__ db result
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
    def self.switch(sql, optionals, on)
      switched = sql.gsub(TOKEN) do
        name = $~[:block]&.[](%r{\A/\*(\w+)\*/\z}, 1)&.to_sym
        next $& unless optionals.key?(name)
        on.include?(name) ? optionals[name] : "\0"
      end
      switched.gsub(/^[ \t]*\0[ \t]*\n/, "").delete("\0")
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
