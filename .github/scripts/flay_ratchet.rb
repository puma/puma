#!/usr/bin/env ruby
# frozen_string_literal: true

require "open3"
require "optparse"
require "tmpdir"

module FlayRatchet
  module_function

  def parse_score(output)
    output[/^Total score \(lower is better\) = (\d+)$/, 1]&.to_i
  end

  def score(dir, mass)
    files = Dir.glob("lib/**/*.rb", base: dir) - ["lib/puma/dsl.rb"]
    out, status = Open3.capture2e("flay", "-m", mass.to_s, *files, chdir: dir)
    raise "flay failed in #{dir} (exit #{status.exitstatus}):\n#{out}" unless status.success?

    [parse_score(out) || raise("Could not parse flay score:\n#{out}"), out]
  end

  def git!(*args)
    out, status = Open3.capture2e("git", *args)
    raise "git #{args.join(' ')} failed:\n#{out}" unless status.success?

    out.strip
  end

  def base_score(base, mass)
    merge_base = git!("merge-base", base, "HEAD")
    Dir.mktmpdir("flay-base-") do |tmpdir|
      dir = File.join(tmpdir, "base")
      git!("worktree", "add", "--detach", dir, merge_base)
      begin
        score(dir, mass).first
      ensure
        Open3.capture2e("git", "worktree", "remove", "--force", dir)
      end
    end
  end

  def verdict(base, head)
    delta = head - base
    if delta.positive?
      [false, "Flay score increased by +#{delta}. Deduplicate the repeated code below, or merge anyway if the duplication is intentional:"]
    elsif delta.negative?
      [true, "Flay score improved by #{-delta} (ratcheted down to #{head})."]
    else
      [true, "Flay score unchanged."]
    end
  end

  def cli(argv, out: $stdout, err: $stderr)
    options = { mass: 20 }
    OptionParser.new do |opts|
      opts.banner = "Usage: flay_ratchet.rb [--base REF] [--mass N]"
      opts.on("--base REF", "Compare against the merge base with REF (omit to only report)") { |v| options[:base] = v }
      opts.on("--mass N", Integer, "Minimum node mass (default: 20)") { |v| options[:mass] = v }
    end.parse!(argv)

    head, head_out = score(Dir.pwd, options[:mass])
    unless options[:base]
      out.puts head_out
      return 0
    end

    base = base_score(options[:base], options[:mass])
    out.puts "Flay (-m #{options[:mass]} lib/): base=#{base}, head=#{head} (#{format('%+d', head - base)})"
    ok, message = verdict(base, head)
    ok ? out.puts(message) : err.puts("\n#{message}\n\n#{head_out}")
    ok ? 0 : 1
  end
end

exit(FlayRatchet.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
