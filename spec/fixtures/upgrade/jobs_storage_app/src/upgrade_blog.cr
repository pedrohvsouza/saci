# 0.13-style entrypoint: no opt-in feature requires yet.
require "saci"
require "file_utils"
require "./models/application_record"
require "./jobs/application_job"
require "./models/**"
require "./jobs/**"

if Saci::Job.queue_adapter == :db
  Saci::Job::Db.start_worker(poll_interval: 1.second)
end

PublishJob.perform_later({id: 1})
puts Saci::Storage.valid_key?("ab/cd/deadbeef")
