# Multi-tenancy

`acts_as_tenant` scopes a model to a tenant id held in the current fiber by
`Saci::Tenant`. Every query and write on that model is filtered,
created rows receive the current tenant, and moving saved rows between
tenants raises. This guide covers declaring tenant models, setting the
tenant in requests and jobs, validation and bulk-write behavior, and the
cases that are not scoped automatically.

## Declaring a tenant model

Add a tenant column (any comparable key type: integer, string or UUID) and
declare `acts_as_tenant` with its name:

```crystal
class Municipality < ApplicationRecord
  column code : String, primary: true
  column name : String
end

class School < ApplicationRecord
  column id : Int64, primary: true
  column municipality_code : String
  column name : String

  belongs_to :municipality, foreign_key: :municipality_code
  acts_as_tenant :municipality_code
end

Saci::Tenant.without_tenant do
  Municipality.create!(code: "1234567", name: "Valley")
end

Saci::Tenant.with_tenant("1234567") do
  School.count                         # WHERE "schools"."municipality_code" = '1234567'
  School.create!(name: "Central")      # municipality_code filled in
end

School.count                                   # raises Saci::Tenant::NoTenantSet
Saci::Tenant.without_tenant { School.count }   # every tenant (ETL, admin, seeds)
```

The macro attaches tenant callbacks and validation:

- Every query on the model adds `"table"."column" = <current tenant>` when
  it runs: `all`, `where`, `find`, `find?`, `find_by`, `first`, counts and
  aggregates, `pluck`, `group`, `update_all`, `delete_all`, association
  readers, `includes`/`preload` and symbol `joins`/`left_joins`. If no
  tenant is set, running such a query raises
  `Saci::Tenant::NoTenantSet` with the model name.
- `unscoped`, `unscoped { }`, `unscope(:where)`, `or` and `invert_where`
  keep the tenant condition. Only `Saci::Tenant.without_tenant` removes it.
  A `none` relation short-circuits to empty without running SQL.
- A new record takes the tenant column from the current tenant when it is
  nil. A value for another tenant fails validation with `"does not match
  the current tenant"`. A blank tenant column fails validation with
  `"can't be blank"` (including inside `without_tenant`); a validation
  that queries a tenant model, such as a `uniqueness` check, raises
  `NoTenantSet` when no tenant is set and `without_tenant` is not active.
  Inside `without_tenant` you can assign the tenant column explicitly when
  creating seed or admin rows.
- A `belongs_to` whose foreign key is the tenant column must point to an
  existing row on a new record; otherwise validation adds
  `<association> must exist`. Other associations are unchanged.
- A persisted record's tenant column is immutable: assigning another
  value and calling `save` or `update_columns` raises
  `Saci::Tenant::TenantImmutable`, and `update_all` raises the same error
  unless it runs inside `without_tenant`. `update_all` inside
  `without_tenant` may move rows between tenants for ETL.
- `insert_all` / `upsert_all` fill the tenant column of rows that omit
  it, raise `TenantMismatch` for a row naming another tenant, and raise
  `NoTenantSet` when no tenant is set and `without_tenant` is not active.
  Inside `without_tenant` the fill is skipped, so include the tenant
  column in each row. An upsert never overwrites a conflicting row
  belonging to another tenant; conflict updates carry a tenant guard in
  SQL.
- Uniqueness validations run through tenant-scoped queries, so uniqueness
  is checked within the current tenant.

Errors are classes under `Saci::Tenant`: `NoTenantSet`, `TenantMismatch`,
`TenantImmutable` (all inherit `Saci::Tenant::Error`).

## The Saci::Tenant API

```crystal
Saci::Tenant.with_tenant("1234567") do
  Saci::Tenant.current      # => "1234567"; raises NoTenantSet when nil
  Saci::Tenant.current?     # => "1234567" or nil
  School.count
end

municipality = Municipality.find("1234567")
Saci::Tenant.with_tenant(municipality) do   # a record stands for its primary key
  School.count
end

Saci::Tenant.without_tenant do
  School.count                              # every tenant
  Saci::Tenant.unscoped?                    # => true
end

Saci::Tenant.current = "1234567"            # set for the current fiber
Saci::Tenant.reset                          # clear it
Saci::Tenant.isolate { School.count }        # run with no tenant, then restore
Saci::Tenant.current?                       # nil outside a tenant
```

`Saci::Tenant::Id` is `Int32 | Int64 | String | UUID`. `with_tenant`
accepts an id or a `Saci::Record::Base` record (using its primary key; a
nil or unsupported primary key raises `ArgumentError`). Blocks restore
the previous tenant even when they raise, so tenants nest and do not leak.
`current` returns the id or raises `NoTenantSet`; `current?` returns the
id or nil; `unscoped?` is true inside `without_tenant`; `set?` reports
whether a tenant is set (false inside `without_tenant`).

The tenant lives on the current fiber: concurrent requests and jobs
cannot see each other's tenant, and a fiber started with bare `spawn`
starts without one. `Saci.spawn` copies current attributes, time zone and
locale, not the tenant; wrap the work in `Saci::Tenant.with_tenant`
explicitly when a child fiber needs the tenant.

SQL filters coerce the tenant id to the column's declared type
(integer columns accept integer ids or numeric strings; string/UUID
columns quote and escape the value; an invalid integer raises
`ArgumentError`, and a NUL byte in a string tenant id raises). The
condition is inlined as a literal rather than a bind parameter so it can
be placed in JOIN clauses without disturbing bind order.

## Setting the tenant per request

Set it in a controller with `set_current_tenant_by`, which prepends a
before-action before all other filters, or per action with
`set_current_tenant`:

```crystal
class ApplicationController < Saci::Controller
  set_current_tenant_by { request.headers["X-Municipality"]? }
  # or: set_current_tenant_by(except: [:health]) { Municipality.find_by(slug: params["city"]?) }
end

class ReportsController < ApplicationController
  def show
    set_current_tenant(params["city"])
    render json: {tenant: current_tenant}
  end
end
```

The block may return an id, a record or nil; a nil value leaves the
request without a tenant (so tenant models raise `NoTenantSet`). The
router wraps every request dispatch in `Saci::Tenant.isolate`, so the
tenant is cleared when the request ends and never leaks to the next
request on the same fiber. `current_tenant` returns the current id or nil.

## Jobs

Jobs enqueued while a tenant is set carry the tenant in their payload and
run inside the same tenant on every adapter:

```crystal
Saci::Tenant.with_tenant("1234567") do
  TenantReportJob.perform_later({id: 42})
end
```

The test adapter exposes the enqueued tenant as
`Saci::Job.enqueued_jobs[i][:tenant]` (the payload in `[:payload]` no
longer includes the wrapper). Execution (`perform_now`, adapter workers,
`Saci::Job.execute`) unwraps the payload and runs the job inside
`Saci::Tenant.with_tenant`; after execution the previous tenant is
restored. `Saci::Tenant.wrap_job_payload(json)` and
`unwrap_job_payload(json)` expose the wrapper (`_saci_tenant`,
`_saci_tenant_type`, `_saci_payload` keys) and
`Saci::Tenant.around_job(payload) { |body| ... }` runs job bodies in the
embedded tenant.

## Not scoped automatically

Raw SQL bypasses tenant scoping entirely. Add the condition yourself:

```crystal
Saci::Tenant.with_tenant("1234567") do
  School.find_by_sql("SELECT * FROM schools WHERE municipality_code = ?", ["1234567"])
  Record.select_all("SELECT name FROM schools WHERE municipality_code = ?", ["1234567"])
  School.joins("INNER JOIN rooms ON rooms.school_id = schools.id")
end
```

This includes `find_by_sql`, `select_all`, `select_value`,
`select_values`, `select_rows`, raw string joins (`joins("...")`), and
`copy_from`. Symbol joins and `includes` are scoped because Saci builds
their SQL and adds the tenant condition to the JOIN/ON clause and preload
queries. `Record.clean_database!` / `clean_all!` also ignore tenancy (they
are database maintenance helpers).

`copy_from` is a bulk loader and does not fill or validate the tenant
column; supply the tenant column in the data or use `insert_all` /
`upsert_all` for tenant-aware bulk writes. Model validations and callbacks
are skipped by bulk methods as usual.

## Adapter differences

| Behavior | SQLite | PostgreSQL | MySQL |
|---|---|---|---|
| Identifier quoting in tenant conditions | Double quotes | Double quotes | Backticks |
| String tenant literal escaping | Single quotes doubled | Single quotes doubled | Single quotes and backslashes doubled |
| Integer and UUID tenant coercion | Same | Same | Same |
| Tenant scoping, validation errors, jobs and bulk guards | Same | Same | Same |
