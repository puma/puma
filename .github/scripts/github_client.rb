# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module PumaGitHub
  class Client
    class Error < StandardError
      attr_reader :status, :body

      def initialize(message, status: nil, body: nil)
        super(message)
        @status = status
        @body = body
      end
    end

    DEFAULT_API_URL = "https://api.github.com"

    HTTP_METHODS = {
      get: Net::HTTP::Get,
      post: Net::HTTP::Post,
      patch: Net::HTTP::Patch,
      put: Net::HTTP::Put,
      delete: Net::HTTP::Delete
    }.freeze

    def initialize(repo:, token:, api_url: ENV.fetch("GITHUB_API_URL", DEFAULT_API_URL))
      @repo = repo
      @token = token
      @api_url = api_url.chomp("/")
    end

    def pull_request(number)
      request_json(:get, "/repos/#{@repo}/pulls/#{number}")
    end

    def collaborator_permission(username)
      encoded = URI.encode_www_form_component(username)
      request_json(:get, "/repos/#{@repo}/collaborators/#{encoded}/permission")["permission"]
    end

    def pull_files(number)
      paginate("/repos/#{@repo}/pulls/#{number}/files")
    end

    def open_pull_requests
      paginate("/repos/#{@repo}/pulls", state: "open")
    end

    def pull_reviews(number)
      paginate("/repos/#{@repo}/pulls/#{number}/reviews")
    end

    def add_labels(number, labels)
      request_json(:post, "/repos/#{@repo}/issues/#{number}/labels", { labels: labels })
    end

    def remove_label(number, label)
      request_json(:delete, "/repos/#{@repo}/issues/#{number}/labels/#{URI.encode_uri_component(label)}")
    end

    def issue(number)
      request_json(:get, "/repos/#{@repo}/issues/#{number}")
    end

    def create_comment(number, body)
      request_json(:post, "/repos/#{@repo}/issues/#{number}/comments", { body: body })
    end

    def close_pull_request(number)
      request_json(:patch, "/repos/#{@repo}/pulls/#{number}", { state: "closed" })
    end

    def workflow_runs_for_sha(head_sha)
      paginate("/repos/#{@repo}/actions/runs", key: "workflow_runs", head_sha: head_sha)
    end

    def cancel_workflow_run(run_id)
      request_json(:post, "/repos/#{@repo}/actions/runs/#{run_id}/cancel")
    end

    def content(path, ref:)
      query = URI.encode_www_form(ref: ref)
      request_json(:get, "/repos/#{@repo}/contents/#{path}?#{query}")
    end

    def update_file(path, branch:, sha:, message:, content:)
      request_json(:put, "/repos/#{@repo}/contents/#{path}", {
        branch: branch,
        sha: sha,
        message: message,
        content: [content].pack("m0")
      })
    end

    def branch_sha(branch)
      request_json(:get, "/repos/#{@repo}/git/ref/heads/#{branch}").dig("object", "sha")
    end

    def create_branch(branch, sha:)
      request_json(:post, "/repos/#{@repo}/git/refs", { ref: "refs/heads/#{branch}", sha: sha })
    end

    def delete_branch(branch)
      request_json(:delete, "/repos/#{@repo}/git/refs/heads/#{branch}")
    end

    def create_pull_request(head:, base:, title:, body:)
      request_json(:post, "/repos/#{@repo}/pulls", { head: head, base: base, title: title, body: body })
    end

    def merge_pull_request(number)
      request_json(:put, "/repos/#{@repo}/pulls/#{number}/merge", { merge_method: "squash" })
    end

    private

    def paginate(path, key: nil, **params)
      items = []
      url = "#{@api_url}#{path}?#{URI.encode_www_form(params.merge(per_page: 100))}"

      while url
        response = perform_request(:get, URI(url))
        parsed = parse_json(response)
        items.concat(key ? parsed.fetch(key, []) : parsed)
        url = response["link"]&.[](/<([^>]+)>;\s*rel="next"/, 1)
      end

      items
    end

    def request_json(method, path, payload = nil)
      parse_json(perform_request(method, URI("#{@api_url}#{path}"), payload))
    end

    def perform_request(method, uri, payload = nil)
      request = HTTP_METHODS.fetch(method).new(uri)
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = "puma-github-scripts"
      request["Authorization"] = "Bearer #{@token}" if @token && !@token.empty?

      if payload
        request["Content-Type"] = "application/json"
        request.body = JSON.generate(payload)
      end

      response = Net::HTTP.start(
        uri.host, uri.port,
        use_ssl: uri.scheme == "https",
        open_timeout: 10,
        read_timeout: 30
      ) { |http| http.request(request) }

      return response if response.is_a?(Net::HTTPSuccess)

      raise Error.new(
        "GitHub API #{method.upcase} #{uri.path} failed with HTTP #{response.code}: #{response.body}",
        status: response.code.to_i,
        body: response.body
      )
    end

    def parse_json(response)
      JSON.parse(response.body) unless response.body.nil? || response.body.empty?
    end
  end
end
