require "./support/instrumentation"

module Saci
  module Job
    # `perform.saci` / `enqueue.saci` (Active Job style names with the Saci
    # suffix). Payload includes the job class and queue.
    def self.enqueue(job_class : Base.class, payload_json : String,
                     wait : Time::Span? = nil, queue : String? = nil,
                     priority : Int32? = nil, wait_until : Time? = nil,
                     batch_id : String? = nil, unique_mode : Symbol? = nil,
                     unique_key : String? = nil) : Nil
      started = Time.instant
      payload = Saci::Notifications::Payload{
        "job"   => job_class.name,
        "queue" => job_class.queue_name,
      }
      begin
        previous_def(job_class, payload_json, wait, queue, priority, wait_until,
          batch_id, unique_mode, unique_key)
      ensure
        Saci::Notifications.publish("enqueue.saci", payload, (Time.instant - started).total_milliseconds)
      end
    end

    # `perform.saci` is published through the job observer hook (calls inside
    # `job.cr` bind before reopens, so a `previous_def` override would miss
    # inline executions).
    Saci::Job.add_perform_observer ->(job_class : Base.class, payload_json : String, attempt : Int32) do
      Saci::Notifications.publish("perform.saci", Saci::Notifications::Payload{
        "job"     => job_class.name,
        "queue"   => job_class.queue_name,
        "attempt" => attempt,
      }, 0.0)
      nil
    end
  end
end
