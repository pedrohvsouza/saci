require "json"

module Saci
  module Mailer
    # Mailer-specific test assertions. Include it in a spec:
    #
    # ```
    # include Saci::Mailer::TestHelpers
    #
    # it "sends a welcome" do
    #   assert_emails(1) { UserMailer.welcome("a@b.c").deliver_now }
    # end
    # ```
    #
    # These helpers use `Saci::Mailer.deliveries` (the `:test` adapter) and
    # `Saci::Job.enqueued_jobs` (the `:test` queue adapter), so they are
    # intentionally framework-independent (no dependency on the Spec shard).
    module TestHelpers
      class AssertionFailed < Exception
      end

      # Asserts that the block added exactly `count` mails to the test
      # delivery collection.
      def assert_emails(count : Int32 = 1, &) : Nil
        before = Mailer.deliveries.size
        yield
        actual = Mailer.deliveries.size - before
        unless actual == count
          raise AssertionFailed.new("Expected #{count} email(s), got #{actual}")
        end
      end

      def assert_no_emails(&) : Nil
        assert_emails(0) { yield }
      end
    end
  end
end
