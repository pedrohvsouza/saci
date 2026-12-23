require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/job"

JOB_WORKER_DB_PATH = File.join(Dir.tempdir, "saci_job_db_worker_#{Process.pid}.db")

class WorkerProbeJob < Saci::Job::Base
  @@ran = [] of Int64
  @@active = 0
  @@max_active = 0
  @@mutex = Mutex.new

  def self.ran : Array(Int64)
    @@mutex.synchronize { @@ran.dup }
  end

  def self.max_active : Int32
    @@mutex.synchronize { @@max_active }
  end

  def self.reset! : Nil
    @@mutex.synchronize do
      @@ran.clear
      @@active = 0
      @@max_active = 0
    end
  end

  def perform(payload : JSON::Any) : Nil
    @@mutex.synchronize do
      @@active += 1
      @@max_active = @@active if @@active > @@max_active
    end
    if ms = payload["sleep_ms"]?.try(&.as_i?)
      sleep ms.milliseconds
    end
    @@mutex.synchronize do
      @@active -= 1
      @@ran << (payload["id"]?.try(&.as_i64?) || -1_i64)
    end
  end
end

private def worker_wait_until(timeout : Time::Span = 5.seconds, & : -> Bool) : Bool
  deadline = Time.instant + timeout
  until yield
    return false if Time.instant > deadline
    sleep 10.milliseconds
  end
  true
end

describe "Saci::Job::Db.start_worker" do
  db = uninitialized DB::Database
  previous_adapter = :async

  before_all do
    File.delete(JOB_WORKER_DB_PATH) if File.exists?(JOB_WORKER_DB_PATH)
    db = DB.open("sqlite3://#{JOB_WORKER_DB_PATH}")
    previous_adapter = Saci::Job.queue_adapter
    Saci::Job::Db.configure(db: db, concurrency: 2)
    Saci::Job::Db.ensure_schema!(db)
    Saci::Job.queue_adapter = :db
  end

  after_all do
    Saci::Job::Db.stop_worker(1.second)
    Saci::Job.queue_adapter = previous_adapter
    Saci::Job::Db.configure
    db.close
    File.delete(JOB_WORKER_DB_PATH) if File.exists?(JOB_WORKER_DB_PATH)
  end

  before_each do
    Saci::Job::Db.stop_worker(1.second)
    Saci::Job::Db.clear_all!(db)
    WorkerProbeJob.reset!
  end

  it "runs queued jobs in the background and stops cleanly" do
    5.times { |i| WorkerProbeJob.perform_later({id: i}) }
    Saci::Job::Db.pending_count(db).should eq(5)

    worker = Saci::Job::Db.start_worker(poll_interval: 20.milliseconds)
    worker.running?.should be_true
    Saci::Job::Db.worker_running?.should be_true
    Saci::Job::Db.start_worker.should be(worker) # idempotent while running

    worker_wait_until { WorkerProbeJob.ran.size == 5 }.should be_true
    WorkerProbeJob.ran.sort.should eq([0_i64, 1_i64, 2_i64, 3_i64, 4_i64])
    worker_wait_until { Saci::Job::Db.pending_count(db) == 0 }.should be_true
    Saci::Job::Db.processes(db).map(&.[:worker_id]).should contain(Saci::Job::Db.worker_id)

    Saci::Job::Db.stop_worker.should be_true
    worker.running?.should be_false
    Saci::Job::Db.worker_running?.should be_false
    Saci::Job::Db.processes(db).map(&.[:worker_id]).should_not contain(Saci::Job::Db.worker_id)
    Saci::Job::Db.stop_worker.should be_true # idempotent
  end

  it "never runs more than `concurrency` jobs at once" do
    6.times { |i| WorkerProbeJob.perform_later({id: i, sleep_ms: 40}) }
    Saci::Job::Db.start_worker(poll_interval: 10.milliseconds)
    worker_wait_until { WorkerProbeJob.ran.size == 6 }.should be_true
    WorkerProbeJob.max_active.should eq(2)
  end

  it "only claims from the selected queues" do
    3.times { |i| WorkerProbeJob.set(queue: "mail").perform_later({id: i}) }
    2.times { |i| WorkerProbeJob.set(queue: "reports").perform_later({id: 10 + i}) }
    Saci::Job::Db.start_worker(poll_interval: 10.milliseconds, queues: ["mail"])
    worker_wait_until { WorkerProbeJob.ran.size == 3 }.should be_true
    sleep 100.milliseconds
    WorkerProbeJob.ran.sort.should eq([0_i64, 1_i64, 2_i64])
    Saci::Job::Db.pending_count(db, queue: "reports").should eq(2)
  end

  it "wakes for jobs enqueued in this process instead of waiting a full poll" do
    worker = Saci::Job::Db.start_worker(poll_interval: 30.seconds)
    sleep 50.milliseconds # first poll done: nothing to claim, now waiting
    WorkerProbeJob.perform_later({id: 42})
    worker_wait_until(2.seconds) { WorkerProbeJob.ran == [42_i64] }.should be_true
    worker.running?.should be_true
  end

  it "picks up jobs enqueued later by another process on the next poll" do
    Saci::Job::Db.start_worker(poll_interval: 20.milliseconds)
    sleep 50.milliseconds
    # A direct insert does not wake the worker, like an enqueue from
    # another process.
    Saci::Job::Db.enqueue("WorkerProbeJob", "default", {id: 7}.to_json)
    worker_wait_until { WorkerProbeJob.ran == [7_i64] }.should be_true
  end

  it "is stopped by graceful shutdown after in-flight jobs finish" do
    WorkerProbeJob.perform_later({id: 1, sleep_ms: 150})
    worker = Saci::Job::Db.start_worker(poll_interval: 10.milliseconds)
    worker_wait_until { Saci::Job::Db.running_jobs == 1 }.should be_true

    shutdown = Saci::Deploy::GracefulShutdown.new(timeout: 1.second)
    shutdown.shutdown!.should be_true # runs the global hook start_worker registered

    worker.running?.should be_false
    WorkerProbeJob.ran.should eq([1_i64]) # the running job was allowed to finish
    Saci::Job::Db.running_jobs.should eq(0)

    # A job enqueued after the stop stays queued.
    WorkerProbeJob.perform_later({id: 2})
    sleep 50.milliseconds
    WorkerProbeJob.ran.should eq([1_i64])
    Saci::Job::Db.pending_count(db).should eq(1)
  end

  it "reports a job left running past the stop timeout" do
    WorkerProbeJob.perform_later({id: 3, sleep_ms: 300})
    Saci::Job::Db.start_worker(poll_interval: 10.milliseconds)
    worker_wait_until { Saci::Job::Db.running_jobs == 1 }.should be_true
    Saci::Job::Db.stop_worker(20.milliseconds).should be_false
    worker_wait_until { WorkerProbeJob.ran == [3_i64] }.should be_true
  end

  it "rejects a non-positive poll interval" do
    expect_raises(ArgumentError, /poll_interval/) do
      Saci::Job::Db::Worker.new(poll_interval: Time::Span.zero)
    end
  end
end
