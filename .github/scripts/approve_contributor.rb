#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require "set"
require_relative "github_client"

module ApproveContributor
  COMMAND_PATTERN = /^[ \t]*\/(approve|revoke)(?:[ \t]+([^\r\n]*))?\r?$/i
  MENTION_PATTERN = /@([A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?)/
  WRITE_PERMISSIONS = %w[admin maintain write].freeze

  REQUIRED_OPTIONS = {
    issue_number: "--issue",
    issue_author: "--issue-author",
    commenter: "--commenter",
    body: "--body"
  }.freeze

  module_function

  def parse_command(comment_body)
    match = (comment_body || "").match(COMMAND_PATTERN)
    [match[1].downcase, (match[2] || "").strip] if match
  end

  def parse_targets(args_text, default_author:)
    targets = args_text.scan(MENTION_PATTERN).flatten.map(&:downcase).uniq
    targets.empty? ? [default_author.downcase] : targets
  end

  def parse_approved_file(content)
    lines = content.split("\n", -1)
    header = lines.take_while { |line| line.strip.empty? || line.strip.start_with?("#") }
    users = lines.drop(header.length)
      .map { |line| line.sub(/#.*\z/, "").strip.downcase }
      .reject(&:empty?)
      .to_set

    [header, users]
  end

  def format_approved_file(header_lines, users)
    trimmed_header = header_lines.join("\n").sub(/\n+\z/, "")
    "#{trimmed_header}\n\n#{users.sort.join("\n")}\n"
  end

  class Handler
    def initialize(client:, branch: "main",
                   approved_path: ".github/APPROVED_CONTRIBUTORS",
                   dry_run: false, out: $stdout)
      @client = client
      @branch = branch
      @approved_path = approved_path
      @dry_run = dry_run
      @out = out
    end

    def handle(issue_number:, issue_author:, commenter:, body:)
      action, args_text = ApproveContributor.parse_command(body)
      return :no_command unless action

      unless authorized?(commenter)
        @out.puts "Ignoring /#{action} from non-collaborator #{commenter}"
        return :unauthorized
      end

      targets = ApproveContributor.parse_targets(args_text, default_author: issue_author)
      file_data = @client.content(@approved_path, ref: @branch)
      existing = file_data["content"].unpack1("m").force_encoding(Encoding::UTF_8)
      header, users = ApproveContributor.parse_approved_file(existing)

      changed = if action == "approve"
        targets.reject { |u| users.include?(u) }
      else
        targets.select { |u| users.include?(u) }
      end

      if changed.empty?
        verb = action == "approve" ? "already approved" : "not on the approved list"
        copula = targets.one? ? "is" : "are"
        post_comment(issue_number, "#{format_mentions(targets)} #{copula} #{verb}.")
        return :no_change
      end

      action == "approve" ? users.merge(changed) : users.subtract(changed)
      new_content = ApproveContributor.format_approved_file(header, users)
      commit_message = "#{action.capitalize} contributor(s): #{changed.join(", ")}"

      update_file(file_data["sha"], commit_message, new_content, issue_number)

      reply = if action == "approve"
        "Approved #{format_mentions(changed)} to open pull requests."
      else
        "Removed #{format_mentions(changed)} from the approved contributors list."
      end
      post_comment(issue_number, reply)

      action == "approve" ? :approved : :revoked
    end

    private

    def authorized?(commenter)
      WRITE_PERMISSIONS.include?(@client.collaborator_permission(commenter))
    rescue StandardError => err
      @out.puts "Permission check failed for #{commenter}: #{err.message}"
      false
    end

    def format_mentions(users)
      users.map { |u| "@#{u}" }.join(", ")
    end

    def update_file(sha, message, content, issue_number)
      if @dry_run
        @out.puts "[dry-run] Would merge a PR updating #{@approved_path} on #{@branch} (#{message})"
        return
      end

      head = "approve-contributor/#{issue_number}-#{Time.now.to_i}"
      @client.create_branch(head, sha: @client.branch_sha(@branch))
      begin
        @client.update_file(@approved_path, branch: head, sha: sha, message: message, content: content)
        pr = @client.create_pull_request(head: head, base: @branch, title: message,
          body: "Requested in ##{issue_number}.")
        @client.merge_pull_request(pr["number"])
      ensure
        begin
          @client.delete_branch(head)
        rescue PumaGitHub::Client::Error
          nil
        end
      end
    end

    def post_comment(issue_number, body)
      if @dry_run
        @out.puts "[dry-run] Would comment on ##{issue_number}: #{body}"
        return
      end

      @client.create_comment(issue_number, body)
    end
  end

  def self.parse_options(argv)
    options = {
      branch: "main",
      approved_path: ".github/APPROVED_CONTRIBUTORS",
      dry_run: false
    }

    OptionParser.new do |opts|
      opts.banner = "Usage: approve_contributor.rb --repo OWNER/REPO --issue NUMBER --issue-author LOGIN --commenter LOGIN --body TEXT [options]"
      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") { |v| options[:repo] = v }
      opts.on("--branch BRANCH", "Target branch to update (default: main)") { |v| options[:branch] = v }
      opts.on("--issue NUMBER", Integer, "Issue or PR number (required)") { |v| options[:issue_number] = v }
      opts.on("--issue-author LOGIN", "Author of the issue or PR (required)") { |v| options[:issue_author] = v }
      opts.on("--commenter LOGIN", "Author of the comment (required)") { |v| options[:commenter] = v }
      opts.on("--body TEXT", "Comment body (required)") { |v| options[:body] = v }
      opts.on("--approved-contributors PATH", "Path to APPROVED_CONTRIBUTORS file") { |v| options[:approved_path] = v }
      opts.on("--dry-run", "Log actions without modifying files or commenting") { options[:dry_run] = true }
    end.parse!(argv)

    raise OptionParser::MissingArgument, "--repo OWNER/REPO is required" unless options[:repo]&.include?("/")
    REQUIRED_OPTIONS.each do |key, flag|
      raise OptionParser::MissingArgument, "#{flag} is required" if options[key].nil?
    end

    options
  end

  def self.cli(argv, env: ENV, client: nil, out: $stdout, err: $stderr)
    options = parse_options(argv.dup)
    client ||= PumaGitHub::Client.new(
      repo: options[:repo],
      token: env["GITHUB_TOKEN"],
      api_url: env.fetch("GITHUB_API_URL", PumaGitHub::Client::DEFAULT_API_URL)
    )

    Handler.new(
      client: client,
      branch: options[:branch],
      approved_path: options[:approved_path],
      dry_run: options[:dry_run],
      out: out
    ).handle(
      issue_number: options[:issue_number],
      issue_author: options[:issue_author],
      commenter: options[:commenter],
      body: options[:body]
    )
    0
  rescue OptionParser::ParseError => e
    err.puts(e.message)
    2
  end
end

exit(ApproveContributor.cli(ARGV)) if __FILE__ == $PROGRAM_NAME
