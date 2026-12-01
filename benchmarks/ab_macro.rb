#!/usr/bin/env ruby
# frozen_string_literal: true

# Interleaved A/B macrobenchmark runner for Puma.
#
# Builds two git refs (base vs head) in temporary worktrees, runs the agreed
# end-to-end workloads in alternating order on the same machine, and prints a
# GitHub-flavored Markdown comparison table.
#
# Usage:
#   ruby benchmarks/ab_macro.rb --base main --head HEAD
#   ruby benchmarks/ab_macro.rb --base main --head my-branch --workloads realistic_response,chunked_post --rounds 3
#   ruby benchmarks/ab_macro.rb --remote origin --base main --pr 1234

require "fileutils"
require "net/http"
require "optparse"
require "socket"
require "tmpdir"

module PumaABMacro
  ALL_WORKLOADS = %w[long_tail realistic_response idle_keepalive chunked_post].freeze

  class Runner
    def initialize(options)
      @base_ref = options.fetch(:base)
      @head_ref = options.fetch(:head)
      @remote = options[:remote]
      @pr = options[:pr]
      @workloads = options.fetch(:workloads)
      @rounds = options.fetch(:rounds)
      @workers = options.fetch(:workers)
      @threads = options.fetch(:threads)
      @duration = options.fetch(:duration)
      @markdown_path = options[:markdown]
      @repo_root = File.expand_path("..", __dir__)
      @results = Hash.new { |h, k| h[k] = { base: [], head: [] } }
      @diagnostic = []
    end

    def run
      check_tools!

      fetch_refs if @remote
      @base_sha = resolve_sha(@base_ref)
      @head_sha = resolve_sha(@head_ref)

      Dir.mktmpdir("puma-ab-macro-") do |tmpdir|
        @tmpdir = tmpdir
        @base_dir = File.join(tmpdir, "base")
        @head_dir = File.join(tmpdir, "head")
        @chunked_rackup = write_chunked_rackup(tmpdir)
        @chunked_lua = write_chunked_lua(tmpdir)

        begin
          setup_worktree(@base_dir, @base_sha, "base (#{@base_ref})")
          setup_worktree(@head_dir, @head_sha, "head (#{@head_ref})")

          @workloads.each do |workload|
            log "\n=== Workload: #{workload} (#{@rounds} interleaved rounds) ==="
            @rounds.times do |round|
              order = round.even? ? [:base, :head] : [:head, :base]
              order.each do |side|
                dir = side == :base ? @base_dir : @head_dir
                log "  Round #{round + 1}/#{@rounds} [#{side}]..."
                run_workload(workload, side, dir)
              end
            end
          end
        ensure
          cleanup_worktree(@base_dir)
          cleanup_worktree(@head_dir)
        end
      end

      report = format_markdown
      puts "\n#{report}"
      File.write(@markdown_path, report) if @markdown_path
    end

    private

    def log(msg)
      $stderr.puts msg
    end

    def check_tools!
      missing = []
      missing << "wrk" if (@workloads & %w[realistic_response idle_keepalive chunked_post]).any? && !tool_available?("wrk")
      missing << "hey" if @workloads.include?("long_tail") && !tool_available?("hey")
      return if missing.empty?

      abort "Missing required benchmark tool(s): #{missing.join(', ')}. Install them and retry."
    end

    def tool_available?(name)
      system("which #{name} >/dev/null 2>&1")
    end

    def fetch_refs
      @base_ref = fetch_ref(@base_ref)
      if @pr
        run_cmd!("git", "-C", @repo_root, "fetch", @remote, "+pull/#{@pr}/head:refs/remotes/#{@remote}/pr/#{@pr}")
        @head_ref = "#{@remote}/pr/#{@pr}"
      elsif @head_ref != "HEAD"
        @head_ref = fetch_ref(@head_ref)
      end
    end

    def fetch_ref(ref)
      system("git", "-C", @repo_root, "fetch", @remote, ref, out: File::NULL, err: File::NULL)
      tracking = "#{@remote}/#{ref}"
      system("git", "-C", @repo_root, "rev-parse", "--verify", "--quiet", "refs/remotes/#{tracking}", out: File::NULL) ? tracking : ref
    end

    def resolve_sha(ref)
      sha = `git -C #{@repo_root} rev-parse --verify #{ref}^{commit}`.strip
      abort "Could not resolve git ref: #{ref}" unless $?.success? && !sha.empty?
      sha
    end

    def bundle_env(dir)
      env = { "BUNDLE_GEMFILE" => File.join(dir, "Gemfile") }
      vendor = File.join(@repo_root, "vendor/bundle")
      env["BUNDLE_PATH"] = vendor if Dir.exist?(vendor)
      env
    end

    def setup_worktree(dir, sha, label)
      log "Preparing #{label} @ #{sha[0, 8]}..."
      run_cmd!("git", "-C", @repo_root, "worktree", "add", "--detach", dir, sha)

      # Avoid regenerating Ragel C source if timestamps differ on fresh checkout.
      parser_c = File.join(dir, "ext/puma_http11/http11_parser.c")
      FileUtils.touch(parser_c) if File.exist?(parser_c)

      Dir.chdir(dir) do
        run_cmd!("bundle", "exec", "rake", "compile", env: bundle_env(dir))
      end
    end

    def cleanup_worktree(dir)
      return unless Dir.exist?(dir)

      system("git", "-C", @repo_root, "worktree", "remove", "--force", dir, out: File::NULL, err: File::NULL)
      FileUtils.rm_rf(dir)
    end

    def run_cmd!(*cmd, env: {})
      output = IO.popen(env, cmd, err: [:child, :out], &:read)
      return output if $?.success?

      abort "Command failed (#{cmd.join(' ')}):\n#{output}"
    end

    def free_port
      server = TCPServer.new("127.0.0.1", 0)
      port = server.addr[1]
      server.close
      port
    end

    def with_puma(dir, rackup:, workers:, threads:)
      port = free_port
      env = bundle_env(dir).merge("RUBYOPT" => nil)
      cmd = [
        "bundle", "exec",
        RbConfig.ruby,
        "-I#{File.join(dir, 'lib')}",
        File.join(dir, "bin/puma"),
        "-b", "tcp://127.0.0.1:#{port}",
        "-w", workers.to_s,
        "-t", "#{threads}:#{threads}",
        "--quiet",
        rackup
      ]

      log_file = File.join(@tmpdir, "puma-#{port}.log")
      pid = Process.spawn(env, *cmd, chdir: dir, out: log_file, err: log_file)

      wait_for_server(port, pid, log_file)
      yield port
    ensure
      if pid
        begin
          Process.kill("TERM", pid)
          Timeout.timeout(10) { Process.wait(pid) }
        rescue Errno::ESRCH, Errno::ECHILD
          # already exited
        rescue StandardError
          Process.kill("KILL", pid) rescue nil
          Process.wait(pid) rescue nil
        end
      end
    end

    def wait_for_server(port, pid, log_file)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20.0
      loop do
        if Process.waitpid(pid, Process::WNOHANG)
          abort "Puma exited prematurely:\n#{File.read(log_file)}"
        end

        begin
          Net::HTTP.start("127.0.0.1", port, open_timeout: 1, read_timeout: 2) do |http|
            res = http.get("/")
            return if res.code.to_i > 0
          end
        rescue StandardError
          # retry until ready
        end

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          abort "Timed out waiting for Puma on port #{port}:\n#{File.read(log_file)}"
        end
        sleep 0.1
      end
    end

    def run_workload(workload, side, dir)
      case workload
      when "long_tail"
        run_long_tail(side, dir)
      when "realistic_response"
        run_realistic_response(side, dir)
      when "idle_keepalive"
        run_idle_keepalive(side, dir)
      when "chunked_post"
        run_chunked_post(side, dir)
      else
        abort "Unknown workload: #{workload}"
      end
    end

    # Metric 2: Cluster P99 tail latency under 10ms app delay at 1x and 2x concurrency
    def run_long_tail(side, dir)
      rackup = File.join(dir, "test/rackup/sleep.ru")
      total_threads = @workers * @threads

      with_puma(dir, rackup: rackup, workers: @workers, threads: @threads) do |port|
        url = "http://127.0.0.1:#{port}/sleep0.01"
        # Warmup
        run_cmd!("hey", "-c", total_threads.to_s, "-n", (total_threads * 5).to_s, url)

        [1, 2].each do |mult|
          conns = total_threads * mult
          reqs = conns * 25
          out = run_cmd!("hey", "-c", conns.to_s, "-n", reqs.to_s, url)
          name = "long_tail (#{mult}x: -w#{@workers} -t#{@threads}:#{@threads}, -c #{conns})"
          @diagnostic |= [name] if mult == 1
          @results[name][side] << parse_hey(out)
        end
      end
    end

    # Metric 4a: Realistic 25-header, 200KB response
    def run_realistic_response(side, dir)
      rackup = File.join(dir, "test/rackup/realistic_response.ru")
      with_puma(dir, rackup: rackup, workers: @workers, threads: @threads) do |port|
        url = "http://127.0.0.1:#{port}/"
        run_cmd!("wrk", "-t2", "-c10", "-d1s", url)
        out = run_cmd!("wrk", "-t4", "-c20", "-d#{@duration}s", "--latency", url)
        @results["realistic_response (25 hdrs, 200KB)"][side] << parse_wrk(out)
      end
    end

    # Metric 3: Active keep-alive throughput with 500 idle keep-alive sockets in @reactor
    def run_idle_keepalive(side, dir)
      rackup = File.join(dir, "test/rackup/hello.ru")
      # Single worker focuses directly on one Reactor holding 500 idle sockets
      with_puma(dir, rackup: rackup, workers: 1, threads: @threads) do |port|
        url = "http://127.0.0.1:#{port}/"
        idle_sockets = open_idle_keepalive_sockets(port, 500)
        begin
          run_cmd!("wrk", "-t2", "-c10", "-d1s", url)
          out = run_cmd!("wrk", "-t4", "-c20", "-d#{@duration}s", "--latency", url)
          @results["idle_keepalive (500 idle conns, -w1)"][side] << parse_wrk(out)
        ensure
          idle_sockets.each { |s| s.close rescue nil }
        end
      end
    end

    # Metric 4b: Small (16KB) Transfer-Encoding: chunked POST
    def run_chunked_post(side, dir)
      with_puma(dir, rackup: @chunked_rackup, workers: @workers, threads: @threads) do |port|
        url = "http://127.0.0.1:#{port}/"
        run_cmd!("wrk", "-t2", "-c8", "-d1s", "-s", @chunked_lua, url)
        out = run_cmd!("wrk", "-t4", "-c16", "-d#{@duration}s", "--latency", "-s", @chunked_lua, url)
        @results["chunked_post (16KB chunked body)"][side] << parse_wrk(out)
      end
    end

    def open_idle_keepalive_sockets(port, count)
      req = "GET / HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: keep-alive\r\n\r\n"
      sockets = []
      count.times do
        sock = TCPSocket.new("127.0.0.1", port)
        sock.write(req)
        # Drain response so Puma moves the socket into @reactor for keep-alive
        buf = +""
        buf << sock.readpartial(1024) until buf.include?("Hello World")
        sockets << sock
      end
      sockets
    end

    def write_chunked_rackup(tmpdir)
      path = File.join(tmpdir, "chunked_echo.ru")
      File.write(path, <<~RUBY)
        # frozen_string_literal: true
        run lambda { |env|
          bytes = env["rack.input"].read.bytesize
          [200, { "content-type" => "text/plain" }, [bytes.to_s]]
        }
      RUBY
      path
    end

    def write_chunked_lua(tmpdir)
      path = File.join(tmpdir, "chunked_post.lua")
      chunk = "a" * 1024
      chunked_body = (["400\\r\\n#{chunk}\\r\\n"] * 16).join + "0\\r\\n\\r\\n"
      File.write(path, <<~LUA)
        local req = "POST / HTTP/1.1\\r\\n" ..
          "Host: 127.0.0.1\\r\\n" ..
          "Content-Type: application/octet-stream\\r\\n" ..
          "Transfer-Encoding: chunked\\r\\n" ..
          "Connection: keep-alive\\r\\n" ..
          "\\r\\n" ..
          "#{chunked_body}"

        function request()
          return req
        end
      LUA
      path
    end

    def parse_hey(output)
      rps = output[/Requests\/sec:\s+([\d.]+)/, 1]&.to_f
      p50 = output[/50% in\s+([\d.]+)\s+secs/, 1]&.to_f
      p99 = output[/99% in\s+([\d.]+)\s+secs/, 1]&.to_f
      abort "Failed to parse hey output:\n#{output}" unless rps && p50 && p99

      { rps: rps, p50_ms: p50 * 1000.0, p99_ms: p99 * 1000.0 }
    end

    def parse_wrk(output)
      rps = output[/Requests\/sec:\s+([\d.]+)/, 1]&.to_f
      p50 = parse_wrk_latency_ms(output[/50%\s+([\d.]+(?:us|ms|s))/, 1])
      p99 = parse_wrk_latency_ms(output[/99%\s+([\d.]+(?:us|ms|s))/, 1])
      abort "Failed to parse wrk output:\n#{output}" unless rps && p50 && p99

      { rps: rps, p50_ms: p50, p99_ms: p99 }
    end

    def parse_wrk_latency_ms(str)
      return nil unless str

      case str
      when /\A([\d.]+)us\z/ then Regexp.last_match(1).to_f / 1000.0
      when /\A([\d.]+)ms\z/ then Regexp.last_match(1).to_f
      when /\A([\d.]+)s\z/ then Regexp.last_match(1).to_f * 1000.0
      end
    end

    def median(values)
      sorted = values.sort
      mid = sorted.length / 2
      sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    end

    def pct_delta(base, head)
      return 0.0 if base == 0.0

      ((head - base) / base) * 100.0
    end

    def format_delta(pct, higher_is_better:, gated: true)
      sign = pct >= 0 ? "+" : ""
      formatted = format("%s%.1f%%", sign, pct)
      return formatted unless gated

      good = higher_is_better ? pct >= 5.0 : pct <= -10.0
      bad = higher_is_better ? pct <= -5.0 : pct >= 10.0
      if good
        "**#{formatted}**"
      elsif bad
        "**#{formatted} (regression)**"
      else
        formatted
      end
    end

    def format_markdown
      lines = []
      lines << "### Puma Interleaved A/B Macrobenchmark Results"
      lines << ""
      lines << "- **Base:** `#{@base_ref}` (`#{@base_sha[0, 8]}`)"
      lines << "- **Head:** `#{@head_ref}` (`#{@head_sha[0, 8]}`)"
      lines << "- **Config:** `-w#{@workers} -t#{@threads}:#{@threads}`, #{@rounds} interleaved rounds, Ruby `#{RUBY_DESCRIPTION}`"
      lines << ""
      lines << "| Workload | Base RPS | Head RPS | RPS Δ | Base P50 | Head P50 | Base P99 | Head P99 | P99 Δ |"
      lines << "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |"

      @results.each do |name, data|
        base_rps = median(data[:base].map { |m| m[:rps] })
        head_rps = median(data[:head].map { |m| m[:rps] })
        base_p50 = median(data[:base].map { |m| m[:p50_ms] })
        head_p50 = median(data[:head].map { |m| m[:p50_ms] })
        base_p99 = median(data[:base].map { |m| m[:p99_ms] })
        head_p99 = median(data[:head].map { |m| m[:p99_ms] })

        diagnostic = @diagnostic.include?(name)
        rps_d = format_delta(pct_delta(base_rps, head_rps), higher_is_better: true, gated: !diagnostic)
        p99_d = format_delta(pct_delta(base_p99, head_p99), higher_is_better: false, gated: !diagnostic)
        name = "#{name} †" if diagnostic

        lines << format(
          "| %s | %.0f | %.0f | %s | %.2f ms | %.2f ms | %.2f ms | %.2f ms | %s |",
          name, base_rps, head_rps, rps_d, base_p50, head_p50, base_p99, head_p99, p99_d
        )
      end

      lines << ""
      lines << "_Medians across #{@rounds} interleaved rounds. Bold deltas exceed the merge/regression bar (≥5% RPS or ≥10% P99)._"
      if @diagnostic.any?
        lines << ""
        lines << "_† Diagnostic only, not part of the merge/regression bar. With as many keep-alive connections as threads, results depend on how connections happen to split across workers._"
      end
      lines.join("\n") + "\n"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  require "timeout"

  options = {
    base: "main",
    head: "HEAD",
    workloads: PumaABMacro::ALL_WORKLOADS,
    rounds: 3,
    workers: 2,
    threads: 5,
    duration: 5,
    markdown: nil
  }

  OptionParser.new do |opts|
    opts.banner = "Usage: ruby benchmarks/ab_macro.rb [options]"
    opts.on("--base REF", "Base git ref (default: main)") { |v| options[:base] = v }
    opts.on("--head REF", "Head git ref (default: HEAD)") { |v| options[:head] = v }
    opts.on("--remote NAME", "Fetch --base/--head (or --pr) from this remote first") { |v| options[:remote] = v }
    opts.on("--pr N", Integer, "Use pull request N's head as --head (requires --remote)") { |v| options[:pr] = v }
    opts.on("--workloads LIST", "Comma-separated workloads (#{PumaABMacro::ALL_WORKLOADS.join(',')})") do |v|
      options[:workloads] = v.split(",").map(&:strip).reject(&:empty?)
    end
    opts.on("--rounds N", Integer, "Interleaved rounds (default: 3)") { |v| options[:rounds] = v }
    opts.on("--workers N", Integer, "Cluster workers (default: 2)") { |v| options[:workers] = v }
    opts.on("--threads N", Integer, "Threads per worker (default: 5)") { |v| options[:threads] = v }
    opts.on("--duration N", Integer, "wrk duration in seconds (default: 5)") { |v| options[:duration] = v }
    opts.on("--markdown PATH", "Write Markdown report to file") { |v| options[:markdown] = v }
  end.parse!
  abort "--pr requires --remote" if options[:pr] && !options[:remote]

  PumaABMacro::Runner.new(options).run
end
