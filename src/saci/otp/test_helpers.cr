module Saci
  module OTP
    # Spec helpers for code-based sign-in. Use the `:test` adapter:
    #
    # ```
    # include Saci::OTP::TestHelpers
    #
    # Saci::OTP.delivery_method = :test
    # assert_otp_sent { post "/login/phone", form: {"phone" => "+5519999990000"} }
    # post "/login/code", form: {"phone" => "+5519999990000", "code" => last_otp_code("+5519999990000").not_nil!}
    # ```
    module TestHelpers
      class AssertionFailed < Exception
      end

      def last_otp_code(to : String? = nil) : String?
        OTP.last_code(to)
      end

      def last_otp_message(to : String? = nil) : OTP::Message?
        OTP.last_delivery(to)
      end

      def assert_otp_sent(count : Int32 = 1, &) : Nil
        before = OTP.deliveries.size
        yield
        actual = OTP.deliveries.size - before
        raise AssertionFailed.new("Expected #{count} OTP message(s), got #{actual}") unless actual == count
      end

      def assert_no_otp_sent(&) : Nil
        assert_otp_sent(0) { yield }
      end
    end
  end
end
