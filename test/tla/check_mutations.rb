# frozen_string_literal: true

require "open3"
require "tmpdir"

DEFAULT_SPEC = "ThreadPool.tla"
MODELS_DIR = File.join(__dir__, "models")
CHECKER = ENV.fetch("TLA_CHECKER", "tla-rs")
VIOLATION_STATUSES = [12, 13].freeze

MUTATIONS = [
  {
    name: "drop_take_work_signal",
    config: "accept_loop_wakes",
    expected: "AcceptLoopWakesWithRoom",
    find: "  /\\ IF ~waited /\\ (spawned - wv + (todo - 1)) < max + (IF IOCount(iov) < MaxIOThreads THEN IOCount(iov) ELSE MaxIOThreads)\n       THEN SignalNotFull\n       ELSE UNCHANGED <<acceptLoop, phase, initState>>",
    replace: "  /\\ UNCHANGED <<acceptLoop, phase, initState>>"
  },
  {
    name: "drop_resize_not_full_signal",
    config: "resize_io_wakeup",
    expected: "ResizeSignalsNewRoom",
    find: "        /\\ acceptLoop' = IF Running /\\ notFull1 /\\ acceptLoop = \"sleeping\"\n                           THEN \"checking\" ELSE acceptLoop",
    replace: "        /\\ UNCHANGED acceptLoop"
  },
  {
    name: "drop_last_worker_drain_guard",
    config: "resize_zero_drain",
    expected: "RetirementPreservesBacklog",
    find: "THEN IF NormalCount(io) < max \\/ (spawned = 1 /\\ todo > 0)",
    replace: "THEN IF NormalCount(io) < max"
  },
  {
    name: "trim_on_first_run",
    config: "trim_keeps_queue_moving",
    expected: "QueuedRequestStarts",
    find: "ThreadStarts(t) ==\n  /\\ ~oob.running\n  /\\ pc[t] = \"start\"\n  /\\ WorkLoop(t, io, trimRequested, waiting, FALSE)",
    replace: "ThreadStarts(t) ==\n  /\\ ~oob.running\n  /\\ pc[t] = \"start\"\n  /\\ TrimThreadIfRequested(t, io)"
  },
  {
    name: "drop_oob_idle_guard",
    config: "oob_hooks",
    expected: "OOBExclusive",
    find: "IF \"OOB\" \\in Features /\\ oob.pending /\\ spawned = wv + 1",
    replace: "IF \"OOB\" \\in Features /\\ oob.pending"
  },
  {
    name: "drop_oob_waiter_wakeup",
    config: "oob_hooks",
    expected: "OOBWaiterWakes",
    find: "  /\\ acceptLoop' = IF acceptLoop \\in {\"oob_wait\", \"sleeping\"}\n                     THEN \"checking\" ELSE acceptLoop",
    replace: "  /\\ acceptLoop' = IF acceptLoop = \"sleeping\"\n                     THEN \"checking\" ELSE acceptLoop"
  },
  {
    name: "drop_shutdown_reactor_guard",
    config: "combined_safety",
    expected: "ShutdownNoNewWork",
    find: "ReactorPush ==\n  /\\ \"MultiProducer\" \\in Features\n  /\\ Running\n  /\\ ~oob.running",
    replace: "ReactorPush ==\n  /\\ \"MultiProducer\" \\in Features\n  /\\ phase # \"init\"\n  /\\ ~oob.running"
  },
  {
    name: "drop_force_shutdown_kill",
    config: "force_shutdown",
    expected: "ShutdownCompletes",
    find: "  /\\ \"ForceShutdown\" \\in Features\n  /\\ phase = \"forcing\"\n  /\\ joining # {}",
    replace: "  /\\ FALSE"
  },
  {
    name: "drop_keepalive_requeue_shutdown_guard",
    spec: "ClientLifecycle.tla",
    config: "client_ownership_shutdown",
    expected: "NoPushAfterPoolShutdown",
    find: "     IN IF ~ShuttingDown\n          THEN IF poolShutdown",
    replace: "     IN IF TRUE\n          THEN IF poolShutdown"
  },
  {
    name: "skip_reactor_shutdown_before_pool_shutdown",
    spec: "ClientLifecycle.tla",
    config: "client_ownership_shutdown",
    expected: "NoClientLeakOnShutdown",
    find: "BeginPoolShutdown ==\n  /\\ acceptPC = \"shutting_down_reactor\"\n  /\\ reactorPC = \"stopped\"",
    replace: "BeginPoolShutdown ==\n  /\\ acceptPC = \"shutting_down_reactor\""
  },
  {
    name: "keep_ownership_after_reactor_enqueue",
    spec: "ClientLifecycle.tla",
    config: "client_ownership_shutdown",
    expected: "UniqueClientOwner",
    find: "               /\\ wpc' = [wpc EXCEPT ![w] = \"idle\"]\n               /\\ wclient' = [wclient EXCEPT ![w] = 0]\n               /\\ wclose' = [wclose EXCEPT ![w] = FALSE]\n          ELSE /\\ wpc' = [wpc EXCEPT ![w] = \"ensure_reset\"]",
    replace: "               /\\ wpc' = [wpc EXCEPT ![w] = \"writing_last_response\"]\n               /\\ UNCHANGED <<wclient, wclose>>\n          ELSE /\\ wpc' = [wpc EXCEPT ![w] = \"ensure_reset\"]"
  }
].freeze

def command(cfg, spec_path)
  case CHECKER
  when "tla-rs" then ["tla-rs", "--deadlock", "--workers", "auto", "--config", cfg, spec_path]
  when "tlc" then ["java", "-XX:+UseParallelGC", "-cp", ENV.fetch("TLA2TOOLS_JAR"), "tlc2.TLC",
    "-deadlock", "-workers", "auto", "-cleanup", "-metadir", File.join(Dir.tmpdir, "tlc-mut-#{File.basename(cfg)}"),
    "-config", cfg, spec_path]
  else abort "Unknown TLA_CHECKER #{CHECKER.inspect}; use tla-rs or tlc"
  end
end

failures = []

Dir.mktmpdir("tla-mutations") do |dir|
  MUTATIONS.each do |mut|
    spec_name = mut.fetch(:spec, DEFAULT_SPEC)
    source = File.read(File.join(__dir__, spec_name))
    unless source.include?(mut[:find])
      failures << "#{mut[:name]}: target snippet not found in #{spec_name}"
      puts "#{mut[:name]}: ERROR (snippet not found)"
      next
    end

    mutated = source.sub(mut[:find], mut[:replace])
    spec_path = File.join(dir, spec_name)
    File.write(spec_path, mutated)

    cfg = File.join(MODELS_DIR, "#{mut[:config]}.cfg")
    output, process = Open3.capture2e(*command(cfg, spec_path))
    violated = output[/(?:Invariant|Temporal property|Action property) (\w+) (?:is|was) violated/, 1]
    killed = VIOLATION_STATUSES.include?(process.exitstatus) &&
      (violated == mut[:expected] || output.include?("Temporal properties were violated"))

    if killed
      puts "#{mut[:name]}: KILLED (#{mut[:config]} -> #{violated || mut[:expected]})"
    else
      puts "#{mut[:name]}: SURVIVED (exit=#{process.exitstatus}, violated=#{violated.inspect})"
      failures << "#{mut[:name]}: expected #{mut[:expected]} violation in #{mut[:config]}, got exit=#{process.exitstatus}\n#{output.lines.last(15).join}"
    end
  end
end

if failures.any?
  puts
  puts failures
  exit 1
end

puts "All #{MUTATIONS.size} mutations killed."
