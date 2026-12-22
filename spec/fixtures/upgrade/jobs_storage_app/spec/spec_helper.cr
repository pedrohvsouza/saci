require "spec"
# Select the test environment before the env files load.
ENV["APP_ENV"] = "test"
require "saci"
require "file_utils"
require "../src/models/application_record"
require "../src/jobs/application_job"
require "../src/models/**"
require "../src/jobs/**"

Saci::Job.queue_adapter = :test
