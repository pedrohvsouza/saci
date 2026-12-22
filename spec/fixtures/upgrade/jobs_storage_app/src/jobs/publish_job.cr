class PublishJob < ApplicationJob
  def perform(payload : JSON::Any) : Nil
  end
end
