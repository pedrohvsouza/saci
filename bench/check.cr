require "json"

DEFAULT_THRESHOLD = 10.0
MIN_BYTES_GROWTH  =  1.0
BASELINE_PATH     = "bench/baseline.json"

struct BaselineEntry
  getter bytes : Float64
  getter tolerance : Float64?

  def initialize(@bytes : Float64, @tolerance : Float64? = nil)
  end
end

struct Measurement
  getter bytes : Float64
  getter ops : Float64

  def initialize(@bytes : Float64, @ops : Float64)
  end
end

struct Row
  getter file : String
  getter scenario : String
  getter baseline : Float64?
  getter current : Float64?
  getter delta : Float64?
  getter ops : Float64?
  getter status : String

  def initialize(@file, @scenario, @baseline, @current, @delta, @ops, @status)
  end
end

alias Baseline = Hash(String, Hash(String, BaselineEntry))
alias Results = Hash(String, Hash(String, Measurement))

USAGE = <<-TEXT
Usage: bin/bench-check [options]

Builds every bench/*.cr with --release, runs it and compares bytes/op with
bench/baseline.json. Exits 1 if a scenario grows by more than the threshold.

Options:
  --quick                 run benchmarks with fewer iterations (for CI)
  --threshold PCT         allow at most PCT% more bytes/op (default 10)
  --update                rewrite bench/baseline.json from this run
  -h, --help              show this help

BENCH_THRESHOLD sets the default threshold percentage.
TEXT

def fail_with(message : String) : NoReturn
  STDERR.puts message
  exit 1
end

def parse_threshold(text : String, source : String) : Float64
  value = text.to_f64?
  unless value && value >= 0.0
    fail_with "#{source}: expected a non-negative number, got #{text.inspect}"
  end
  value
end

def json_float(value : JSON::Any, context : String) : Float64
  raw = value.raw
  if raw.is_a?(Int64)
    raw.to_f64
  elsif raw.is_a?(Float64)
    raw
  else
    fail_with "#{context}: expected a number"
  end
end

def load_baseline(path : String) : Baseline
  raw = begin
    JSON.parse(File.read(path))
  rescue ex : JSON::ParseException
    fail_with "invalid baseline #{path}: #{ex.message}"
  end
  top = raw.as_h? || fail_with "invalid baseline #{path}: expected a JSON object"
  result = Baseline.new
  top.each do |file, file_value|
    scenarios = file_value.as_h? || fail_with "invalid baseline #{path}: entries for #{file} must be an object"
    entries = Hash(String, BaselineEntry).new
    scenarios.each do |scenario, value|
      context = "#{path}: #{file} / #{scenario}"
      bytes = 0.0
      tolerance : Float64? = nil
      raw_value = value.raw
      if raw_value.is_a?(Hash)
        bytes_any = raw_value["bytes_per_op"]? || fail_with "#{context}: missing bytes_per_op"
        bytes = json_float(bytes_any, "#{context}.bytes_per_op")
        if tol_any = raw_value["tolerance"]?
          tolerance = json_float(tol_any, "#{context}.tolerance")
          fail_with "#{context}: tolerance must be non-negative" if tolerance < 0.0
        end
      else
        bytes = json_float(value, context)
      end
      fail_with "#{context}: bytes_per_op must be non-negative" if bytes < 0.0
      entries[scenario] = BaselineEntry.new(bytes, tolerance)
    end
    result[file] = entries
  end
  result
end

def format_number(value : Float64?) : String
  value ? ("%.1f" % value) : "-"
end

def format_delta(value : Float64?) : String
  value ? ("%+.1f%%" % value) : "-"
end

def write_baseline(results : Results, previous : Baseline, path : String) : Nil
  File.open(path, "w") do |io|
    JSON.build(io, indent: 2) do |json|
      json.object do
        results.keys.sort.each do |file|
          json.field file do
            json.object do
              results[file].keys.sort.each do |scenario|
                measurement = results[file][scenario]
                tolerance : Float64? = nil
                if old_file = previous[file]?
                  if old_entry = old_file[scenario]?
                    tolerance = old_entry.tolerance
                  end
                end
                if tolerance
                  json.field scenario do
                    json.object do
                      json.field "bytes_per_op", measurement.bytes
                      json.field "tolerance", tolerance
                    end
                  end
                else
                  json.field scenario, measurement.bytes
                end
              end
            end
          end
        end
      end
    end
    io << '\n'
  end
end

quick = false
update = false
threshold = DEFAULT_THRESHOLD
if env = ENV["BENCH_THRESHOLD"]?
  threshold = parse_threshold(env, "BENCH_THRESHOLD")
end

i = 0
while i < ARGV.size
  arg = ARGV[i]
  case arg
  when "--quick"
    quick = true
  when "--update"
    update = true
  when "-h", "--help"
    puts USAGE
    exit 0
  when "--threshold"
    i += 1
    fail_with "option --threshold requires a value" if i >= ARGV.size
    threshold = parse_threshold(ARGV[i], "--threshold")
  else
    if arg.starts_with?("--threshold=")
      threshold = parse_threshold(arg.lchop("--threshold="), "--threshold")
    else
      fail_with "unknown option: #{arg}\n#{USAGE}"
    end
  end
  i += 1
end

had_baseline = File.exists?(BASELINE_PATH)
baseline = if had_baseline
             load_baseline(BASELINE_PATH)
           elsif update
             Baseline.new
           else
             fail_with "missing #{BASELINE_PATH}; run bin/bench-check --update to create it"
           end

files = Dir.glob("bench/*.cr").select { |path| File.file?(path) }.sort
files.reject! { |path| path == "bench/check.cr" }
fail_with "no benchmarks found under bench/" if files.empty?

def default_link_flags : Array(String)
  {% if flag?(:linux) %}
    linker = ENV["SACI_LINKER"]?
    return [] of String if linker == "default" || ENV["SACI_NO_LLD"]? == "1"
    case linker
    when "mold"
      return Process.find_executable("mold") ? ["--link-flags=-fuse-ld=mold"] : [] of String
    when "lld"
      return Process.find_executable("ld.lld") ? ["--link-flags=-fuse-ld=lld"] : [] of String
    end
    return ["--link-flags=-fuse-ld=mold"] if Process.find_executable("mold")
    return ["--link-flags=-fuse-ld=lld"] if Process.find_executable("ld.lld")
  {% end %}
  [] of String
end

work_dir = ENV["SACI_BENCH_WORK"]? || File.join(Dir.tempdir, "saci-bench-check-#{Process.pid}")
Dir.mkdir_p(work_dir)
link_flags = default_link_flags

results = Results.new
failed = false
failed_files = [] of String

files.each do |file|
  binary = File.join(work_dir, File.basename(file, ".cr"))
  STDERR.puts "==> building #{file}"
  build_out = IO::Memory.new
  build_err = IO::Memory.new
  build_status = Process.run(
    ENV["CRYSTAL"]? || "crystal",
    ["build", "--release"] + link_flags + [file, "-o", binary],
    output: build_out,
    error: build_err,
  )
  unless build_status.success?
    STDERR.puts "error: failed to build #{file}"
    STDERR.puts build_out.to_s unless build_out.to_s.empty?
    STDERR.puts build_err.to_s unless build_err.to_s.empty?
    failed = true
    failed_files << file
    next
  end

  run_args = [] of String
  run_args << "--quick" if quick
  STDERR.puts "==> running #{file}"
  run_out = IO::Memory.new
  run_err = IO::Memory.new
  run_status = Process.run(binary, run_args, output: run_out, error: run_err)
  unless run_status.success?
    STDERR.puts "error: #{file} exited with status #{run_status.exit_code}"
    STDERR.puts run_out.to_s unless run_out.to_s.empty?
    STDERR.puts run_err.to_s unless run_err.to_s.empty?
    failed = true
    failed_files << file
    next
  end

  parsed = Hash(String, Measurement).new
  rss_lines = 0
  run_out.to_s.each_line do |line|
    line = line.chomp
    next if line.empty?
    parts = line.split('\t')
    if parts.size == 3 && parts[1].starts_with?("bytes/op=") && parts[2].starts_with?("ops/s=")
      scenario = parts[0]
      bytes = parts[1].lchop("bytes/op=").to_f64?
      ops = parts[2].lchop("ops/s=").to_f64?
      if scenario.empty? || bytes.nil? || ops.nil?
        STDERR.puts "warning: #{file}: ignoring malformed line: #{line}"
      elsif parsed.has_key?(scenario)
        STDERR.puts "error: #{file}: scenario #{scenario.inspect} printed more than once"
        failed = true
      else
        parsed[scenario] = Measurement.new(bytes, ops)
      end
    elsif parts.size == 3 && parts[1].starts_with?("rss_kb=") && parts[2].starts_with?("heap_kb=")
      rss_lines += 1
    else
      STDERR.puts "warning: #{file}: ignoring unrecognized output: #{line}"
    end
  end

  if parsed.empty?
    next if rss_lines > 0
    STDERR.puts "error: #{file} printed no benchmark scenarios"
    failed = true
    failed_files << file
    next
  end
  results[file] = parsed
end

rows = [] of Row
all_files = (results.keys + baseline.keys).uniq.sort
all_files.each do |file|
  current = results[file]? || Hash(String, Measurement).new
  known = baseline[file]? || Hash(String, BaselineEntry).new
  current.each do |scenario, measurement|
    base_entry = known[scenario]?
    if base_entry
      base = base_entry.bytes
      grown = measurement.bytes - base
      delta = if base == 0.0
                grown < MIN_BYTES_GROWTH ? 0.0 : Float64::INFINITY
              else
                grown * 100.0 / base
              end
      tolerance = base_entry.tolerance || threshold
      status = delta > tolerance && grown >= MIN_BYTES_GROWTH ? "FAIL" : "ok"
      rows << Row.new(file, scenario, base, measurement.bytes, delta, measurement.ops, status)
    else
      rows << Row.new(file, scenario, nil, measurement.bytes, nil, measurement.ops, "new")
    end
  end
  known.each do |scenario, base_entry|
    next if current.has_key?(scenario)
    rows << Row.new(file, scenario, base_entry.bytes, nil, nil, nil, "stale")
  end
end

file_width = "benchmark".size
scenario_width = "scenario".size
rows.each do |row|
  file_width = row.file.size if row.file.size > file_width
  scenario_width = row.scenario.size if row.scenario.size > scenario_width
end

puts "#{"benchmark".ljust(file_width)}  #{"scenario".ljust(scenario_width)}  #{"baseline".rjust(10)}  #{"current".rjust(10)}  #{"delta".rjust(8)}  #{"ops/s".rjust(12)}  status"
rows.each do |row|
  puts "#{row.file.ljust(file_width)}  #{row.scenario.ljust(scenario_width)}  #{format_number(row.baseline).rjust(10)}  #{format_number(row.current).rjust(10)}  #{format_delta(row.delta).rjust(8)}  #{format_number(row.ops).rjust(12)}  #{row.status}"
end

unless update
  rows.each do |row|
    case row.status
    when "new"
      STDERR.puts "warning: #{row.file}: new scenario #{row.scenario.inspect} is not in #{BASELINE_PATH}; run bin/bench-check --update"
    when "stale"
      next if failed_files.includes?(row.file)
      STDERR.puts "warning: #{row.file}: baseline scenario #{row.scenario.inspect} was not printed; run bin/bench-check --update"
    end
  end
end

if update
  if failed
    exit 1
  end
  write_baseline(results, baseline, BASELINE_PATH)
  count = results.values.sum { |entries| entries.size }
  STDERR.puts "updated #{BASELINE_PATH} (#{count} scenarios across #{results.size} files)"
  exit 0
end

exit(failed || rows.any? { |row| row.status == "FAIL" } ? 1 : 0)
