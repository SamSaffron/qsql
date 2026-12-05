# frozen_string_literal: true

module Q
  # Turns :named binds into $1, $2 ... without touching strings, comments or ::casts.
  module SQL
    TOKEN = /
      '(?:[^']|'')*'            # string literal
      | "(?:[^"]|"")*"          # quoted identifier
      | --[^\n]*                # line comment
      | \/\*.*?\*\/             # block comment
      | \$(\w*)\$.*?\$\1\$      # dollar quoted string
      | ::                      # cast
      | (?<![\w:]):([a-z_]\w*)  # :bind
    /mx

    RUBY_KEYWORDS = %w[
      alias and begin break case class def defined do else elsif end ensure false for if in module
      next nil not or redo rescue retry return self super then true undef unless until when while yield
      db result
    ].freeze

    # => [sql_with_placeholders, [bind_names]]
    def self.number_binds(sql)
      names = []
      numbered = sql.gsub(TOKEN) do
        name = $2 or next $&
        names << name.to_sym unless names.include?(name.to_sym)
        "$#{names.index(name.to_sym) + 1}"
      end
      [numbered, names]
    end
  end
end
