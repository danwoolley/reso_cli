require "test_helper"

# `reso_cli feedback`: star the repo or comment on the discussion, through a fake `gh`.
class FeedbackTest < Minitest::Test
  include CliHelper

  FAKE_GH = <<~SH
    #!/bin/bash
    # Records each call, then acts like gh according to $FAKE_GH_MODE (ok, signed_out or fail)
    printf '%s\\n' "$*" >> "$FAKE_GH_LOG"
    if [ "$1" = "auth" ]; then
      [ "$FAKE_GH_MODE" = "signed_out" ] && { echo "You are not logged into any GitHub hosts." >&2; exit 1; }
      exit 0
    fi
    if [ "$FAKE_GH_MODE" = "fail" ]; then
      echo "HTTP 403: Resource not accessible by integration" >&2
      exit 1
    fi
    case "$*" in
      *mutation*) echo '{"data":{"addDiscussionComment":{"comment":{"url":"https://github.com/danwoolley/reso_cli/discussions/29#discussioncomment-1"}}}}' ;;
      *graphql*)  echo '{"data":{"repository":{"discussion":{"id":"D_test"}}}}' ;;
    esac
    exit 0
  SH

  def setup
    super
    @gh = File.join(@tmpdir, "gh")
    @gh_log = File.join(@tmpdir, "gh.log")
    @clipboard = File.join(@tmpdir, "clipboard")
    @clip_out = File.join(@tmpdir, "clipboard.txt")
    File.write(@gh, FAKE_GH)
    File.write(@clipboard, "#!/bin/bash\ncat > \"$FAKE_CLIP_OUT\"\n")
    File.chmod(0o755, @gh, @clipboard)
  end

  def feedback(*args, mode: "ok", gh: @gh)
    cli("feedback", *args, env: { "RESO_CLI_GH" => gh, "FAKE_GH_MODE" => mode, "FAKE_GH_LOG" => @gh_log,
                                  "RESO_CLI_CLIPBOARD" => @clipboard, "FAKE_CLIP_OUT" => @clip_out })
  end

  def gh_calls = File.exist?(@gh_log) ? File.readlines(@gh_log, chomp: true) : []

  # -- status and opting out --

  def test_status_offers_feedback_until_turned_off
    status = feedback("status").json
    assert status["offer"]
    assert_equal "signed_in", status["github_cli"]
    assert_equal "https://github.com/danwoolley/reso_cli/discussions/29", status["discussion_url"]

    refute feedback("done").json["offer"]
    refute feedback.json["offer"]
    assert feedback("on").json["offer"]
    assert feedback.json["offer"]
    feedback("off")
    refute feedback.json["offer"]
  end

  def test_status_reports_how_github_would_be_reached
    assert_equal "not_signed_in", feedback(mode: "signed_out").json["github_cli"]
    assert_equal "not_installed", feedback(gh: File.join(@tmpdir, "no-gh")).json["github_cli"]
  end

  # -- star --

  def test_star_with_gh
    result = feedback("star")
    assert result.success?, result.stderr
    assert result.json["starred"]
    assert_includes gh_calls, "api --method PUT /user/starred/danwoolley/reso_cli --silent"
  end

  def test_star_without_gh_points_to_the_page
    result = feedback("star", gh: File.join(@tmpdir, "no-gh")).json
    refute result["starred"]
    assert_equal "https://github.com/danwoolley/reso_cli", result["url"]
    assert_match(/Click ★ Star/, result["next"])
    refute result.key?("github_cli_error")
  end

  def test_star_falls_back_to_the_page_when_gh_fails
    result = feedback("star", mode: "fail").json
    refute result["starred"]
    assert_match(/HTTP 403/, result["github_cli_error"])
    assert_match(/Click ★ Star/, result["next"])
  end

  # -- comment --

  def test_comment_with_gh_posts_the_exact_text
    text = %(✅ Working with "CRMLS" -- @someone $HOME `x`)
    result = feedback("comment", text)
    assert result.success?, result.stderr
    assert result.json["posted"]
    assert_match(/discussioncomment-1\z/, result.json["url"])

    query, mutation = gh_calls.select { |c| c.start_with?("api graphql") }
    assert_includes query, "number=29"
    assert_includes mutation, "id=D_test"
    assert_includes mutation, "body=#{text}"
    refute File.exist?(@clip_out), "nothing is copied when gh posts it"
  end

  def test_comment_without_gh_copies_the_text_and_points_to_the_page
    result = feedback("comment", "Working with Bright MLS", mode: "signed_out").json
    refute result["posted"]
    assert result["copied_to_clipboard"]
    assert_equal "Working with Bright MLS", File.read(@clip_out)
    assert_equal "https://github.com/danwoolley/reso_cli/discussions/29", result["url"]
    assert_match(/Paste the comment/, result["next"])
    assert_equal ["auth status --hostname github.com"], gh_calls, "only checks whether gh is signed in"
  end

  def test_comment_falls_back_when_gh_fails
    result = feedback("comment", "Working with Bright MLS", mode: "fail").json
    refute result["posted"]
    assert result["copied_to_clipboard"]
    assert_match(/HTTP 403/, result["github_cli_error"])
  end

  def test_comment_needs_text_and_a_sane_length
    refute feedback("comment").success?
    long = feedback("comment", "x" * 2001)
    refute long.success?
    assert_match(/too long/, long.stderr)
    assert_empty gh_calls.reject { |c| c.start_with?("auth") }
  end
end
