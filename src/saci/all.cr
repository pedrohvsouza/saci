# Loads the framework core plus every opt-in feature.
#
# Use this as the one-line upgrade path for apps that used every subsystem
# before the features became explicit requires:
#
# ```
# require "saci/all"
# ```
require "../saci"
require "./job"
require "./storage"
require "./mailbox"
require "./recurring"
require "./otp"
require "./otp/providers"
require "./graphql"
require "./office"
require "./fetch"
require "./openapi"
require "./rich_text"
require "./audit"
require "./search"
require "./sitemap"
require "./seo"
require "./mailer/providers"
require "./system_test"
require "./ci"

# Existing optional modules whose dependencies are part of the core/stdlib
# and are therefore safe to load everywhere. `saci/geo` only builds SQL and
# type metadata (the app still requires `pg` to connect to PostgreSQL), and
# the DB-backed cache/throttle, cable helpers and N+1 detector depend only
# on core classes.
require "./geo"
require "./cache_db"
require "./cache_redis"
require "./throttle_db"
require "./throttle_redis"
require "./cable_record"
require "./cable_solid"
require "./cable_wake"
require "./cable_testing"
require "./n_plus_one"
