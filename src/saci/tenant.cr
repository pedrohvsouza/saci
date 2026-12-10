require "uuid"
require "json"

class Fiber
  @__saci_tenant : Saci::Tenant::Entry = nil

  def __saci_tenant : Saci::Tenant::Entry
    @__saci_tenant
  end

  def __saci_tenant=(entry : Saci::Tenant::Entry) : Saci::Tenant::Entry
    @__saci_tenant = entry
  end
end

module Saci
  # Row-level tenant scoping (Rails `acts_as_tenant` style).
  #
  # ```
  # class School < ApplicationRecord
  #   column id : Int64, primary: true
  #   column municipality_code : String
  #   acts_as_tenant :municipality_code
  # end
  #
  # Saci::Tenant.with_tenant("3556206") do
  #   School.count                        # WHERE "schools"."municipality_code" = '3556206'
  #   School.create!(name: "EMEF Centro") # municipality_code filled in
  # end
  #
  # School.count                                 # raises Saci::Tenant::NoTenantSet
  # Saci::Tenant.without_tenant { School.count } # every tenant
  # ```
  #
  # The current tenant lives on the running fiber, so concurrent requests
  # and jobs never see each other's tenant, and a fiber started with
  # `spawn` starts without one. The router clears it around every request,
  # and jobs enqueued inside a tenant run inside the same tenant.
  module Tenant
    alias Id = Int32 | Int64 | String | UUID

    # Marks `without_tenant` on the fiber.
    struct Bypass
    end

    alias Entry = Id | Bypass | Nil

    class Error < Exception
    end

    # A tenant model was queried with no current tenant, outside
    # `without_tenant`.
    class NoTenantSet < Error
      def initialize(model : String? = nil)
        target = model ? "#{model} is scoped by tenant" : "this query is scoped by tenant"
        super("#{target} and no tenant is set: wrap the code in Saci::Tenant.with_tenant(id) { } " \
              "(or Saci::Tenant.without_tenant { } to reach every tenant)")
      end
    end

    # A persisted record's tenant column was changed.
    class TenantImmutable < Error
    end

    # A row was written for a tenant other than the current one.
    class TenantMismatch < Error
    end

    def self.current : Id
      current? || raise NoTenantSet.new
    end

    def self.current? : Id?
      entry = Fiber.current.__saci_tenant
      entry.is_a?(Bypass) ? nil : entry
    end

    def self.current=(id : Id?) : Id?
      Fiber.current.__saci_tenant = id
      id
    end

    def self.set?(entry : Entry = Fiber.current.__saci_tenant) : Bool
      !entry.nil? && !entry.is_a?(Bypass)
    end

    # True inside `without_tenant`.
    def self.unscoped? : Bool
      Fiber.current.__saci_tenant.is_a?(Bypass)
    end

    def self.with_tenant(id : Id?, &)
      swap(id) { yield }
    end

    def self.without_tenant(&)
      swap(Bypass.new) { yield }
    end

    def self.reset : Nil
      Fiber.current.__saci_tenant = nil
    end

    # Runs the block with no tenant and restores the previous state
    # afterwards (the router wraps each request in it).
    def self.isolate(&)
      swap(nil) { yield }
    end

    private def self.swap(entry : Entry, &)
      fiber = Fiber.current
      previous = fiber.__saci_tenant
      fiber.__saci_tenant = entry
      begin
        yield
      ensure
        fiber.__saci_tenant = previous
      end
    end

    # SQL literal for the current tenant, coerced to the column's model
    # type (`"Int64"`, `"String"`, `"UUID"`, ...). Nil inside
    # `without_tenant`; raises `NoTenantSet` when no tenant is set.
    def self.sql_literal(column_type : String?, adapter : Symbol, model : String? = nil) : String?
      entry = Fiber.current.__saci_tenant
      return nil if entry.is_a?(Bypass)
      raise NoTenantSet.new(model) if entry.nil?
      literal(entry, column_type, adapter)
    end

    def self.literal(id : Id, column_type : String?, adapter : Symbol) : String
      case column_type
      when "Int64", "Int32", "Int16"
        int = id.is_a?(Int) ? id.to_i64 : id.to_s.to_i64?
        raise ArgumentError.new("Tenant id #{id.inspect} is not an integer (tenant column is #{column_type})") if int.nil?
        int.to_s
      else
        id.is_a?(Int) && column_type.nil? ? id.to_s : quote_string(id.to_s, adapter)
      end
    end

    private def self.quote_string(value : String, adapter : Symbol) : String
      raise ArgumentError.new("Tenant id contains a NUL byte") if value.includes?('\0')
      escaped = value.gsub("'", "''")
      escaped = escaped.gsub("\\", "\\\\") if adapter == :mysql
      "'#{escaped}'"
    end

    def self.same?(a, b) : Bool
      return false if a.nil? || b.nil?
      a.to_s == b.to_s
    end

    JOIN_OPEN  = '\u0001'
    JOIN_MID   = '\u0002'
    JOIN_CLOSE = '\u0003'
    JOIN_MARK  = /\x01([^\x01\x02\x03]*)\x02([^\x01\x02\x03]*)\x03/

    # Placeholder for a tenant condition inside a `JOIN ... ON` clause,
    # resolved when the query runs (see `resolve_joins`).
    def self.join_marker(condition_prefix : String, column_type : String?) : String
      "#{JOIN_OPEN}#{condition_prefix}#{JOIN_MID}#{column_type}#{JOIN_CLOSE}"
    end

    def self.resolve_joins(sql : String, adapter : Symbol) : String
      return sql unless sql.includes?(JOIN_OPEN)
      sql.gsub(JOIN_MARK) do |_, match|
        if literal = sql_literal(match[2].presence, adapter)
          "#{match[1]}#{literal}"
        else
          ""
        end
      end
    end

    JOB_KEY      = "_saci_tenant"
    JOB_TYPE_KEY = "_saci_tenant_type"
    JOB_BODY_KEY = "_saci_payload"

    # Wraps a job payload with the current tenant (unchanged when no
    # tenant is set).
    def self.wrap_job_payload(payload_json : String) : String
      id = current?
      return payload_json if id.nil?
      type = case id
             when Int32 then "Int32"
             when Int64 then "Int64"
             when UUID  then "UUID"
             else            "String"
             end
      JSON.build do |json|
        json.object do
          json.field JOB_KEY, id.to_s
          json.field JOB_TYPE_KEY, type
          json.field(JOB_BODY_KEY) { json.raw payload_json }
        end
      end
    end

    # Splits a wrapped job payload into the original payload and tenant.
    def self.unwrap_job_payload(payload_json : String) : {String, Id?}
      return {payload_json, nil} unless payload_json.includes?(JOB_KEY)
      parsed = JSON.parse(payload_json)
      hash = parsed.as_h?
      return {payload_json, nil} unless hash && hash.size == 3 && hash.has_key?(JOB_BODY_KEY)
      raw = hash[JOB_KEY]?.try(&.as_s?)
      type = hash[JOB_TYPE_KEY]?.try(&.as_s?)
      return {payload_json, nil} unless raw && type
      id = case type
           when "Int32" then raw.to_i32
           when "Int64" then raw.to_i64
           when "UUID"  then UUID.new(raw)
           else              raw
           end
      {hash[JOB_BODY_KEY].to_json, id.as(Id)}
    end

    # Runs a job body inside the tenant its payload carries.
    def self.around_job(payload_json : String, & : String -> T) : T forall T
      body, id = unwrap_job_payload(payload_json)
      if id.nil?
        yield body
      else
        with_tenant(id) { yield body }
      end
    end
  end
end
