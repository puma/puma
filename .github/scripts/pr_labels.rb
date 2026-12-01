#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require_relative "github_client"
require_relative "pr_gate"

module PrLabels
  CHANGES = "waiting-for-changes"
  REVIEW = "waiting-for-review"
  MERGE = "waiting-for-merge"
  MANAGED = [CHANGES, REVIEW, MERGE].freeze

  module_function

  def skip?(pr)
    pr["state"] != "open" || pr["draft"] || pr["title"].to_s.downcase.include?("wip")
  end

  def label_for(reviews, maintainers:, head_sha:)
    decisions = {}
    reviews.each do |review|
      reviewer = review.dig("user", "login").to_s.downcase
      case review["state"]
      when "CHANGES_REQUESTED", "APPROVED" then decisions[reviewer] = review
      when "DISMISSED" then decisions.delete(reviewer)
      end
    end

    current = decisions.select do |reviewer, review|
      maintainers.include?(reviewer) && (review["commit_id"].nil? || review["commit_id"] == head_sha)
    end.values.map { |review| review["state"] }

    return CHANGES if current.include?("CHANGES_REQUESTED")
    return MERGE if current.include?("APPROVED")

    REVIEW
  end

  class Labeler
    def initialize(client:, maintainers:, dry_run: false, out: $stdout)
      @client = client
      @maintainers = maintainers
      @dry_run = dry_run
      @out = out
    end

    def run(pr_number: nil)
      prs = pr_number ? [@client.pull_request(pr_number)] : @client.open_pull_requests
      prs.reject { |pr| PrLabels.skip?(pr) }.to_h { |pr| [pr["number"], label(pr)] }
    end

    private

    def label(pr)
      number = pr["number"]
      wanted = PrLabels.label_for(@client.pull_reviews(number), maintainers: @maintainers, head_sha: pr.dig("head", "sha"))
      present = pr["labels"].map { |label| label["name"] }
      stale = present & (MANAGED - [wanted])

      if @dry_run
        @out.puts "[dry-run] PR ##{number}: would remove #{stale.inspect}" unless stale.empty?
      else
        stale.each { |name| @client.remove_label(number, name) }
        @client.add_labels(number, [wanted]) unless present.include?(wanted)
      end

      @out.puts "PR ##{number}: #{wanted}"
      wanted
    end
  end

  def self.parse_options(argv)
    options = { maintainers_path: "governance/MAINTAINERS", dry_run: false }

    OptionParser.new do |opts|
      opts.banner = "Usage: pr_labels.rb --repo OWNER/REPO [--pr NUMBER] [options]"
      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") { |v| options[:repo] = v }
      opts.on("--pr NUMBER", Integer, "Pull request number (default: every open PR)") { |v| options[:pr_number] = v }
      opts.on("--maintainers PATH", "Path to MAINTAINERS file") { |v| options[:maintainers_path] = v }
      opts.on("--dry-run", "Log labels without changing them") { options[:dry_run] = true }
    end.parse!(argv)

    raise OptionParser::MissingArgument, "--repo OWNER/REPO is required" unless options[:repo]&.include?("/")

    options
  end

  def self.cli(argv, env: ENV, client: nil, out: $stdout, err: $stderr)
    options = parse_options(argv.dup)
    client ||= PumaGitHub::Client.new(repo: options[:repo], token: env["GITHUB_TOKEN"])

    Labeler.new(
      client: client,
      maintainers: PrGate.read_username_list(options[:maintainers_path]),
      dry_run: options[:dry_run],
      out: out
    ).run(pr_number: options[:pr_number])
    0
  rescue OptionParser::ParseError => e
    err.puts(e.message)
    2
  end
end

exit(PrLabels.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
