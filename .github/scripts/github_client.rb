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

    def initialize(token:, api_url: ENV.fetch("GITHUB_API_URL", DEFAULT_API_URL))
      @token = token
      @api_url = api_url.chomp("/")
    end

    def get_pull_request(owner, repo, pull_number)
      request_json(:get, "/repos/#{owner}/#{repo}/pulls/#{pull_number}")
    end

    def get_collaborator_permission(owner, repo, username)
      encoded = URI.encode_www_form_component(username)
      data = request_json(:get, "/repos/#{owner}/#{repo}/collaborators/#{encoded}/permission")
      data["permission"]
    end

    def list_pull_files(owner, repo, pull_number)
      files = []
      url = "#{@api_url}/repos/#{owner}/#{repo}/pulls/#{pull_number}/files?per_page=100"

      while url
        response = perform_request(:get, URI(url))
        files.concat(parse_json(response))
        url = next_link(response["link"])
      end

      files
    end

    def get_issue(owner, repo, issue_number)
      request_json(:get, "/repos/#{owner}/#{repo}/issues/#{issue_number}")
    end

    def create_comment(owner, repo, issue_number, body)
      request_json(:post, "/repos/#{owner}/#{repo}/issues/#{issue_number}/comments", { body: body })
    end

    def close_pull_request(owner, repo, pull_number)
      request_json(:patch, "/repos/#{owner}/#{repo}/pulls/#{pull_number}", { state: "closed" })
    end

    def get_content(owner, repo, path, ref:)
      query = URI.encode_www_form(ref: ref)
      request_json(:get, "/repos/#{owner}/#{repo}/contents/#{path}?#{query}")
    end

    def update_file_content(owner, repo, path, branch:, sha:, message:, content:)
      payload = {
        branch: branch,
        sha: sha,
        message: message,
        content: [content].pack("m0")
      }
      request_json(:put, "/repos/#{owner}/#{repo}/contents/#{path}", payload)
    end

    private

    def request_json(method, path, payload = nil)
      response = perform_request(method, URI("#{@api_url}#{path}"), payload)
      parse_json(response)
    end

    def perform_request(method, uri, payload = nil)
      req_class = case method
      when :get   then Net::HTTP::Get
      when :post  then Net::HTTP::Post
      when :patch then Net::HTTP::Patch
      when :put   then Net::HTTP::Put
      else raise ArgumentError, "Unsupported HTTP method: #{method}"
      end

      request = req_class.new(uri)
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = "puma-github-scripts"
      request["Authorization"] = "Bearer #{@token}" if @token && !@token.empty?

      if payload
        request["Content-Type"] = "application/json"
        request.body = JSON.generate(payload)
      end

      response = Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.scheme == "https",
        open_timeout: 10,
        read_timeout: 30
      ) { |http| http.request(request) }

      unless response.is_a?(Net::HTTPSuccess)
        raise Error.new(
          "GitHub API #{method.upcase} #{uri.path} failed with HTTP #{response.code}: #{response.body}",
          status: response.code.to_i,
          body: response.body
        )
      end

      response
    end

    def parse_json(response)
      body = response.body
      return nil if body.nil? || body.empty?

      JSON.parse(body)
    end

    def next_link(link_header)
      return nil unless link_header

      link_header[/<([^>]+)>;\s*rel="next"/, 1]
    end
  end
end
