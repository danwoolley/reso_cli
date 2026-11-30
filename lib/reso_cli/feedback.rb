# `reso_cli feedback`: let someone who got reso_cli working star the repo on GitHub, or add a
# comment to the discussion where people share which MLSs work.
#
# This is the only thing reso_cli can send anywhere other than an MLS, and only when the person
# asks for it. Everything goes through their own GitHub account: with the GitHub CLI (`gh`)
# signed in, it stars or posts directly; otherwise it opens the page in their browser (and, for a
# comment, copies the text to the clipboard) so they can do it themselves.

require "open3"
require "json"
require_relative "environment"

module ResoCli
  module Feedback
    REPO           = "danwoolley/reso_cli"
    DISCUSSION     = 29
    REPO_URL       = "https://github.com/#{REPO}".freeze
    DISCUSSION_URL = "#{REPO_URL}/discussions/#{DISCUSSION}".freeze
    MAX_COMMENT    = 2000

    module_function

    # The gh executable, or nil ($RESO_CLI_GH overrides; the tests point it at a fake)
    def gh_path
      override = ENV["RESO_CLI_GH"].to_s
      return(File.executable?(override) ? override : nil) unless override.empty?

      ResoCli.which("gh")
    end

    # "signed_in", "not_signed_in" or "not_installed"
    def github_cli_status
      gh = gh_path
      return "not_installed" unless gh

      _, status = Open3.capture2e(gh, "auth", "status", "--hostname", "github.com")
      status.success? ? "signed_in" : "not_signed_in"
    rescue SystemCallError
      "not_installed"
    end

    # Star the repo with gh. Returns [ok, error message]
    def star_with_gh
      out, status = Open3.capture2e(gh_path, "api", "--method", "PUT", "/user/starred/#{REPO}", "--silent")
      status.success? ? [true, nil] : [false, last_line(out)]
    rescue SystemCallError => e
      [false, e.message]
    end

    # Post a comment on the discussion with gh. Returns [comment URL or nil, error message]
    def comment_with_gh(text)
      owner, name = REPO.split("/")
      out, status = Open3.capture2e(gh_path, "api", "graphql",
                                    "-f", "query=query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){discussion(number:$number){id}}}",
                                    "-f", "owner=#{owner}", "-f", "name=#{name}", "-F", "number=#{DISCUSSION}")
      return [nil, last_line(out)] unless status.success?

      id = JSON.parse(out).dig("data", "repository", "discussion", "id")
      return [nil, "couldn't find discussion ##{DISCUSSION}"] unless id

      out, status = Open3.capture2e(gh_path, "api", "graphql",
                                    "-f", "query=mutation($id:ID!,$body:String!){addDiscussionComment(input:{discussionId:$id,body:$body}){comment{url}}}",
                                    "-f", "id=#{id}", "-f", "body=#{text}")
      return [nil, last_line(out)] unless status.success?

      url = JSON.parse(out).dig("data", "addDiscussionComment", "comment", "url")
      url ? [url, nil] : [nil, "GitHub didn't confirm the comment"]
    rescue JSON::ParserError
      [nil, "unexpected reply from GitHub"]
    rescue SystemCallError => e
      [nil, e.message]
    end

    # Copy text to the clipboard; true if it worked ($RESO_CLI_CLIPBOARD overrides the command)
    def copy_to_clipboard(text)
      cmd = clipboard_command
      return false unless cmd

      _, status = Open3.capture2e(*cmd, stdin_data: text)
      status.success?
    rescue SystemCallError
      false
    end

    def clipboard_command
      override = ENV["RESO_CLI_CLIPBOARD"].to_s
      return(File.executable?(override) ? [override] : nil) unless override.empty?

      [["pbcopy"], ["wl-copy"], ["xclip", "-selection", "clipboard"], ["xsel", "--clipboard", "--input"], ["clip.exe"]]
        .find { |cmd, *| ResoCli.which(cmd) }
    end

    def last_line(text)
      text.to_s.lines.map(&:strip).reject(&:empty?).last || "unknown error"
    end
  end
end
