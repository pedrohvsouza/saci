require "../tenant"

module Saci
  module Tenant
    # `with_tenant(municipality)`: a record stands for its primary key.
    def self.with_tenant(record : Saci::Record::Base, &)
      with_tenant(id_of(record)) { yield }
    end

    def self.current=(record : Saci::Record::Base) : Id
      id = id_of(record)
      self.current = id
      id
    end

    def self.id_of(record : Saci::Record::Base) : Id
      value = record.__saci_get_attr(record.class.__saci_primary_key)
      case value
      when Int16                      then value.to_i32
      when Int32, Int64, String, UUID then value
      when Nil                        then raise ArgumentError.new("#{record.class.name} has no primary key value to use as tenant")
      else                                 raise ArgumentError.new("#{record.class.name} primary key #{value.inspect} cannot be a tenant id")
      end
    end
  end

  module Record
    abstract class Base
      # Column that scopes this model by tenant (`acts_as_tenant`), or nil.
      def self.__saci_tenant_column : String?
        nil
      end

      # ` AND "table"."col" = <tenant>` for a `JOIN ... ON` clause on this
      # model's table (empty when the model is not tenant-scoped).
      def self.__saci_tenant_join(quoted_table : String, ad : Adapter) : String
        col = __saci_tenant_column
        return "" if col.nil?
        Saci::Tenant.join_marker(" AND #{quoted_table}.#{Record.quote(col, ad)} = ", __saci_tenant_column_type)
      end

      def self.__saci_tenant_column_type : String?
        col = __saci_tenant_column
        col ? __saci_column_type(col).try(&.rchop("?")) : nil
      end

      # `"table"."col" = <tenant>`, nil inside `without_tenant` or for
      # models without a tenant; raises `Saci::Tenant::NoTenantSet`.
      def self.__saci_tenant_condition(ad : Adapter) : String?
        col = __saci_tenant_column
        return nil if col.nil?
        literal = Saci::Tenant.sql_literal(__saci_tenant_column_type, ad, name)
        return nil if literal.nil?
        "#{Record.quote(table_name, ad)}.#{Record.quote(col, ad)} = #{literal}"
      end

      # Rails `acts_as_tenant`: scopes every query on the model to
      # `Saci::Tenant.current` through *column* (any key type: integer,
      # string, UUID).
      #
      # ```
      # class School < ApplicationRecord
      #   column id : Int64, primary: true
      #   column municipality_code : String
      #   belongs_to :municipality, foreign_key: :municipality_code
      #   acts_as_tenant :municipality_code
      # end
      # ```
      #
      # * every query (`all`, `where`, `find`, `count`, `update_all`,
      #   `delete_all`, association readers, `includes`, symbol `joins`)
      #   adds `"schools"."municipality_code" = <current tenant>`, also
      #   after `unscoped`, `unscope(:where)`, `or` and `invert_where`;
      # * a query with no tenant raises `Saci::Tenant::NoTenantSet`,
      #   except inside `Saci::Tenant.without_tenant { }`;
      # * new records get the column from the current tenant; a value for
      #   another tenant fails validation;
      # * changing the column on a persisted record raises
      #   `Saci::Tenant::TenantImmutable`;
      # * a `belongs_to` whose foreign key is the column must point to an
      #   existing record;
      # * `insert_all` / `upsert_all` fill the column and reject rows for
      #   other tenants.
      #
      # Raw SQL (`find_by_sql`, `select_all`, `joins("...")`, `copy_from`)
      # is never scoped.
      macro acts_as_tenant(column)
        def self.__saci_tenant_column : String?
          {{column.id.stringify}}
        end

        before_validation :__saci_tenant_assign
        validate :__saci_tenant_validate
        before_save :__saci_tenant_before_save
      end

      def __saci_tenant_assign : Nil
        col = self.class.__saci_tenant_column
        return if col.nil? || !new_record?
        return unless __saci_get_attr(col).nil?
        if id = Saci::Tenant.current?
          __saci_set_attr(col, id)
        end
      end

      def __saci_tenant_validate : Nil
        col = self.class.__saci_tenant_column
        return if col.nil?
        value = __saci_get_attr(col)
        if value.nil?
          errors.add(col, "can't be blank")
          return
        end
        return unless new_record?
        current = Saci::Tenant.current?
        if current && !Saci::Tenant.same?(current, value)
          errors.add(col, "does not match the current tenant")
          return
        end
        __saci_tenant_validate_owner(col, value)
      end

      private def __saci_tenant_validate_owner(col : String, value : Value) : Nil
        self.class.__saci_assoc_kinds.each do |assoc, kind|
          next unless kind == :belongs_to
          meta = self.class.__saci_assoc_meta(assoc)
          next unless meta && meta.foreign_key == col
          next unless finder = meta.finder
          cached = __saci_assoc_cache[assoc]?
          next if cached.is_a?(Base) && cached.persisted?
          begin
            finder.call(value)
          rescue RecordNotFound
            errors.add(assoc, "must exist")
          end
        end
      end

      def __saci_tenant_before_save : Nil
        col = self.class.__saci_tenant_column
        return if col.nil?
        __saci_tenant_assign
        value = __saci_get_attr(col)
        if new_record?
          current = Saci::Tenant.current?
          if current && !value.nil? && !Saci::Tenant.same?(current, value)
            raise Saci::Tenant::TenantMismatch.new("#{self.class.name}##{col} is #{value.inspect}, current tenant is #{current.inspect}")
          end
        elsif __saci_attribute_changed?(col)
          raise Saci::Tenant::TenantImmutable.new("#{self.class.name}##{col} cannot change once the record is saved")
        end
      end

      def __saci_tenant_check_update!(pairs : Array(Tuple(String, Value))) : Nil
        col = self.class.__saci_tenant_column
        return if col.nil?
        pairs.each do |(name, value)|
          next unless name == col
          next if Saci::Tenant.same?(value, __saci_get_attr(col))
          raise Saci::Tenant::TenantImmutable.new("#{self.class.name}##{col} cannot change once the record is saved")
        end
      end

      # Fills the tenant column of bulk rows and rejects rows for another
      # tenant (`insert_all` / `upsert_all`).
      def self.__saci_tenant_fill_rows(rows : Array(Hash(String, Value))) : Nil
        col = __saci_tenant_column
        return if col.nil? || Saci::Tenant.unscoped?
        current = Saci::Tenant.current? || raise Saci::Tenant::NoTenantSet.new(name)
        rows.each do |row|
          value = row[col]?
          if value.nil?
            row[col] = current
          elsif !Saci::Tenant.same?(current, value)
            raise Saci::Tenant::TenantMismatch.new("#{name} row has #{col} = #{value.inspect}, current tenant is #{current.inspect}")
          end
        end
      end
    end
  end
end
