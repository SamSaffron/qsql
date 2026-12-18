# frozen_string_literal: true

require "prism"

module Qsql
  # Read a static Ruby constant path without looking up any constants. Ruby
  # 3.3's bundled Prism stores the last segment on a separate child node.
  module ConstantPath
    def self.leaf(node) = node.respond_to?(:name) ? node.name : node.child.name

    # [absolute, parts], or nil for a dynamic receiver. Only resolve self::X
    # when the caller knows the enclosing namespace.
    def self.read(node, namespace = nil)
      case node
      when Prism::ConstantReadNode then [false, [node.name]]
      when Prism::ConstantPathNode
        name = leaf(node)
        return [true, [name]] unless node.parent
        return [true, namespace + [name]] if Prism::SelfNode === node.parent && namespace&.all?(Symbol)

        absolute, parts = read(node.parent, namespace)
        [absolute, parts + [name]] if parts
      end
    end
  end
  private_constant :ConstantPath
end
