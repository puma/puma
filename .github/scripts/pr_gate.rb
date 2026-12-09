#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require "set"
require_relative "github_client"

module PrGate
  TRUSTED_BOTS = Set.new(%w[dependabot[bot] renovate[bot] github-actions[bot]]).freeze
  WRITE_PERMISSIONS = %w[admin maintain write].freeze
  READY_LABEL = "ready"
  CANCELLABLE_RUN_STATUSES = Set.new(%w[queued in_progress waiting requested pending]).freeze
  CLOSED_RESULTS = Set.new(%i[closed_unapproved closed_no_issue]).freeze

  module_function

  def read_username_list(path)
    return Set.new unless path && File.exist?(path)

    File.readlines(path, chomp: true)
      .map { |line| line.sub(/#.*\z/, "").strip.downcase }
      .reject(&:empty?)
      .to_set
  end

  def docs_only?(files)
    !files.empty? && files.all? do |file|
      previous = file["previous_filename"]
      file["filename"].to_s.start_with?("docs/") && (previous.nil? || previous.start_with?("docs/"))
    end
  end

  def extract_issue_numbers(body, repo:, pr_number:)
    escaped = Regexp.escape(repo)
    pattern = /(?:https?:\/\/github\.com\/#{escaped}\/issues\/|\b#{escaped}#|(?<![\w\/])#)(\d+)\b/i

    (body || "").gsub(/<!--.*?-->/m, "")
      .scan(pattern)
      .map { |match| match[0].to_i }
      .uniq
      .reject { |num| num <= 0 || num == pr_number }
  end

  class Checker
    def initialize(client:, repo:, maintainers_path: "governance/MAINTAINERS",
                   approved_path: ".github/APPROVED_CONTRIBUTORS",
                   dry_run: false, out: $stdout)
      @client = client
      @repo = repo
      @maintainers_path = maintainers_path
      @approved_path = approved_path
      @dry_run = dry_run
      @out = out
    end

    def check(pr_number:, state: nil, author: nil, body: nil, head_sha: nil, exclude_run_id: nil)
      if state.nil? || author.nil?
        pr = @client.pull_request(pr_number)
        state ||= pr["state"]
        author ||= pr.dig("user", "login")
        body = pr["body"] if body.nil?
        head_sha ||= pr.dig("head", "sha")
      end

      return :not_open unless state == "open"
      exemption = author_exemption(author)
      return exemption if exemption

      if PrGate.docs_only?(@client.pull_files(pr_number))
        @out.puts "Skipping docs-only PR ##{pr_number}"
        return :exempt_docs_only
      end

      unless PrGate.read_username_list(@approved_path).include?(author.downcase)
        @out.puts "Closing PR ##{pr_number}: #{author} is not in APPROVED_CONTRIBUTORS"
        comment_and_close(pr_number, unapproved_comment(author), head_sha: head_sha, exclude_run_id: exclude_run_id)
        return :closed_unapproved
      end

      if ready_issue_referenced?(pr_number, body)
        return :approved_with_issue
      end

      @out.puts "Closing PR ##{pr_number}: no linked #{READY_LABEL} issue found"
      comment_and_close(pr_number, missing_issue_comment(author), head_sha: head_sha, exclude_run_id: exclude_run_id)
      :closed_no_issue
    end

    private

    def author_exemption(author)
      author_lower = author.downcase

      if TRUSTED_BOTS.include?(author_lower)
        @out.puts "Skipping trusted bot: #{author}"
        return :exempt_bot
      end

      if PrGate.read_username_list(@maintainers_path).include?(author_lower)
        @out.puts "Skipping maintainer: #{author}"
        return :exempt_maintainer
      end

      perm = @client.collaborator_permission(author)
      if WRITE_PERMISSIONS.include?(perm)
        @out.puts "Skipping collaborator (#{perm}): #{author}"
        return :exempt_collaborator
      end

      nil
    rescue StandardError => err
      @out.puts "Collaborator lookup failed for #{author}: #{err.message}"
      nil
    end

    def ready_issue_referenced?(pr_number, body)
      PrGate.extract_issue_numbers(body, repo: @repo, pr_number: pr_number).any? do |num|
        issue = @client.issue(num)
        next false if issue["pull_request"]
        next false unless issue.fetch("labels", []).any? { |label| label["name"] == READY_LABEL }

        @out.puts "PR ##{pr_number} references #{READY_LABEL} issue ##{num}"
        true
      rescue StandardError
        false
      end
    end

    def comment_and_close(pr_number, comment_body, head_sha: nil, exclude_run_id: nil)
      if @dry_run
        @out.puts "[dry-run] Would comment on PR ##{pr_number}:\n#{comment_body}"
        @out.puts "[dry-run] Would close PR ##{pr_number}"
        @out.puts "[dry-run] Would cancel workflow runs for #{head_sha}" if head_sha && !head_sha.empty?
        return
      end

      @client.create_comment(pr_number, comment_body)
      @client.close_pull_request(pr_number)
      cancel_workflow_runs(head_sha, exclude_run_id: exclude_run_id)
    end

    def cancel_workflow_runs(head_sha, exclude_run_id: nil)
      return if head_sha.nil? || head_sha.empty?

      @client.workflow_runs_for_sha(head_sha).each do |run|
        run_id = run["id"]
        next if exclude_run_id && run_id == exclude_run_id
        next unless CANCELLABLE_RUN_STATUSES.include?(run["status"])

        begin
          @client.cancel_workflow_run(run_id)
          @out.puts "Cancelled workflow run #{run_id} (#{run["name"]})"
        rescue StandardError => err
          @out.puts "Failed to cancel workflow run #{run_id}: #{err.message}"
        end
      end
    rescue StandardError => err
      @out.puts "Workflow run lookup failed for #{head_sha}: #{err.message}"
    end

    def unapproved_comment(author)
      <<~MSG.chomp
        Hi @#{author}, thanks for your interest in contributing to Puma!

        To keep our review queue manageable, pull requests from first-time contributors require brief discussion on an issue before opening a PR:

        1. Find an existing issue for this change (or open a new one) and leave a short comment explaining the problem and your proposed approach.
        2. A maintainer will approve your account to open pull requests.
        3. Once approved, and once a maintainer has labeled the issue `#{READY_LABEL}`, you can reopen this PR (or open a new one) with a link to that issue.

        See [CONTRIBUTING.md](https://github.com/puma/puma/blob/main/governance/CONTRIBUTING.md#pull-requests) for more details.
      MSG
    end

    def missing_issue_comment(author)
      <<~MSG.chomp
        Hi @#{author}, thanks for the pull request!

        Puma requires pull requests to reference an issue labeled [`#{READY_LABEL}`](https://github.com/#{@repo}/issues?q=is%3Aopen+is%3Aissue+label%3A#{READY_LABEL}) (for example, `Fixes #123`) in the PR description. The `#{READY_LABEL}` label means a maintainer has decided what Puma should do and the issue is ready for a pull request.

        If the issue you're working on isn't labeled `#{READY_LABEL}` yet, please help us decide on the issue first. Once it's labeled, add the issue reference to this PR description and reopen the PR.
      MSG
    end
  end

  def self.parse_options(argv)
    options = {
      maintainers_path: "governance/MAINTAINERS",
      approved_path: ".github/APPROVED_CONTRIBUTORS",
      dry_run: false
    }

    OptionParser.new do |opts|
      opts.banner = "Usage: pr_gate.rb --repo OWNER/REPO --pr NUMBER [options]"
      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") { |v| options[:repo] = v }
      opts.on("--pr NUMBER", Integer, "Pull request number (required)") { |v| options[:pr_number] = v }
      opts.on("--state STATE", "Pull request state (fetched via API if omitted)") { |v| options[:state] = v }
      opts.on("--author LOGIN", "Pull request author login (fetched via API if omitted)") { |v| options[:author] = v }
      opts.on("--body TEXT", "Pull request body (fetched via API if omitted)") { |v| options[:body] = v }
      opts.on("--head-sha SHA", "Pull request head commit SHA for cancelling CI runs on close") { |v| options[:head_sha] = v }
      opts.on("--exclude-run-id ID", Integer, "Workflow run ID to skip when cancelling CI runs") { |v| options[:exclude_run_id] = v }
      opts.on("--maintainers PATH", "Path to MAINTAINERS file") { |v| options[:maintainers_path] = v }
      opts.on("--approved-contributors PATH", "Path to APPROVED_CONTRIBUTORS file") { |v| options[:approved_path] = v }
      opts.on("--dry-run", "Log actions without commenting or closing the PR") { options[:dry_run] = true }
    end.parse!(argv)

    raise OptionParser::MissingArgument, "--repo OWNER/REPO is required" unless options[:repo]&.include?("/")
    raise OptionParser::MissingArgument, "--pr NUMBER is required" unless options[:pr_number]

    options
  end

  def self.cli(argv, env: ENV, client: nil, out: $stdout, err: $stderr)
    options = parse_options(argv.dup)
    client ||= PumaGitHub::Client.new(
      repo: options[:repo],
      token: env["GITHUB_TOKEN"],
      api_url: env.fetch("GITHUB_API_URL", PumaGitHub::Client::DEFAULT_API_URL)
    )

    result = Checker.new(
      client: client,
      repo: options[:repo],
      maintainers_path: options[:maintainers_path],
      approved_path: options[:approved_path],
      dry_run: options[:dry_run],
      out: out
    ).check(
      pr_number: options[:pr_number],
      state: options[:state],
      author: options[:author],
      body: options[:body],
      head_sha: options[:head_sha],
      exclude_run_id: options[:exclude_run_id]
    )

    if (output_path = env["GITHUB_OUTPUT"]) && !output_path.empty?
      File.open(output_path, "a") { |f| f.puts("closed=#{CLOSED_RESULTS.include?(result)}") }
    end

    0
  rescue OptionParser::ParseError => e
    err.puts(e.message)
    2
  end
end

exit(PrGate.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
