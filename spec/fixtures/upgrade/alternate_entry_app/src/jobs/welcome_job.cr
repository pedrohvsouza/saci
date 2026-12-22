class WelcomeJob < Saci::Job::Base
  def perform(payload : JSON::Any) : Nil
  end
end
