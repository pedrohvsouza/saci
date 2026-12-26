# Adaptive garbage-collector pacing under a heap budget (in the spirit of
# Go's GOMEMLIMIT).
#
# Boehm collects whenever the bytes allocated since the last collection
# reach (roughly) live data / free_space_divisor. A high divisor keeps the
# heap small but collects often: under request load, marking the live heap
# (and every fiber stack) again and again can take a third of the CPU. A
# divisor of 1 collects rarely but lets the heap grow to about twice the
# live data.
#
# The tuner samples the heap every `interval` and picks the smallest
# divisor whose expected peak (live * (1 + 1/divisor), with a safety margin)
# still fits in `limit`: collections stay rare while there is room, and get
# more frequent only as live data approaches the budget.
#
# A divisor cannot go below 1, so with a small live heap (an HTTP server's
# per-request garbage over a few MB of caches) collections would still
# come every few MB allocated, however large the budget. Past that point
# the tuner raises Boehm's floor on bytes allocated between collections
# (`GC_set_min_bytes_allocd`) instead, keeping
# live + MARGIN * allocated <= limit (and allocated <= limit / 2).
#
# Configured per process (with several processes, divide the container's
# memory among them), in bytes or with a K/M/G suffix:
#
# * `SACI_MEMORY_LIMIT`: budget for the whole resident set. Memory outside
#   the GC heap (fiber stacks, buffers, libraries) is measured from
#   /proc/self/statm and subtracted, so the heap gets what is left: the
#   right choice when that part grows too (e.g. thousands of WebSockets).
# * `SACI_GC_HEAP_LIMIT`: budget for the GC heap alone.
#
# Without either nothing changes (Boehm's own setting, e.g.
# `GC_FREE_SPACE_DIVISOR`, stays in effect).
module Saci::GCTuner
  {% unless flag?(:gc_none) %}
    lib LibGCTune
      fun set_free_space_divisor = GC_set_free_space_divisor(value : LibGC::Word)
      fun get_free_space_divisor = GC_get_free_space_divisor : LibGC::Word
      fun set_min_bytes_allocd = GC_set_min_bytes_allocd(value : LibC::SizeT)
      fun get_min_bytes_allocd = GC_get_min_bytes_allocd : LibC::SizeT
    end
  {% end %}

  MIN_DIVISOR =  1_u64
  MAX_DIVISOR = 64_u64
  MARGIN      =   1.25

  # Boehm's own free space divisor.
  DEFAULT_DIVISOR = 3_u64

  @@started = Atomic(Bool).new(false)
  @@limit = 0_u64
  @@rss_mode = false
  @@page_size = LibC.sysconf(LibC::SC_PAGESIZE).to_u64

  def self.limit : UInt64
    @@limit
  end

  def self.divisor : UInt64
    {% if flag?(:gc_none) %}
      0_u64
    {% else %}
      LibGCTune.get_free_space_divisor.to_u64
    {% end %}
  end

  # "512M", "1G", "300000000" -> bytes (nil when unparsable or empty).
  def self.parse_size(value : String) : UInt64?
    v = value.strip.upcase.rchop("B")
    return nil if v.empty?
    mult = case v[-1]
           when 'K' then 1024_u64
           when 'M' then 1024_u64 ** 2
           when 'G' then 1024_u64 ** 3
           else          1_u64
           end
    number = mult == 1 ? v : v[0...-1]
    number.to_f64?.try { |n| n > 0 ? (n * mult).to_u64 : nil }
  end

  # The divisor that keeps live * (1 + MARGIN / divisor) <= limit.
  def self.divisor_for(live : UInt64, limit : UInt64) : UInt64
    return MAX_DIVISOR if live >= limit
    headroom = (limit - live).to_f64
    wanted = (live.to_f64 * MARGIN / headroom).ceil
    wanted.to_u64.clamp(MIN_DIVISOR, MAX_DIVISOR)
  end

  # Bytes to let accumulate between collections once the divisor is at its
  # minimum: what keeps live + MARGIN * allowance within the limit, capped at
  # half the limit (1 when there is no more room than the divisor gives).
  def self.allowance_for(live : UInt64, limit : UInt64) : UInt64
    return 1_u64 if live >= limit
    room = ((limit - live).to_f64 / MARGIN).to_u64
    room = Math.min(room, limit // 2)
    room > live ? room : 1_u64
  end

  def self.min_bytes_allocd : UInt64
    {% if flag?(:gc_none) %}
      0_u64
    {% else %}
      LibGCTune.get_min_bytes_allocd.to_u64
    {% end %}
  end

  def self.start_from_env : Nil
    {"SACI_MEMORY_LIMIT" => true, "SACI_GC_HEAP_LIMIT" => false}.each do |name, rss|
      raw = ENV[name]?
      next if raw.nil? || raw.empty?
      if limit = parse_size(raw)
        return start(limit, rss: rss)
      else
        STDERR.puts "saci: ignoring invalid #{name}=#{raw.inspect}"
      end
    end
  end

  # Resident set size of this process (nil where /proc is unavailable).
  # Reads the second whitespace-separated field of /proc/self/statm into a
  # stack buffer and parses it directly, without allocating a String or Array
  # (the Unix path also avoids File's heap-allocated read buffer).
  def self.rss : UInt64?
    buffer = uninitialized StaticArray(UInt8, 128)
    count = begin
      read_statm(buffer.to_slice)
    rescue File::Error
      return nil
    end
    return nil if count <= 0
    if pages = parse_statm_pages(buffer.to_slice[0, count])
      pages * @@page_size
    end
  end

  private def self.read_statm(slice : Bytes) : Int32
    {% if flag?(:unix) %}
      fd = LibC.open("/proc/self/statm".to_unsafe, LibC::O_RDONLY)
      return -1 if fd < 0
      begin
        LibC.read(fd, slice.to_unsafe.as(Void*), slice.size).to_i32
      ensure
        LibC.close(fd)
      end
    {% else %}
      File.open("/proc/self/statm", "r") do |file|
        file.read_buffering = false
        file.read(slice)
      end
    {% end %}
  end

  # Parses the resident-page count (second field) from statm contents.
  def self.parse_statm_pages(data : Bytes) : UInt64?
    i = 0
    n = data.size
    field = 0
    pages = 0_u64
    while i < n && field < 2
      while i < n && whitespace?(data[i])
        i += 1
      end
      break if i >= n
      value = 0_u64
      digits = 0
      while i < n && (byte = data[i]) >= 48_u8 && byte <= 57_u8
        value = value * 10 + (byte - 48_u8).to_u64
        digits += 1
        i += 1
      end
      return nil if digits == 0
      field += 1
      pages = value if field == 2
    end
    return nil unless field == 2
    pages
  end

  private def self.whitespace?(byte : UInt8) : Bool
    byte == 32_u8 || byte == 9_u8 || byte == 10_u8 || byte == 13_u8
  end

  # Live data in the heap. `GC.prof_stats` (`GC_get_heap_usage_safe`)
  # reports `heap_size` and `free_bytes` with memory unmapped to the OS
  # already left out of both, so it must not be subtracted again. Bytes
  # allocated since the last collection are mostly garbage the next one
  # reclaims: what remains is the live-data estimate. Saturates at zero.
  def self.live_estimate(heap_size : UInt64, free_bytes : UInt64, bytes_since_gc : UInt64) : UInt64
    used = heap_size > free_bytes ? heap_size - free_bytes : 0_u64
    used > bytes_since_gc ? used - bytes_since_gc : used
  end

  # Heap budget once memory outside the heap is accounted for.
  def self.heap_budget(limit : UInt64, rss : UInt64, heap_mapped : UInt64) : UInt64
    outside = rss > heap_mapped ? rss - heap_mapped : 0_u64
    limit > outside ? limit - outside : 0_u64
  end

  def self.start(limit : UInt64, interval : Time::Span = 200.milliseconds, rss : Bool = false) : Nil
    {% unless flag?(:gc_none) %}
      return if @@started.swap(true)
      @@limit = limit
      @@rss_mode = rss && !self.rss.nil?
      adjust
      spawn(name: "saci-gc-tuner") do
        while @@started.get
          sleep interval
          begin
            adjust if @@started.get
          rescue ex
            STDERR.puts "saci: gc tuner: #{ex.class}: #{ex.message}"
          end
        end
      end
    {% end %}
  end

  # Stops the sampling fiber (the settings it applied stay in effect).
  def self.stop : Nil
    @@started.set(false)
  end

  # What the resident set exceeded `limit` by, carried between samples.
  # Fragmentation, and pages the collector keeps mapped, are not in the live
  # estimate: without this the process settles above its budget.
  def self.overshoot(previous : UInt64, rss : UInt64, limit : UInt64) : UInt64
    if rss > limit
      Math.min(previous + (rss - limit) // 2, limit)
    else
      relief = (limit - rss) // 8
      previous > relief ? previous - relief : 0_u64
    end
  end

  # What the process holds outside the collected heap, remembered at its highest
  # and let go slowly. The kernel drops code pages when the machine is short of
  # memory; they come back, so the heap must not grow into that space.
  def self.outside_heap(previous : UInt64, rss : UInt64, heap_size : UInt64) : UInt64
    outside = rss > heap_size ? rss - heap_size : 0_u64
    Math.max(outside, previous - previous // 256)
  end

  @@overshoot = 0_u64
  @@outside_heap = 0_u64

  # Samples the heap once and applies the divisor for it.
  def self.adjust : Nil
    {% unless flag?(:gc_none) %}
      s = GC.prof_stats
      live = live_estimate(s.heap_size, s.free_bytes, s.bytes_since_gc)
      budget = @@limit
      if @@rss_mode && (resident = rss)
        @@overshoot = overshoot(@@overshoot, resident, @@limit)
        @@outside_heap = outside_heap(@@outside_heap, resident, s.heap_size)
        budget = heap_budget(@@limit, @@outside_heap + s.heap_size, s.heap_size)
        # Below what the default pacing needs, collecting more often costs CPU
        # and frees nothing: the memory over the limit is not garbage.
        floor = live + live // DEFAULT_DIVISOR
        budget = Math.max(budget > @@overshoot ? budget - @@overshoot : 0_u64, floor)
      end
      wanted = divisor_for(live, budget)
      if @@rss_mode && wanted < DEFAULT_DIVISOR
        # The collector also grows the heap by `heap / divisor` whenever a large
        # object finds no contiguous room: at 1 it doubles, past the limit. The
        # allowance alone spaces the collections out.
        wanted = DEFAULT_DIVISOR
        allowance = Math.max(Math.min(((budget - live) / MARGIN).to_u64, budget // 2), 1_u64)
      else
        allowance = wanted == MIN_DIVISOR ? allowance_for(live, budget) : 1_u64
      end
      LibGCTune.set_free_space_divisor(wanted) if wanted != divisor
      LibGCTune.set_min_bytes_allocd(allowance) if allowance != min_bytes_allocd
    {% end %}
  end
end
