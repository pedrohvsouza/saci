require "ecr/processor"

filename = ARGV[0]
buffer_name = ARGV[1]

begin
  source = File.read(filename)
  source = source.gsub(/(<%-?\s*case\b[\s\S]*?%>)(\s+)(?=<%-?\s*when\b)/) { "#{$1}<%#{$2}%>" }
  puts ECR.process_string(source, filename, buffer_name)
rescue ex : File::Error
  STDERR.puts ex.message
  exit 1
end
