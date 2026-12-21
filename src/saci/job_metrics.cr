require "./metrics"

module Saci
  module Metrics
    # Adds the durable job queue gauges to the core snapshot.
    def self.db_info : NamedTuple(pending: Int64?, dead: Int64?, size_bytes: Int64?)
      base = previous_def
      pending = (Saci::Job::Db.pending_count rescue nil)
      dead = (Saci::Job::Db.dead_count rescue nil)
      {pending: pending, dead: dead, size_bytes: base[:size_bytes]}
    end
  end
end
