require "saci"
require "saci/job"
require "./models/application_record"
require "./models/**"

WelcomeJob.perform_later({id: 1})
puts Saci::Storage.valid_key?("ab/cd/deadbeef")
