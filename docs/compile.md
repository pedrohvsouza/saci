# Compile time

Crystal's semantic phase is not incremental: every rebuild re-analyzes
everything reachable from the app's `main`. What matters most for compile
time is therefore which methods and generic instantiations are reachable, not
just what files are required.

## Measuring

`bench/compile/measure.sh` generates a smoke-suite app with the Saci CLI,
builds it twice with `--stats` (cold cache, then warm after touching a file),
and reports wall time, semantic/codegen phases, total symbols, symbols by
`Saci::<Module>` and by base type, plus `Record::Value` union usage, for both
the generated app and a copy of CityWizard. See `bench/compile/README.md`.

## Keeping unused features out of the binary

Requiring a feature file defines its classes, but those definitions only
become functions in the binary when some code reaches them:

- A runtime statement in a class body runs at boot and is reachable even if
  the app never uses that class. Registries built by `macro inherited` (for
  example `Record::Base` per-model polymorphic/STI hooks and
  `GraphQL::ObjectType` registration) used to create closures per model/type
  at startup. Model classes now register class objects and build fetch
  closures on first use; GraphQL registers its built-in and app types from a
  method whose macro loop expands only when the registry is actually
  consulted. STI models register only when the model actually has an
  inheritance column, instead of registering every model's factory/columns
  closures.
- Per-model `SqlCache` objects are created on first use instead of for every
  loaded model (including framework models).
- Column-type converters (`Saci::Vector` and `Saci::Geo::*`) are registered
  by `ensure_column_type_registered`/`Saci::Record.type_for` only when a model
  declares such a column or the converter is requested. Their value wrappers
  (`VectorValue`/`GeoValue`) and converters are non-generic, so an app that
  never uses vector/geometry columns does not instantiate `Type(Saci::Vector)`,
  `Type(Saci::Geo::*)` or `TypedValue(...)` for them.
- Auditing, auth configs, cache/throttle stores, recurring entries and run
  state, OTP settings/state, cable pool settings and job registries keep their
  settings in plain class variables initialized on first access, so requiring
  the files does not run their initializers at boot.

When adding a feature that self-registers, prefer a lazy accessor or a method
whose body is reached from the feature's own entry points over a top-level or
class-body call. A `macro finished` hook is only useful for compile-time
decisions; code emitted by it still runs at boot.

## Measured results

Measurements on the generated smoke app (before -> after) and CityWizard are
recorded in the compile-time task report. Representative generated-app
changes (cold/warm times subject to shared-host load):

- Functions: 35,038 -> 32,485 (-7.3%).
- Warm wall: 32.9s -> 25.5s; semantic main 7.15s -> 5.34s; codegen
  `crystal` 9.01s -> 5.59s.
- Major module symbol counts: GraphQL 967 -> 69, Vector 150 -> 15,
  Record 4,108 -> 3,531, Auth 77 -> 7, Recurring 51 -> 4, OTP 62 -> 21,
  Job 488 -> 451, Policy 8 -> 0, Audit 12 -> 2.
- CityWizard: functions 60,887 -> 58,517; GraphQL 1,828 -> 69, Geo 1,196 ->
  342, Record 8,686 -> 4,332; warm wall 64.2s -> 60.5s.
- `Record::Value` union: symbols whose signatures mention the expanded union
  went from 954 -> 839 in the generated app (generic `TypedValue` symbols
  130 -> 0) and 1,447 -> 1,217 in CityWizard (182 -> 0). The residual
  `CustomValue+` signatures (747 app, 1,216 CityWizard) are the main
  remaining union cost; changing the public `Value` alias to drop
  `CustomValue` would be a breaking API change and is listed as an option in
  the task report rather than implemented.

## Optional explicit requires

Features that are not loaded by `require "saci"` (for example `saci/geo` and
`saci/job_dashboard`) already cost nothing when unused. Making the always
loaded GraphQL, Mailbox, Office, OpenAPI, Audit, ActionText, Fetch, Recurring
or Storage files explicit requires would remove their parse and top-level
macro-expansion cost, but breaks apps that reference those constants with
only `require "saci"`. The lazy-registration changes keep them non-breaking.
