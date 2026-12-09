# frozen_string_literal: true

require "socket"
require "stringio"
require "tmpdir"
require_relative "helper"
require_relative "../.github/scripts/pr_gate"
require_relative "../.github/scripts/approve_contributor"

class TestPrGate < PumaTest
  class FakeClient
    attr_reader :comments, :closed_prs, :cancelled_runs, :file_updates, :branches, :merged_prs

    def initialize(pull_requests: {}, permissions: {}, pull_files: {}, issues: {}, contents: {}, workflow_runs: {}, cancel_errors: {})
      @pull_requests = pull_requests
      @permissions = permissions
      @pull_files = pull_files
      @issues = issues
      @contents = contents
      @workflow_runs = workflow_runs
      @cancel_errors = cancel_errors
      @comments = []
      @closed_prs = []
      @cancelled_runs = []
      @file_updates = []
      @branches = {}
      @merged_prs = []
    end

    def pull_request(number)
      @pull_requests.fetch(number)
    end

    def collaborator_permission(username)
      val = @permissions[username]
      raise val if val.is_a?(Exception)

      val || "none"
    end

    def pull_files(number)
      @pull_files.fetch(number, [])
    end

    def issue(number)
      val = @issues[number]
      raise PumaGitHub::Client::Error.new("Not Found", status: 404) if val.nil?
      raise val if val.is_a?(Exception)

      val
    end

    def create_comment(number, body)
      @comments << { issue_number: number, body: body }
    end

    def close_pull_request(number)
      @closed_prs << number
    end

    def workflow_runs_for_sha(head_sha)
      val = @workflow_runs[head_sha]
      raise val if val.is_a?(Exception)

      val || []
    end

    def cancel_workflow_run(run_id)
      err = @cancel_errors[run_id]
      raise err if err

      @cancelled_runs << run_id
    end

    def content(path, ref:)
      @contents.fetch([path, ref])
    end

    def update_file(path, branch:, sha:, message:, content:)
      @file_updates << { path: path, branch: branch, sha: sha, message: message, content: content }
    end

    def branch_sha(branch)
      "#{branch}-sha"
    end

    def create_branch(branch, sha:)
      @branches[branch] = sha
    end

    def delete_branch(branch)
      @branches.delete(branch)
    end

    def create_pull_request(head:, base:, title:, body:)
      { "number" => 99, "head" => head, "base" => base, "title" => title, "body" => body }
    end

    def merge_pull_request(number)
      @merged_prs << number
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir("puma-pr-gate-test")
    @maintainers_path = File.join(@tmpdir, "MAINTAINERS")
    @approved_path = File.join(@tmpdir, "APPROVED_CONTRIBUTORS")
    File.write(@maintainers_path, "# Maintainers\nNateBerkopec\nevanphx # inline comment\n")
    File.write(@approved_path, "# Approved\n\nalice\nbob\n")
  end

  def teardown
    FileUtils.rm_rf(@tmpdir) if @tmpdir && Dir.exist?(@tmpdir)
  end

  # --- PrGate unit helpers ---

  def test_read_username_list
    assert_equal Set.new(%w[nateberkopec evanphx]), PrGate.read_username_list(@maintainers_path)
    assert_empty PrGate.read_username_list(File.join(@tmpdir, "missing"))
  end

  def test_docs_only
    refute PrGate.docs_only?([])
    assert PrGate.docs_only?([{ "filename" => "docs/architecture.md" }])
    assert PrGate.docs_only?([{ "filename" => "docs/new.md", "previous_filename" => "docs/old.md" }])
    refute PrGate.docs_only?([{ "filename" => "docs/architecture.md" }, { "filename" => "lib/puma/server.rb" }])
    refute PrGate.docs_only?([{ "filename" => "docs/moved.md", "previous_filename" => "README.md" }])
  end

  def test_extract_issue_numbers
    body = <<~MD
      <!-- Fixes #999 -->
      Fixes #123 and related to puma/puma#456.
      Also see https://github.com/puma/puma/issues/789 and #123.
      Ignore self #500 and other/repo#888 and foo#777.
    MD

    assert_equal [123, 456, 789], PrGate.extract_issue_numbers(body, repo: "puma/puma", pr_number: 500)
  end

  # --- PrGate::Checker ---

  def test_skips_non_open_pr
    client = FakeClient.new
    assert_equal :not_open, build_checker(client).check(pr_number: 10, state: "closed", author: "stranger", body: "")
    assert_empty client.comments
    assert_empty client.closed_prs
  end

  def test_skips_trusted_bot
    client = FakeClient.new
    assert_equal :exempt_bot, build_checker(client).check(pr_number: 10, state: "open", author: "Dependabot[bot]", body: "")
    assert_empty client.closed_prs
  end

  def test_skips_maintainer
    client = FakeClient.new
    assert_equal :exempt_maintainer, build_checker(client).check(pr_number: 10, state: "open", author: "nateberkopec", body: "")
    assert_empty client.closed_prs
  end

  def test_skips_write_collaborator
    client = FakeClient.new(permissions: { "collab" => "write" })
    assert_equal :exempt_collaborator, build_checker(client).check(pr_number: 10, state: "open", author: "collab", body: "")
    assert_empty client.closed_prs
  end

  def test_continues_when_collaborator_lookup_fails
    client = FakeClient.new(
      permissions: { "alice" => RuntimeError.new("API error") },
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: { 42 => ready_issue(42) }
    )
    out = StringIO.new
    result = build_checker(client, out: out).check(pr_number: 10, state: "open", author: "alice", body: "Fixes #42")
    assert_equal :approved_with_issue, result
    assert_includes out.string, "Collaborator lookup failed for alice"
  end

  def test_skips_docs_only_pr
    client = FakeClient.new(pull_files: { 10 => [{ "filename" => "docs/deployment.md" }] })
    assert_equal :exempt_docs_only, build_checker(client).check(pr_number: 10, state: "open", author: "stranger", body: "")
    assert_empty client.closed_prs
  end

  def test_closes_unapproved_contributor
    client = FakeClient.new(pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] })
    result = build_checker(client).check(pr_number: 10, state: "open", author: "stranger", body: "Fixes #42")
    assert_equal :closed_unapproved, result
    assert_equal 1, client.comments.length
    assert_includes client.comments.first[:body], "Hi @stranger, thanks for your interest"
    assert_equal [10], client.closed_prs
  end

  def test_cancels_in_flight_workflow_runs_when_closing_pr
    client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      workflow_runs: {
        "deadbeef" => [
          { "id" => 101, "name" => "PR Gate", "status" => "in_progress" },
          { "id" => 102, "name" => "Tests", "status" => "queued" },
          { "id" => 103, "name" => "Perf", "status" => "in_progress" },
          { "id" => 104, "name" => "Flay", "status" => "completed" },
          { "id" => 105, "name" => "FreeBSD", "status" => "waiting" }
        ]
      },
      cancel_errors: { 103 => RuntimeError.new("Cannot cancel") }
    )
    out = StringIO.new
    result = build_checker(client, out: out).check(
      pr_number: 10, state: "open", author: "stranger", body: "",
      head_sha: "deadbeef", exclude_run_id: 101
    )
    assert_equal :closed_unapproved, result
    assert_equal [10], client.closed_prs
    assert_equal [102, 105], client.cancelled_runs
    assert_includes out.string, "Cancelled workflow run 102 (Tests)"
    assert_includes out.string, "Failed to cancel workflow run 103: Cannot cancel"
    assert_includes out.string, "Cancelled workflow run 105 (FreeBSD)"
  end

  def test_pr_gate_dry_run_makes_no_writes
    client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      workflow_runs: { "deadbeef" => [{ "id" => 102, "name" => "Tests", "status" => "queued" }] }
    )
    out = StringIO.new
    result = build_checker(client, dry_run: true, out: out).check(
      pr_number: 10, state: "open", author: "stranger", body: "", head_sha: "deadbeef"
    )
    assert_equal :closed_unapproved, result
    assert_empty client.comments
    assert_empty client.closed_prs
    assert_empty client.cancelled_runs
    assert_includes out.string, "[dry-run] Would close PR #10"
    assert_includes out.string, "[dry-run] Would cancel workflow runs for deadbeef"
  end

  def test_allows_approved_contributor_with_valid_issue_skipping_pr_refs
    client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: {
        20 => { "number" => 20, "pull_request" => { "url" => "..." } },
        41 => { "number" => 41, "labels" => [{ "name" => "needs-decision" }] },
        42 => ready_issue(42)
      }
    )
    result = build_checker(client).check(pr_number: 10, state: "open", author: "Alice", body: "Follow-up to #20, #41, #999, fixes #42")
    assert_equal :approved_with_issue, result
    assert_empty client.comments
    assert_empty client.closed_prs
  end

  def test_closes_approved_contributor_without_linked_issue
    client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: {
        20 => { "number" => 20, "pull_request" => { "url" => "..." } },
        41 => { "number" => 41, "labels" => [{ "name" => "needs-decision" }] }
      }
    )
    result = build_checker(client).check(pr_number: 10, state: "open", author: "alice", body: "References PR #20 and issue #41")
    assert_equal :closed_no_issue, result
    assert_equal 1, client.comments.length
    assert_includes client.comments.first[:body], "reference an issue labeled"
    assert_equal [10], client.closed_prs
  end

  def test_pr_gate_cli_writes_github_output
    output_file = File.join(@tmpdir, "github_output")

    allowed_client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: { 42 => ready_issue(42) }
    )
    code = PrGate.cli(
      [
        "--repo", "puma/puma", "--pr", "10", "--state", "open",
        "--author", "alice", "--body=Fixes #42",
        "--maintainers", @maintainers_path, "--approved-contributors", @approved_path
      ],
      env: { "GITHUB_OUTPUT" => output_file },
      client: allowed_client, out: StringIO.new, err: StringIO.new
    )
    assert_equal 0, code
    assert_equal "closed=false\n", File.read(output_file)

    File.delete(output_file)
    closed_client = FakeClient.new(
      pull_files: { 11 => [{ "filename" => "lib/puma.rb" }] },
      workflow_runs: { "abc123" => [{ "id" => 200, "name" => "Tests", "status" => "queued" }] }
    )
    code = PrGate.cli(
      [
        "--repo", "puma/puma", "--pr", "11", "--state", "open",
        "--author", "stranger", "--body=",
        "--head-sha", "abc123", "--exclude-run-id", "199",
        "--maintainers", @maintainers_path, "--approved-contributors", @approved_path
      ],
      env: { "GITHUB_OUTPUT" => output_file },
      client: closed_client, out: StringIO.new, err: StringIO.new
    )
    assert_equal 0, code
    assert_equal "closed=true\n", File.read(output_file)
    assert_equal [200], closed_client.cancelled_runs
  end

  def test_pr_gate_fetches_pr_when_metadata_omitted
    client = FakeClient.new(
      pull_requests: { 10 => { "state" => "open", "user" => { "login" => "alice" }, "body" => "Fixes #42" } },
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: { 42 => ready_issue(42) }
    )
    assert_equal :approved_with_issue, build_checker(client).check(pr_number: 10)
  end

  def test_pr_gate_cli_parses_dash_body_and_handles_missing_args
    client = FakeClient.new(
      pull_files: { 10 => [{ "filename" => "lib/puma.rb" }] },
      issues: { 42 => ready_issue(42) }
    )
    out = StringIO.new
    err = StringIO.new
    code = PrGate.cli(
      [
        "--repo", "puma/puma",
        "--pr", "10",
        "--state", "open",
        "--author", "alice",
        "--body=--- leading dashes\nFixes #42",
        "--maintainers", @maintainers_path,
        "--approved-contributors", @approved_path
      ],
      client: client, out: out, err: err
    )
    assert_equal 0, code
    assert_empty err.string
    assert_includes out.string, "PR #10 references ready issue #42"

    missing_err = StringIO.new
    assert_equal 2, PrGate.cli(["--repo", "puma/puma"], client: client, out: StringIO.new, err: missing_err)
    assert_includes missing_err.string, "--pr NUMBER is required"
  end

  # --- ApproveContributor unit helpers ---

  def test_parse_command
    assert_equal ["approve", ""], ApproveContributor.parse_command("/approve")
    assert_equal ["approve", "@alice @bob"], ApproveContributor.parse_command("  /APPROVE @alice @bob\r\n")
    assert_equal ["revoke", "@alice"], ApproveContributor.parse_command("Thanks!\n/revoke @alice\nSee ya")
    assert_nil ApproveContributor.parse_command("please /approve @alice")
    assert_nil ApproveContributor.parse_command("just a normal comment")
  end

  def test_parse_targets
    assert_equal %w[alice bob], ApproveContributor.parse_targets("@Alice @bob @alice", default_author: "carol")
    assert_equal %w[carol], ApproveContributor.parse_targets("", default_author: "Carol")
  end

  def test_parse_and_format_approved_file
    content = "# Header line 1\n# Header line 2\n\ncharlie\nalice # note\n"
    header, users = ApproveContributor.parse_approved_file(content)
    assert_equal ["# Header line 1", "# Header line 2", ""], header
    assert_equal Set.new(%w[charlie alice]), users

    users.add("bob")
    assert_equal "# Header line 1\n# Header line 2\n\nalice\nbob\ncharlie\n",
      ApproveContributor.format_approved_file(header, users)
  end

  # --- ApproveContributor::Handler ---

  def test_approve_ignores_non_command
    client = FakeClient.new
    result = build_handler(client).handle(issue_number: 5, issue_author: "newbie", commenter: "nateberkopec", body: "Looks good!")
    assert_equal :no_command, result
    assert_empty client.file_updates
    assert_empty client.comments
  end

  def test_approve_ignores_unauthorized_commenter
    client = FakeClient.new(permissions: { "stranger" => "read" })
    result = build_handler(client).handle(issue_number: 5, issue_author: "newbie", commenter: "stranger", body: "/approve")
    assert_equal :unauthorized, result
    assert_empty client.file_updates
    assert_empty client.comments
  end

  def test_approve_defaults_to_issue_author_and_updates_sorted_list
    client = client_with_approved("# Header\n\nbob\n", permission: "admin")
    result = build_handler(client).handle(issue_number: 5, issue_author: "Alice", commenter: "nateberkopec", body: "/approve")
    assert_equal :approved, result
    update = client.file_updates.first
    assert_equal "abc123", update[:sha]
    assert_equal "Approve contributor(s): alice", update[:message]
    assert_equal "# Header\n\nalice\nbob\n", update[:content]
    assert_match %r{\Aapprove-contributor/5-\d+\z}, update[:branch]
    assert_equal [99], client.merged_prs
    assert_empty client.branches
    assert_equal "Approved @alice to open pull requests.", client.comments.first[:body]
  end

  def test_approve_already_approved_comments_without_updating_file
    client = client_with_approved("# Header\n\nalice\nbob\n", permission: "write")
    result = build_handler(client).handle(issue_number: 5, issue_author: "carol", commenter: "nateberkopec", body: "/approve @alice @bob")
    assert_equal :no_change, result
    assert_empty client.file_updates
    assert_equal "@alice, @bob are already approved.", client.comments.first[:body]
  end

  def test_revoke_removes_user_and_replies
    client = client_with_approved("# Header\n\nalice\nbob\n", permission: "maintain")
    result = build_handler(client).handle(issue_number: 5, issue_author: "alice", commenter: "nateberkopec", body: "/revoke @alice")
    assert_equal :revoked, result
    assert_equal "Revoke contributor(s): alice", client.file_updates.first[:message]
    assert_equal "# Header\n\nbob\n", client.file_updates.first[:content]
    assert_equal "Removed @alice from the approved contributors list.", client.comments.first[:body]
  end

  def test_revoke_not_on_list_comments_without_updating_file
    client = client_with_approved("# Header\n\nbob\n", permission: "admin")
    result = build_handler(client).handle(issue_number: 5, issue_author: "alice", commenter: "nateberkopec", body: "/revoke")
    assert_equal :no_change, result
    assert_empty client.file_updates
    assert_equal "@alice is not on the approved list.", client.comments.first[:body]
  end

  def test_approve_dry_run_makes_no_writes
    client = client_with_approved("# Header\n\nbob\n", permission: "admin")
    out = StringIO.new
    result = build_handler(client, dry_run: true, out: out).handle(
      issue_number: 5, issue_author: "alice", commenter: "nateberkopec", body: "/approve"
    )
    assert_equal :approved, result
    assert_empty client.file_updates
    assert_empty client.comments
    assert_includes out.string, "[dry-run] Would merge a PR updating .github/APPROVED_CONTRIBUTORS"
  end

  def test_approve_cli_and_missing_args
    client = client_with_approved("# Header\n\nbob\n", permission: "admin")
    out = StringIO.new
    err = StringIO.new
    code = ApproveContributor.cli(
      [
        "--repo", "puma/puma",
        "--branch", "main",
        "--issue", "5",
        "--issue-author", "alice",
        "--commenter", "nateberkopec",
        "--body=- note\n/approve"
      ],
      client: client, out: out, err: err
    )
    assert_equal 0, code
    assert_empty err.string
    assert_equal 1, client.file_updates.length

    missing_err = StringIO.new
    assert_equal 2, ApproveContributor.cli(["--repo", "puma/puma"], client: client, out: StringIO.new, err: missing_err)
    assert_includes missing_err.string, "--issue is required"
  end

  # --- PumaGitHub::Client ---

  def test_github_client_pagination_headers_and_errors
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    requests = []

    thread = Thread.new do
      3.times do
        sock = server.accept
        req_line = sock.gets
        headers = {}
        while (line = sock.gets) && line != "\r\n"
          k, v = line.split(":", 2)
          headers[k.downcase] = v.strip if v
        end
        requests << { line: req_line, headers: headers }

        if req_line.include?("page=2")
          body = JSON.generate([{ "filename" => "docs/b.md" }])
          sock.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        elsif req_line.include?("/files")
          body = JSON.generate([{ "filename" => "docs/a.md" }])
          next_url = "http://127.0.0.1:#{port}/repos/puma/puma/pulls/1/files?per_page=100&page=2"
          sock.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nLink: <#{next_url}>; rel=\"next\"\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        else
          body = JSON.generate({ "message" => "Not Found" })
          sock.write("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        end
        sock.close
      end
    end

    client = PumaGitHub::Client.new(repo: "puma/puma", token: "secret-token", api_url: "http://127.0.0.1:#{port}")
    files = client.pull_files(1)
    assert_equal [{ "filename" => "docs/a.md" }, { "filename" => "docs/b.md" }], files
    assert_equal "Bearer secret-token", requests.first[:headers]["authorization"]
    assert_equal "2022-11-28", requests.first[:headers]["x-github-api-version"]

    err = assert_raises(PumaGitHub::Client::Error) { client.issue(999) }
    assert_equal 404, err.status
  ensure
    thread&.join(5)
    server&.close
  end

  private

  def ready_issue(number)
    { "number" => number, "labels" => [{ "name" => "ready" }] }
  end

  def client_with_approved(raw, permission:)
    FakeClient.new(
      permissions: { "nateberkopec" => permission },
      contents: {
        [".github/APPROVED_CONTRIBUTORS", "main"] => {
          "sha" => "abc123",
          "content" => [raw].pack("m")
        }
      }
    )
  end

  def build_checker(client, dry_run: false, out: StringIO.new)
    PrGate::Checker.new(
      client: client,
      repo: "puma/puma",
      maintainers_path: @maintainers_path,
      approved_path: @approved_path,
      dry_run: dry_run,
      out: out
    )
  end

  def build_handler(client, dry_run: false, out: StringIO.new)
    ApproveContributor::Handler.new(
      client: client,
      branch: "main",
      approved_path: ".github/APPROVED_CONTRIBUTORS",
      dry_run: dry_run,
      out: out
    )
  end
end
