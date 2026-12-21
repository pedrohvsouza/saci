require "./mailer"

module Saci
  module Mailer
    class Mail
      # Render now, deliver later. `wait:`/`wait_until:` are forwarded to
      # `Job.set`; `queue:` is persisted in the payload and used directly by
      # the durable (`:db` and `:redis`) adapters.
      def deliver_later(wait : Time::Span? = nil, wait_until : Time? = nil, queue : String? = nil) : Nil
        delay = wait
        if target = wait_until
          remaining = target - Time.utc
          delay = remaining > Time::Span.zero ? remaining : Time::Span.zero
        end
        payload = to_h
        payload["_queue"] = JSON::Any.new(queue) if queue
        if queue && Job.queue_adapter == :db
          run_at = Time.utc + (delay || Time::Span.zero)
          Job::Db.enqueue("Saci::Mailer::DeliveryJob", queue, payload.to_json, run_at)
        elsif queue && Job.queue_adapter == :redis
          run_at = Time.utc + (delay || Time::Span.zero)
          Job::Redis.enqueue("Saci::Mailer::DeliveryJob", queue, payload.to_json, run_at)
        else
          DeliveryJob.set(wait: delay).perform_later(payload)
        end
      end
    end

    # Renders the mail later through the job system (payload is the fully
    # rendered email, so any adapter — present or future — can send it).
    class DeliveryJob < Job::Base
      queue_as :mailers

      def perform(payload : JSON::Any) : Nil
        Mail.from_payload(payload).deliver_now
      end
    end

    module TestHelpers
      # Asserts that the block enqueued a delivery job whose rendered payload
      # carries the given mailer/action metadata. `mailer` may be the class or
      # its name.
      #
      # ```
      # assert_enqueued_email_with(UserMailer, :welcome) do
      #   UserMailer.with(email: "a@b.c").welcome.deliver_later
      # end
      # ```
      def assert_enqueued_email_with(mailer : Base.class, action : String | Symbol, *,
                                     params : Hash(String, String)? = nil,
                                     queue : String? = nil, &) : Nil
        assert_enqueued_email_with(mailer.name, action, params: params, queue: queue) { yield }
      end

      def assert_enqueued_email_with(mailer : String | Symbol, action : String | Symbol, *,
                                     params : Hash(String, String)? = nil,
                                     queue : String? = nil, &) : Nil
        before = Job.enqueued_jobs.size
        yield
        candidates = Job.enqueued_jobs[before..]
        expected_mailer = mailer.to_s
        expected_action = action.to_s
        found = candidates.any? do |entry|
          payload = JSON.parse(entry[:payload])
          entry[:job].includes?("Mailer::DeliveryJob") &&
            payload["_mailer"]?.try(&.as_s?) == expected_mailer &&
            payload["_action"]?.try(&.as_s?) == expected_action &&
            (queue.nil? || payload["_queue"]?.try(&.as_s?) == queue) &&
            matches_params?(payload, params)
        end
        unless found
          raise AssertionFailed.new(
            "Expected an enqueued email for #{expected_mailer}##{expected_action}, " \
            "got #{candidates.size} enqueued job(s)")
        end
      end

      def assert_enqueued_emails(count : Int32 = 1, &) : Nil
        before = Job.enqueued_jobs.size
        yield
        actual = Job.enqueued_jobs[before..].count { |entry| entry[:job].includes?("Mailer::DeliveryJob") }
        unless actual == count
          raise AssertionFailed.new("Expected #{count} enqueued email(s), got #{actual}")
        end
      end

      private def matches_params?(payload : JSON::Any, params : Hash(String, String)?) : Bool
        return true if params.nil?
        actual = payload["_params"]?.try(&.as_h?) || {} of String => JSON::Any
        params.all? do |key, value|
          actual[key]?.try(&.as_s?) == value
        end
      end
    end
  end
end
