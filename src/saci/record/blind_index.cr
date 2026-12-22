require "../crypto"

module Saci
  module Record
    class Base
      # Column that stores the blind index for attribute *name*, or nil.
      def self.__saci_blind_index_column(name : String) : String?
        nil
      end

      # Stored values that match *value* for blind-indexed attribute
      # *name* (one per key version), or nil when *name* has no index.
      def self.__saci_blind_index_lookup(name : String, value : String) : Array(String)?
        nil
      end

      # Matches a value without storing it: keeps an HMAC of the normalized
      # value in `<attr>_bidx` and never persists the clear value. Lookups
      # through the attribute go through the index.
      #
      # ```
      # class Citizen < ApplicationRecord
      #   column id : Int64, primary: true
      #   blind_index :national_id, key: :national_id_index,
      #     normalize: ->(value : String) { value.gsub(/\D/, "") }
      # end
      #
      # citizen = Citizen.create!(national_id: "123.456.789-09")
      # citizen.national_id_bidx                     # => "v1:5c0e…"
      # Citizen.find_by(national_id: "12345678909")  # => citizen
      # Citizen.exists?(national_id: ["111", "222"]) # IN over the index
      # Citizen.find(citizen.id).national_id         # => nil (never stored)
      # ```
      #
      # `key:` names an HMAC key (see `Saci::Crypto`). `normalize:` runs
      # before hashing, so formatting differences still match; a value that
      # normalizes to an empty string stores nil. The index column is
      # declared for you unless the model already declares it; `column:`
      # picks another name. `unique: true` adds a uniqueness validation on
      # the attribute (matching every key version, ignoring the record
      # itself on update, and skipping nil/empty normalized values unless
      # `allow_nil: false`); `scope:` takes a Symbol or Array of Symbols
      # that must also match. In migrations, `t.blind_index :national_id`
      # (or `add_blind_index :citizens, :national_id`) adds the column with
      # a unique index.
      #
      # Stored values carry their key version (`v1:`). After a new key
      # version is added, lookups match every version, and assigning the
      # clear value again (at the next sign-in, for example) rewrites the
      # row with the current version. An old key can be dropped once no
      # row uses its prefix. Hash conditions (`where`, `not`,
      # `find_by`, `exists?`, `find_or_create_by`) use the index; `Range`
      # conditions, raw SQL, `update_all` and `insert_all` do not.
      macro blind_index(attr, key, normalize = nil, column = nil, unique = false, scope = nil, allow_nil = nil, on = nil)
        {% col = column ? column.id.stringify : "#{attr.id}_bidx" %}
        {% name = attr.id.stringify %}
        {% unless @type.methods.any? { |m| m.name.stringify == col } %}
          column {{col.id}} : String
        {% end %}

        @{{attr.id}} : String?

        def {{attr.id}} : String?
          @{{attr.id}}
        end

        def {{attr.id}}=(value : String?) : String?
          @{{attr.id}} = value
          self.{{col.id}} = self.class.__saci_blind_index_{{attr.id}}(value)
          value
        end

        def self.__saci_blind_index_{{attr.id}}(value : String?, version : Int32? = nil) : String?
          return nil if value.nil?
          %normalized = {% if normalize %}({{normalize}}).call(value){% else %}value{% end %}
          return nil if %normalized.empty?
          Saci::Crypto.blind_index({{key.id.stringify}}, %normalized, version)
        end

        def self.__saci_blind_index_column(name : String) : String?
          return {{col}} if name == {{name}}
          {% if @type.class.methods.any? { |m| m.name == "__saci_blind_index_column" } %}
            previous_def
          {% else %}
            super
          {% end %}
        end

        def self.__saci_blind_index_lookup(name : String, value : String) : Array(String)?
          if name == {{name}}
            return Saci::Crypto.hmac_key_versions({{key.id.stringify}}).compact_map do |%version|
              __saci_blind_index_{{attr.id}}(value, %version)
            end
          end
          {% if @type.class.methods.any? { |m| m.name == "__saci_blind_index_lookup" } %}
            previous_def
          {% else %}
            super
          {% end %}
        end

        def __saci_set_attr(key : String, value : Saci::Record::Value) : Bool
          if key == {{name}}
            self.{{attr.id}} = value.nil? ? nil : value.to_s
            return true
          end
          previous_def
        end

        {% if unique %}
          {% if on %}
            {% on_s = on.id.stringify %}
            {% unless on_s == "create" || on_s == "update" %}
              {% raise "blind_index #{attr}: unsupported on: #{on} (expected :create or :update)" %}
            {% end %}
          {% end %}
          {% u_scopes = [] of ASTNode %}
          {% if scope %}
            {% if scope.is_a?(ArrayLiteral) || scope.is_a?(TupleLiteral) %}
              {% u_scopes = scope %}
            {% elsif scope.is_a?(SymbolLiteral) %}
              {% u_scopes = [scope] %}
            {% else %}
              {% raise "blind_index #{attr}: scope: expects a Symbol or Array (got #{scope})" %}
            {% end %}
          {% end %}
          def __saci_run_validations(errors : Saci::Record::Errors) : Nil
            previous_def
            {% if on %}
              if __saci_validation_context != {{on}}
                return
              end
            {% end %}
            %bidx_raw = self.{{attr.id}}
            %bidx_digest = self.class.__saci_blind_index_{{attr.id}}(%bidx_raw)
            %bidx_check = {% if allow_nil == false %}!%bidx_digest.nil? || self.{{col.id}}.nil?{% else %}!%bidx_digest.nil?{% end %}
            if %bidx_check
              %bidx_q = self.class.__saci_table_query.where({{attr.id}}: %bidx_raw)
              {% for s in u_scopes %}
                %bidx_scope_{{s.id}} = __saci_get_attr({{s.id.stringify}})
                %bidx_q = %bidx_q.where({{s.id}}: %bidx_scope_{{s.id}})
              {% end %}
              %bidx_pk = __saci_get_attr(self.class.__saci_primary_key)
              unless %bidx_pk.nil?
                %bidx_ad = Saci::Record.adapter_of(self.class.connection)
                %bidx_q = %bidx_q.where(Saci::Record.quote(self.class.__saci_primary_key, %bidx_ad) + " != ?", %bidx_pk)
              end
              if %bidx_q.exists?
                errors.add({{name}}, "has already been taken")
              end
            end
          end
        {% end %}
      end
    end

    class TableDefinition
      # `t.blind_index :national_id` adds `national_id_bidx` (VARCHAR(255))
      # and a unique index on it. Pass `unique: false` to allow repeats.
      def blind_index(attr : String | Symbol, unique : Bool = true, column : String | Symbol | Nil = nil)
        name = (column || "#{attr}_bidx").to_s
        string(name)
        index(name, unique: unique)
      end
    end

    class Migration
      # Adds a blind index column (and its index) to an existing table.
      def add_blind_index(table : String | Symbol, attr : String | Symbol, unique : Bool = true, column : String | Symbol | Nil = nil) : Nil
        name = (column || "#{attr}_bidx").to_s
        add_column(table, name, :string)
        add_index(table, name, unique: unique)
      end
    end
  end
end
