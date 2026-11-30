#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require "set"
require_relative "github_client"

module PrGate
  TRUSTED_BOTS = Set.new(%w[
    dependabot[bot]
    renovate[bot]
    github-actions[bot]
  ]).freeze

  WRITE_PERMISSIONS = %w[admin maintain write].freeze

  module_function

  def read_username_list(file_path)
    return Set.new unless file_path && File.exist?(file_path)

    File.readlines(file_path, chomp: true).each_with_object(Set.new) do |line, set|
      cleaned = line.sub(/#.*\z/, "").strip.downcase
      set.add(cleaned) unless cleaned.empty?
    end
  end

  def docs_only?(files)
    !files.empty? && files.all? do |file|
      filename = file["filename"].to_s
      previous = file["previous_filename"]
      filename.start_with?("docs/") && (previous.nil? || previous.start_with?("docs/"))
    end
  end

  def extract_issue_numbers(body, owner:, repo:, pr_number:)
    raw_body = (body || "").gsub(/<!--.*?-->/m, "")
    escaped_owner = Regexp.escape(owner)
    escaped_repo = Regexp.escape(repo)
    pattern = /(?:https?:\/\/github\.com\/#{escaped_owner}\/#{escaped_repo}\/issues\/|\b#{escaped_owner}\/#{escaped_repo}#|(?<![\w\/])#)(\d+)\b/i

    numbers = []
    seen = Set.new
    raw_body.scan(pattern) do |match|
      num = match[0].to_i
      if num > 0 && num != pr_number && seen.add?(num)
        numbers << num
      end
    end
    numbers
  end

  class Checker
    def initialize(client:, owner:, repo:, maintainers_path: "MAINTAINERS",
                   approved_path: ".github/APPROVED_CONTRIBUTORS",
                   dry_run: false, out: $stdout)
      @client = client
      @owner = owner
      @repo = repo
      @maintainers_path = maintainers_path
      @approved_path = approved_path
      @dry_run = dry_run
      @out = out
    end

    def check(pr_number:, state: nil, author: nil, body: nil)
      if state.nil? || author.nil?
        pr = @client.get_pull_request(@owner, @repo, pr_number)
        state = pr["state"] if state.nil?
        author = pr.dig("user", "login") if author.nil?
        body = pr["body"] if body.nil?
      end

      return :not_open unless state == "open"

      author_lower = author.downcase

      if TRUSTED_BOTS.include?(author_lower)
        log "Skipping trusted bot: #{author}"
        return :exempt_bot
      end

      maintainers = PrGate.read_username_list(@maintainers_path)
      if maintainers.include?(author_lower)
        log "Skipping maintainer: #{author}"
        return :exempt_maintainer
      end

      begin
        perm = @client.get_collaborator_permission(@owner, @repo, author)
        if WRITE_PERMISSIONS.include?(perm)
          log "Skipping collaborator (#{perm}): #{author}"
          return :exempt_collaborator
        end
      rescue StandardError => err
        log "Collaborator lookup failed for #{author}: #{err.message}"
      end

      files = @client.list_pull_files(@owner, @repo, pr_number)
      if PrGate.docs_only?(files)
        log "Skipping docs-only PR ##{pr_number}"
        return :exempt_docs_only
      end

      approved = PrGate.read_username_list(@approved_path)
      unless approved.include?(author_lower)
        log "Closing PR ##{pr_number}: #{author} is not in APPROVED_CONTRIBUTORS"
        comment_and_close(pr_number, unapproved_comment(author))
        return :closed_unapproved
      end

      candidates = PrGate.extract_issue_numbers(body, owner: @owner, repo: @repo, pr_number: pr_number)
      candidates.each do |num|
        begin
          issue = @client.get_issue(@owner, @repo, num)
          unless issue["pull_request"]
            log "PR ##{pr_number} references valid issue ##{num}"
            return :approved_with_issue
          end
        rescue StandardError
          # Not a valid issue number in this repo; keep checking others.
        end
      end

      log "Closing PR ##{pr_number}: no linked issue found"
      comment_and_close(pr_number, missing_issue_comment(author))
      :closed_no_issue
    end

    private

    def comment_and_close(pr_number, comment_body)
      if @dry_run
        log "[dry-run] Would comment on PR ##{pr_number}:\n#{comment_body}"
        log "[dry-run] Would close PR ##{pr_number}"
        return
      end

      @client.create_comment(@owner, @repo, pr_number, comment_body)
      @client.close_pull_request(@owner, @repo, pr_number)
    end

    def unapproved_comment(author)
      [
        "Hi @#{author}, thanks for your interest in contributing to Puma!",
        "",
        "To keep our review queue manageable, pull requests from first-time contributors require brief discussion on an issue before opening a PR:",
        "",
        "1. Find an existing issue for this change (or open a new one) and leave a short comment explaining the problem and your proposed approach.",
        "2. A maintainer will approve your account to open pull requests.",
        "3. Once approved, you can reopen this PR (or open a new one) with a link to that issue.",
        "",
        "See [CONTRIBUTING.md](https://github.com/puma/puma/blob/main/CONTRIBUTING.md#pull-requests) for more details."
      ].join("\n")
    end

    def missing_issue_comment(author)
      [
        "Hi @#{author}, thanks for the pull request!",
        "",
        "Puma requires pull requests to reference an existing issue (for example, `Fixes #123` or `Related to #123`) in the PR description so we can track context and discussion.",
        "",
        "Please open or find the relevant issue, add the issue reference to this PR description, and reopen the PR."
      ].join("\n")
    end

    def log(message)
      @out.puts(message)
    end
  end

  def self.parse_options(argv)
    options = {
      maintainers_path: "MAINTAINERS",
      approved_path: ".github/APPROVED_CONTRIBUTORS",
      dry_run: false
    }

    parser = OptionParser.new do |opts|
      opts.banner = "Usage: pr_gate.rb --repo OWNER/REPO --pr NUMBER [options]"

      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") do |v|
        options[:repo] = v
      end
      opts.on("--pr NUMBER", Integer, "Pull request number (required)") do |v|
        options[:pr_number] = v
      end
      opts.on("--state STATE", "Pull request state (fetched via API if omitted)") do |v|
        options[:state] = v
      end
      opts.on("--author LOGIN", "Pull request author login (fetched via API if omitted)") do |v|
        options[:author] = v
      end
      opts.on("--body TEXT", "Pull request body (fetched via API if omitted)") do |v|
        options[:body] = v
      end
      opts.on("--maintainers PATH", "Path to MAINTAINERS file (default: MAINTAINERS)") do |v|
        options[:maintainers_path] = v
      end
      opts.on("--approved-contributors PATH", "Path to APPROVED_CONTRIBUTORS file (default: .github/APPROVED_CONTRIBUTORS)") do |v|
        options[:approved_path] = v
      end
      opts.on("--dry-run", "Log actions without commenting or closing the PR") do
        options[:dry_run] = true
      end
    end

    parser.parse!(argv)

    unless options[:repo]&.include?("/")
      raise OptionParser::MissingArgument, "--repo OWNER/REPO is required"
    end
    unless options[:pr_number]
      raise OptionParser::MissingArgument, "--pr NUMBER is required"
    end

    options
  end

  def self.cli(argv, env: ENV, client: nil, out: $stdout, err: $stderr)
    options = parse_options(argv.dup)
    owner, repo = options[:repo].split("/", 2)
    client ||= PumaGitHub::Client.new(
      token: env["GITHUB_TOKEN"],
      api_url: env.fetch("GITHUB_API_URL", PumaGitHub::Client::DEFAULT_API_URL)
    )

    checker = Checker.new(
      client: client,
      owner: owner,
      repo: repo,
      maintainers_path: options[:maintainers_path],
      approved_path: options[:approved_path],
      dry_run: options[:dry_run],
      out: out
    )

    checker.check(
      pr_number: options[:pr_number],
      state: options[:state],
      author: options[:author],
      body: options[:body]
    )
    0
  rescue OptionParser::ParseError => e
    err.puts(e.message)
    2
  end
end

if __FILE__ == $PROGRAM_NAME
  exit(PrGate.cli(ARGV))
end
