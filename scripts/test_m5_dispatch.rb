# Exercise the actual workflow shell steps offline. Only GitHub and the polling
# delay are simulated, so changing the producer or reader independently is tested.
require "json"
require "minitest/autorun"
require "open3"
require "yaml"

class M5DispatchTest < Minitest::Test
  MERGE = "a" * 40
  HEAD = "b" * 40
  REPO = "Muesli-HQ/muesli"
  RUN = "42"
  ATTEMPT = "3"
  ATTEMPT_URL = "https://github.com/#{REPO}/actions/runs/#{RUN}/attempts/#{ATTEMPT}"
  WAITING = 81

  def workflow(name)
    YAML.load_file(File.expand_path("../.github/workflows/#{name}.yml", __dir__)).fetch("jobs")
  end

  def setup
    gate = workflow("ci").fetch("m5-tests")
    @gate_step = gate.fetch("steps").last
    @dispatcher = workflow("m5-dispatch").fetch("dispatch").fetch("steps").last.fetch("run")
    @job = { status: "in_progress", name: gate.fetch("name"), steps: [
      { name: @gate_step.fetch("name").sub('${{ github.sha }}', MERGE) }
    ] }
  end

  GITHUB_FIXTURE = <<~'BASH'
    created=false
    sleep() { exit 81; } # One poll is sufficient for a static fixture.
    gh() {
      case "$1 $2" in
        "run list")
          [[ "$3 $4 $5 $6" == "-R Muesli-HQ/muesli-private-ci --workflow $EXPECTED_WORKFLOW" ]] || return 90
          if [[ "${FRESH_RUN:-}" == 1 && "$created" == false ]]; then echo '[]'; return; fi
          jq -nc --arg title "M5 $RUN-$GITHUB_RUN_ATTEMPT $GITHUB_SHA" '[{databaseId:18, displayTitle:$title}]'; return ;;
        "workflow run")
          [[ "${FRESH_RUN:-}" == 1 && "$created" == false ]] || return 90
          shift 2
          jq -nc --args '{dispatch:$ARGS.positional}' -- "$@" >&3 || return
          created=true; return ;;
        "run view")
          [[ "$3" == 18 ]] || return 90
          echo "$PRIVATE_RESULT"; return ;;
        "api --paginate")
          [[ "$3" == "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/statuses?per_page=100" ]] || return 90
          echo "$STATUSES"; return ;;
        "api -X")
          [[ "$3" == POST && "$4" == "repos/$GITHUB_REPOSITORY/statuses/"* ]] || return 90
          local sha=${4##*/}; shift 4
          # The real API adds the token owner's identity and returns newest first.
          local state="" context="" target_url=""
          while (( $# )); do
            [[ "$1" == -f ]] || return 90
            case "$2" in
              state=*) state=${2#*=} ;;
              context=*) context=${2#*=} ;;
              target_url=*) target_url=${2#*=} ;;
              *) return 90 ;;
            esac
            shift 2
          done
          jq -nc --arg sha "$sha" --arg state "$state" --arg context "$context" --arg target_url "$target_url" \
            '{$sha,$state,$context,$target_url,creator:{login:"github-actions[bot]"}}' >&3
          return ;;
      esac
      case "$2" in
        "repos/$GITHUB_REPOSITORY/actions/runs/$RUN") echo "$RUN_DATA" ;;
        "repos/$GITHUB_REPOSITORY/pulls/810") echo "$PR_DATA" ;;
        "repos/$GITHUB_REPOSITORY/actions/runs/$RUN/attempts/$GITHUB_RUN_ATTEMPT/jobs")
          [[ "$3" == --jq ]] && jq -r "$4" <<< "$JOBS" ;;
        "repos/$GITHUB_REPOSITORY/git/ref/pull/810/merge") echo "$CURRENT_MERGE" ;;
        "repos/$GITHUB_REPOSITORY/git/ref/heads/gh-readonly-queue/main/"*) echo "$CURRENT_MERGE" ;;
        "repos/$GITHUB_REPOSITORY/git/commits/$GITHUB_SHA") echo "$MERGE_PARENT" ;;
        *) echo "Unexpected gh call: $*" >&2; return 90 ;;
      esac
    }
    exec 3>&1
  BASH

  def execute(script, overrides = {})
    actor = { login: "pHequals7" }
    repo = { full_name: REPO }
    run = { path: ".github/workflows/ci.yml", event: "pull_request", actor: actor, triggering_actor: actor,
            head_repository: repo, head_sha: HEAD, run_attempt: ATTEMPT.to_i, pull_requests: [{ number: 810 }] }
    pr = { state: "open", base: { ref: "main" }, user: actor, head: { repo: repo, sha: HEAD },
           labels: [{ name: "self-host" }] }
    env = { "GITHUB_SERVER_URL" => "https://github.com", "GITHUB_REPOSITORY" => REPO, "RUN" => RUN,
            "GITHUB_RUN_ID" => RUN, "GITHUB_RUN_ATTEMPT" => ATTEMPT, "GITHUB_SHA" => MERGE,
            "JOBS" => JSON.generate(jobs: [@job]), "RUN_DATA" => run.to_json, "PR_DATA" => pr.to_json,
            "CURRENT_MERGE" => MERGE, "MERGE_PARENT" => HEAD, "PRIVATE_RESULT" => "success",
            "EXPECTED_WORKFLOW" => "pr-macos.yml", "PRIVATE_TOKEN" => "fixture", "STATUSES" => "[]",
            "M5_MERGE_QUEUE_ENABLED" => "true" }
    out, err, status = Open3.capture3(env.merge(overrides), "bash", "-eu", "-o", "pipefail", "-c", GITHUB_FIXTURE + script)
    [status.exitstatus, out, err]
  end

  def dispatch(expected_code = 0, overrides = {})
    code, out, err = execute(@dispatcher, overrides)
    assert_equal expected_code, code, err
    out.lines.map { |line| JSON.parse(line) }
  end

  def poll(statuses, expected_code)
    records = statuses.reverse.select { |row| row.fetch("sha") == MERGE }
    code, _, err = execute(@gate_step.fetch("run"), "STATUSES" => records.to_json)
    assert_equal expected_code, code, err
  end

  def test_dispatcher_and_gate_agree_on_success_and_failure
    %w[success failure].each do |result|
      records = dispatch(result == "success" ? 0 : 1, "PRIVATE_RESULT" => result)
      assert_equal %W[pending #{result}], records.map { |row| row.fetch("state") }
      records.each do |row|
        assert_equal [MERGE, "M5 runner result", ATTEMPT_URL], row.values_at("sha", "context", "target_url")
      end
      poll(records, result == "success" ? 0 : 1)
    end
  end

  def test_fresh_dispatch_creates_and_reports_the_requested_run
    records = dispatch(0, "FRESH_RUN" => "1")
    assert_equal 3, records.size
    pending, request, completed = records
    assert_equal ["pr-macos.yml", "-R", "Muesli-HQ/muesli-private-ci", "--ref", "main",
                  "-f", "pr=810", "-f", "revision=#{MERGE}", "-f", "request=#{RUN}-#{ATTEMPT}"],
                 request.fetch("dispatch")
    assert_equal %w[pending success], [pending, completed].map { |row| row.fetch("state") }
    poll([pending, completed], 0)
  end

  def test_gate_ignores_other_revisions_attempts_contexts_and_authors
    result = dispatch.last
    [{ "sha" => HEAD }, { "target_url" => ATTEMPT_URL.sub(/3$/, "2") }, { "context" => "other" },
     { "creator" => { "login" => "other" } }].each { |change| poll([result.merge(change)], WAITING) }
  end

  def test_stale_merge_and_unrelated_parent
    records = dispatch(1, "CURRENT_MERGE" => "c" * 40)
    assert_equal ["failure"], records.map { |row| row.fetch("state") }
    poll(records, 1)
    assert_empty dispatch(1, "MERGE_PARENT" => "other")
  end

  def test_legacy_jobs_receive_their_original_head_status
    { "m5-tests" => "m5", "m5-macos" => "m5-macos" }.each do |job, prefix|
      @job = { status: "in_progress", name: "#{job} #{MERGE}", steps: [] }
      workflow = job == "m5-tests" ? "pr-tests.yml" : "pr-macos.yml"
      result = dispatch(0, "EXPECTED_WORKFLOW" => workflow).last
      assert_equal [HEAD, "#{prefix}/#{RUN}/#{ATTEMPT}/#{MERGE}", "success"], result.values_at("sha", "context", "state")
    end
  end

  def merge_group_run(head_branch: "gh-readonly-queue/main/pr-899-base", head_sha: MERGE)
    actor = { login: "pHequals7" }
    repo = { full_name: REPO }
    { path: ".github/workflows/ci.yml", event: "merge_group", actor: actor, triggering_actor: actor,
      head_repository: repo, head_branch: head_branch, head_sha: head_sha,
      run_attempt: ATTEMPT.to_i, pull_requests: [] }.to_json
  end

  def test_merge_group_dispatch_and_gate_agree_on_success_and_failure
    %w[success failure].each do |result|
      records = dispatch(result == "success" ? 0 : 1,
                         "RUN_DATA" => merge_group_run,
                         "FRESH_RUN" => "1",
                         "EXPECTED_WORKFLOW" => "merge-queue-macos.yml",
                         "PRIVATE_RESULT" => result)
      assert_equal 3, records.size
      pending, request, completed = records
      assert_equal ["merge-queue-macos.yml", "-R", "Muesli-HQ/muesli-private-ci", "--ref", "main",
                    "-f", "head_branch=gh-readonly-queue/main/pr-899-base",
                    "-f", "revision=#{MERGE}", "-f", "request=#{RUN}-#{ATTEMPT}"],
                   request.fetch("dispatch")
      assert_equal [MERGE, "M5 runner result", ATTEMPT_URL, "pending"],
                   pending.values_at("sha", "context", "target_url", "state")
      assert_equal [MERGE, "M5 runner result", ATTEMPT_URL, result],
                   completed.values_at("sha", "context", "target_url", "state")
      poll([pending, completed], result == "success" ? 0 : 1)
    end
  end

  def test_merge_group_accepts_case_insensitive_enable_toggle
    %w[TRUE True].each do |toggle|
      records = dispatch(0, "RUN_DATA" => merge_group_run,
                            "FRESH_RUN" => "1",
                            "EXPECTED_WORKFLOW" => "merge-queue-macos.yml",
                            "M5_MERGE_QUEUE_ENABLED" => toggle)
      assert_equal 3, records.size
      assert_equal "success", records.last.fetch("state")
    end
  end

  def test_merge_group_disabled_or_untrusted_ref_is_skipped
    ["false", ""].each do |toggle|
      assert_empty dispatch(0, "RUN_DATA" => merge_group_run,
                               "EXPECTED_WORKFLOW" => "merge-queue-macos.yml",
                               "M5_MERGE_QUEUE_ENABLED" => toggle)
    end
    ["gh-readonly-queue/other/pr-1", "main", "gh-readonly-queue/main/../escape"].each do |bad_branch|
      assert_empty dispatch(0, "RUN_DATA" => merge_group_run(head_branch: bad_branch),
                               "EXPECTED_WORKFLOW" => "merge-queue-macos.yml")
    end
  end

  def test_merge_group_stale_ref_and_head_sha_mismatch
    records = dispatch(1, "RUN_DATA" => merge_group_run,
                          "EXPECTED_WORKFLOW" => "merge-queue-macos.yml",
                          "CURRENT_MERGE" => "c" * 40)
    assert_equal ["failure"], records.map { |row| row.fetch("state") }
    poll(records, 1)
    assert_empty dispatch(1, "RUN_DATA" => merge_group_run(head_sha: HEAD),
                             "EXPECTED_WORKFLOW" => "merge-queue-macos.yml")
  end
end
