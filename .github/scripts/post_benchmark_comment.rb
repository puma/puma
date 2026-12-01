#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require_relative "github_client"

module PostBenchmarkComment
  module_function

  def post(client:, dir:, label: nil, out: $stdout)
    pr_file = File.join(dir, "pr_number.txt")
    unless File.exist?(pr_file)
      out.puts "No report in #{dir}; skipping."
      return :no_report
    end

    pr = File.read(pr_file).strip
    raise ArgumentError, "Invalid PR number: #{pr.inspect}" unless pr.match?(/\A\d+\z/)

    pr = pr.to_i
    if label && client.pull_request(pr)["labels"].none? { |l| l["name"] == label }
      out.puts "PR ##{pr} does not have the #{label} label; skipping."
      return :unlabeled
    end

    client.create_comment(pr, File.read(File.join(dir, "report.md")))
    out.puts "Commented on PR ##{pr}"
    :commented
  end

  def cli(argv, env: ENV, client: nil, out: $stdout, err: $stderr)
    options = {}
    parser = OptionParser.new do |opts|
      opts.banner = "Usage: post_benchmark_comment.rb --repo OWNER/REPO --dir DIR [--require-label LABEL]"
      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") { |v| options[:repo] = v }
      opts.on("--dir DIR", "Directory holding pr_number.txt and report.md (required)") { |v| options[:dir] = v }
      opts.on("--require-label LABEL", "Only comment if the PR has this label") { |v| options[:label] = v }
    end
    parser.parse!(argv)

    unless options[:repo]&.include?("/") && options[:dir]
      err.puts parser.banner
      return 2
    end

    client ||= PumaGitHub::Client.new(repo: options[:repo], token: env["GITHUB_TOKEN"])
    post(client: client, dir: options[:dir], label: options[:label], out: out)
    0
  rescue ArgumentError => e
    err.puts e.message
    1
  end
end

exit(PostBenchmarkComment.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
