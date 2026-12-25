require "./saci/ecr_macro"
require "http/server"
require "http/server/handlers/websocket_handler"
require "html"
require "json"
require "uri"

require "./saci/version"
require "./saci/dotenv"
require "./saci/unit_of_work"
require "./saci/backtrace_cleaner"
require "./saci/gc_tuner"
require "./saci/exceptions"
require "./saci/params"
require "./saci/controller"
require "./saci/router"
require "./saci/http_server"
require "./saci/server_urls"
require "./saci/application"
require "./saci/test_session"
require "./saci/system_test"
require "./saci/cable"
require "./saci/csrf"
require "./saci/secure_headers"
require "./saci/secrets"
require "./saci/crypto"
require "./saci/credentials"
require "./saci/cookies"
require "./saci/session"
require "./saci/authentication"
require "./saci/views"
require "./saci/throttle"
require "./saci/cache"
require "./saci/concurrency"
require "./saci/i18n"
require "./saci/logging"
require "./saci/page_cache"
require "./saci/smtp"
require "./saci/mailer"
require "./saci/record"
require "./saci/record/schema_check"
require "./saci/record/secure_password"
require "./saci/pagination"
require "./saci/metrics"
require "./saci/rich_text"
require "./saci/turbo"
require "./saci/frontend"
require "./saci/seo"
require "./saci/sitemap"
require "./saci/vite"
require "./saci/importmap"
require "./saci/turbo_drive"
require "./saci/stimulus"
require "./saci/framework_assets"
require "./saci/pwa"
require "./saci/serializer"
require "./saci/search"
require "./saci/audit"
require "./saci/policy"
require "./saci/policy_controller"
require "./saci/openapi"
require "./saci/tasks"
require "./saci/ci"
require "./saci/db_tasks"
require "./saci/support/all"
require "./saci/graphql"
require "./saci/office"
require "./saci/fetch"
require "./saci/optional_stubs"

module Saci
end

# Framework types resolve without the `Saci::` prefix in app code
# (`class PostsController < Controller`, `rescue Record::RecordNotFound`,
# `TestSession.serve(router)`). Names the app or the stdlib define at the
# top level win over Saci's, so an app `Session` model stays the app's and
# `Time`/`DB` stay the stdlib/crystal-db ones. Compile with
# `-Dsaci_namespaced` to keep every framework type behind `Saci::`.
{% unless flag?(:saci_namespaced) %}
  include Saci
{% end %}

Saci::Dotenv.load!
