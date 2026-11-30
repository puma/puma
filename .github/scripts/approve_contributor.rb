#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require "set"
require_relative "github_client"

module ApproveContributor
  COMMAND_PATTERN = /^[ \t]*\/(approve|revoke)(?:[ \t]+([^\r\n]*))?\r?$/i
  MENTION_PATTERN = /@([A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?)/
  WRITE_PERMISSIONS = %w[admin maintain write].freeze

  module_function

  def parse_command(comment_body)
    match = (comment_body || "").match(COMMAND_PATTERN)
    return nil unless match

    [match[1].downcase, (match[2] || "").strip]
  end

  def parse_targets(args_text, default_author:)
    targets = []
    seen = Set.new

    args_text.scan(MENTION_PATTERN) do |match|
      login = match[0].downcase
      targets << login if seen.add?(login)
    end

    targets << default_author.downcase if targets.empty?
    targets
  end

  def parse_approved_file(content)
    header_lines = []
    users = Set.new
    in_header = true

    content.split("\n", -1).each do |line|
      trimmed = line.strip
      if in_header && (trimmed.empty? || trimmed.start_with?("#"))
        header_lines << line
        next
      end

      in_header = false
      cleaned = line.sub(/#.*\z/, "").strip.downcase
      users.add(cleaned) unless cleaned.empty?
    end

    [header_lines, users]
  end

  def format_approved_file(header_lines, users)
    sorted_users = users.to_a.sort
    trimmed_header = header_lines.join("\n").sub(/\n+\z/, "")
    "#{trimmed_header}\n\n#{sorted_users.join("\n")}\n"
  end

  class Handler
    def initialize(client:, owner:, repo:, branch: "main",
                   approved_path: ".github/APPROVED_CONTRIBUTORS",
                   dry_run: false, out: $stdout)
      @client = client
      @owner = owner
      @repo = repo
      @branch = branch
      @approved_path = approved_path
      @dry_run = dry_run
      @out = out
    end

    def handle(issue_number:, issue_author:, commenter:, body:)
      parsed = ApproveContributor.parse_command(body)
      return :no_command unless parsed

      action, args_text = parsed

      is_authorized = false
      begin
        perm = @client.get_collaborator_permission(@owner, @repo, commenter)
        is_authorized = WRITE_PERMISSIONS.include?(perm)
      rescue StandardError => err
        log "Permission check failed for #{commenter}: #{err.message}"
      end

      unless is_authorized
        log "Ignoring /#{action} from non-collaborator #{commenter}"
        return :unauthorized
      end

      targets = ApproveContributor.parse_targets(args_text, default_author: issue_author)

      file_data = @client.get_content(@owner, @repo, @approved_path, ref: @branch)
      existing_content = file_data["content"].unpack1("m").force_encoding(Encoding::UTF_8)
      header_lines, users = ApproveContributor.parse_approved_file(existing_content)

      changed = []
      targets.each do |user|
        if action == "approve" && !users.include?(user)
          users.add(user)
          changed << user
        elsif action == "revoke" && users.include?(user)
          users.delete(user)
          changed << user
        end
      end

      if changed.empty?
        verb = action == "approve" ? "already approved" : "not on the approved list"
        comment = "#{targets.map { |u| "@#{u}" }.join(", ")} #{targets.length == 1 ? "is" : "are"} #{verb}."
        post_comment(issue_number, comment)
        return :no_change
      end

      new_content = ApproveContributor.format_approved_file(header_lines, users)
      commit_message = "#{action == "approve" ? "Approve" : "Revoke"} contributor(s): #{changed.join(", ")}"

      if @dry_run
        log "[dry-run] Would update #{@approved_path} on #{@branch} (#{commit_message})"
      else
        @client.update_file_content(
          @owner,
          @repo,
          @approved_path,
          branch: @branch,
          sha: file_data["sha"],
          message: commit_message,
          content: new_content
        )
      end

      mentions = changed.map { |u| "@#{u}" }.join(", ")
      reply = if action == "approve"
        "Approved #{mentions} to open pull requests."
      else
        "Removed #{mentions} from the approved contributors list."
      end

      post_comment(issue_number, reply)
      action == "approve" ? :approved : :revoked
    end

    private

    def post_comment(issue_number, body)
      if @dry_run
        log "[dry-run] Would comment on ##{issue_number}: #{body}"
        return
      end

      @client.create_comment(@owner, @repo, issue_number, body)
    end

    def log(message)
      @out.puts(message)
    end
  end

  def self.parse_options(argv)
    options = {
      branch: "main",
      approved_path: ".github/APPROVED_CONTRIBUTORS",
      dry_run: false
    }

    parser = OptionParser.new do |opts|
      opts.banner = "Usage: approve_contributor.rb --repo OWNER/REPO --issue NUMBER --issue-author LOGIN --commenter LOGIN --body TEXT [options]"

      opts.on("--repo REPO", "Repository in OWNER/REPO format (required)") do |v|
        options[:repo] = v
      end
      opts.on("--branch BRANCH", "Target branch to update (default: main)") do |v|
        options[:branch] = v
      end
      opts.on("--issue NUMBER", Integer, "Issue or PR number (required)") do |v|
        options[:issue_number] = v
      end
      opts.on("--issue-author LOGIN", "Author of the issue or PR (required)") do |v|
        options[:issue_author] = v
      end
      opts.on("--commenter LOGIN", "Author of the comment (required)") do |v|
        options[:commenter] = v
      end
      opts.on("--body TEXT", "Comment body (required)") do |v|
        options[:body] = v
      end
      opts.on("--approved-contributors PATH", "Path to APPROVED_CONTRIBUTORS file (default: .github/APPROVED_CONTRIBUTORS)") do |v|
        options[:approved_path] = v
      end
      opts.on("--dry-run", "Log actions without modifying files or commenting") do
        options[:dry_run] = true
      end
    end

    parser.parse!(argv)

    unless options[:repo]&.include?("/")
      raise OptionParser::MissingArgument, "--repo OWNER/REPO is required"
    end
    {
      issue_number: "--issue",
      issue_author: "--issue-author",
      commenter: "--commenter",
      body: "--body"
    }.each do |key, flag|
      if options[key].nil?
        raise OptionParser::MissingArgument, "#{flag} is required"
      end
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

    handler = Handler.new(
      client: client,
      owner: owner,
      repo: repo,
      branch: options[:branch],
      approved_path: options[:approved_path],
      dry_run: options[:dry_run],
      out: out
    )

    handler.handle(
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

if __FILE__ == $PROGRAM_NAME
  exit(ApproveContributor.cli(ARGV))
end
