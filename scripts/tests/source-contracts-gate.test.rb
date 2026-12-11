# frozen_string_literal: true

# Contract for the shape of .github/workflows/source-contracts.yml.
#
# Every pull request and every push to main starts the workflow; there is no path filter on either
# trigger, because a path-filtered required check never reports on a pull request that touches none
# of its paths. The changes job decides from .github/source-contracts-paths.txt whether the suites
# run, and the always-reporting source-contracts-gate job is the one required check: it passes only
# when every suite that had to run ran and passed.
require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "lib/workflow_yaml"

class SourceContractsGateTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOW = File.join(ROOT, ".github/workflows/source-contracts.yml")
  PATHS_FILE = File.join(ROOT, ".github/source-contracts-paths.txt")
  CHANGED_SCRIPT = File.join(ROOT, "scripts/source-contracts-changed.sh")
  GATE = "source-contracts-gate"
  SUITES = %w[apple-policies web engine-contracts].freeze
  DISPATCH_ONLY = %w[apple-hotfix-checks native-media-candidates].freeze
  RUN_CONDITION = "(github.event_name == 'workflow_dispatch' || needs.changes.outputs.run == 'true')"
  GATE_CONDITION = "always() && github.event_name != 'workflow_dispatch'"
  GATE_ENV = { "NEEDS_JSON" => "${{ toJSON(needs) }}", "RUN" => "${{ needs.changes.outputs.run }}" }.freeze
  STATUS_FUNCTIONS = /\b(always|success|failure|cancelled)\(\)/.freeze
  # pull_request.paths and push.paths each listed 158 entries at 7b7d2a121, before this list replaced them.
  OLD_FILTER_COUNT = 158
  KEPT_FILTERS = %w[
    app/** webapp/** workers/vortx-appcast/** android/**/*.gradle.kts .github/workflows/**
    scripts/test-release-orchestration-contracts.sh
  ].freeze
  OWN_FILES = %w[
    .github/source-contracts-paths.txt scripts/source-contracts-changed.sh scripts/test-source-contracts-changed.sh
    scripts/tests/lib/workflow_yaml.rb scripts/tests/source-contracts-gate.test.rb
  ].freeze
  # Changed paths the real list must select, through git itself: a sample under each kept glob (a literal
  # entry is its own sample) and every file of this gate.
  GLOB_SAMPLES = {
    "app/**" => %w[app/project.yml app/Sources/Deep/Sample.swift],
    "webapp/**" => %w[webapp/src/lib/sample.ts],
    "workers/vortx-appcast/**" => %w[workers/vortx-appcast/src/index.js],
    "android/**/*.gradle.kts" => %w[android/build.gradle.kts android/app/build.gradle.kts],
    ".github/workflows/**" => %w[.github/workflows/android.yml]
  }.freeze
  # Changed paths the real list must not select: a docs-only change reports the gate without the suites.
  UNSELECTED_SAMPLES = %w[docs/BUILDING.md README.md].freeze
  # Push runs compare github.event.before with HEAD, so each sees only its own push. In one shared group a
  # second push to main cancels or replaces the first run, and a docs-only second push then leaves the gate
  # green over a change no suite ran on. Pull requests and dispatches keep one group per ref.
  PUSH_GROUP = "github.event_name == 'push' && github.sha || github.ref"
  REPO_GIT = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }.freeze
  HERMETIC_GIT = {
    "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1",
    "GIT_AUTHOR_NAME" => "fixture", "GIT_AUTHOR_EMAIL" => "fixture@example.invalid",
    "GIT_COMMITTER_NAME" => "fixture", "GIT_COMMITTER_EMAIL" => "fixture@example.invalid",
    "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil
  }.freeze

  def workflow
    @workflow ||= WorkflowYaml.load(WORKFLOW)
  end

  def jobs
    workflow.fetch("jobs")
  end

  def gate
    jobs.fetch(GATE)
  end

  # An Actions expression without its ${{ }} wrapper, whitespace squeezed.
  def expression(text)
    text.to_s.strip.sub(/\A\$\{\{/, "").sub(/\}\}\z/, "").strip.gsub(/\s+/, " ")
  end

  # The top-level && operands of an expression; parentheses and quoted strings stay whole.
  def conjuncts(text)
    expr = expression(text)
    parts = []
    current = +""
    depth = 0
    quoted = false
    index = 0
    while index < expr.length
      char = expr[index]
      if quoted
        quoted = false if char == "'"
      elsif char == "'"
        quoted = true
      elsif char == "("
        depth += 1
      elsif char == ")"
        depth -= 1
      elsif depth.zero? && expr[index, 2] == "&&"
        parts << current.strip
        current = +""
        index += 2
        next
      end
      current << char
      index += 1
    end
    parts << current.strip
  end

  def path_entries(text)
    text.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
  end

  # Jobs that can run on a pull request or a push: all but changes, the gate and the dispatch-only jobs.
  def pull_request_jobs
    jobs.keys - ["changes", GATE] - DISPATCH_ONLY
  end

  def single_run_step(job, where)
    steps = job.fetch("steps").select { |step| step.key?("run") }
    assert_equal 1, steps.size, "#{where}: expected exactly one run step"
    steps.first
  end

  def run_bash(script, env, dir)
    Dir.mktmpdir("source-contracts-step") do |scratch|
      file = File.join(scratch, "step.sh")
      File.write(file, script)
      Open3.capture2e(env, "bash", "--noprofile", "--norc", "-eo", "pipefail", file, chdir: dir)
    end
  end

  def test_pr_and_main_push_have_no_paths_filter
    on = workflow.fetch("on")
    assert on.key?("pull_request"), "every pull request must start the workflow"
    assert on.key?("push"), "every push to main must start the workflow"
    pull_request = on["pull_request"] || {}
    push = on["push"] || {}
    %w[paths paths-ignore].each do |key|
      refute pull_request.key?(key), "pull_request must not carry #{key}; the changes job decides from the path list"
      refute push.key?(key), "push must not carry #{key}; the changes job decides from the path list"
    end
    assert_equal ["main"], push["branches"], "the push trigger covers main only"
  end

  def test_paths_file_keeps_the_old_filters
    entries = path_entries(File.read(PATHS_FILE))
    KEPT_FILTERS.each { |entry| assert_includes entries, entry, "the path list lost #{entry}" }
    OWN_FILES.each { |entry| assert_includes entries, entry, "the path list must list #{entry}" }
    assert_operator entries.size, :>=, OLD_FILTER_COUNT, "the path list is shorter than the filters it replaced"
    assert_equal entries.uniq, entries, "the path list repeats an entry"
    entries.each do |entry|
      refute_match(/\s/, entry, "an entry holds whitespace: #{entry.inspect}")
      refute_match(/\A!?\z|\A!?\//, entry, "an entry must be a repository-relative glob: #{entry.inspect}")
    end
    # The contracts that read this list check plain entries; an exclude line could drop what they see listed.
    assert_empty entries.select { |entry| entry.start_with?("!") },
                 "the path list must not exclude anything until the contracts that read it apply excludes"
  end

  def test_every_path_list_entry_selects_a_tracked_file
    path_entries(File.read(PATHS_FILE)).each do |entry|
      out, status = Open3.capture2e(REPO_GIT, "git", "-C", ROOT, "ls-files", "--", ":(top,glob)#{entry}")
      assert status.success?, "git ls-files #{entry}: #{out}"
      refute_empty out.strip, "#{entry} selects no tracked file; a renamed input would leave its contract unrun"
    end
  end

  def test_the_real_path_list_selects_what_the_suites_need
    selected = KEPT_FILTERS.flat_map { |entry| GLOB_SAMPLES.fetch(entry, [entry]) } + OWN_FILES
    Dir.mktmpdir("source-contracts-list") do |dir|
      git = lambda do |*args|
        out, status = Open3.capture2e(HERMETIC_GIT, "git", *args, chdir: dir)
        assert status.success?, "git #{args.join(' ')}: #{out}"
        out.strip
      end
      FileUtils.mkdir_p(File.join(dir, ".github"))
      FileUtils.cp(PATHS_FILE, File.join(dir, ".github/source-contracts-paths.txt"))
      git.call("init", "-q")
      git.call("add", ".")
      git.call("commit", "-q", "-m", "the real path list")
      base = git.call("rev-parse", "HEAD")
      decide = lambda do |path|
        git.call("checkout", "-q", "--detach", base)
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.open(File.join(dir, path), "a") { |file| file.write("# sample change\n") }
        git.call("add", "--", path)
        git.call("commit", "-q", "-m", "change #{path}")
        out, status = Open3.capture2e(HERMETIC_GIT, "bash", CHANGED_SCRIPT, base, "HEAD", chdir: dir)
        assert status.success?, "the script failed for #{path}: #{out}"
        out.lines.map(&:strip).grep(/\Arun=/).last
      end
      selected.each { |path| assert_equal "run=true", decide.call(path), "the path list must select #{path}" }
      UNSELECTED_SAMPLES.each { |path| assert_equal "run=false", decide.call(path), "#{path} alone must not run the suites" }
    end
  end

  def test_push_runs_never_cancel_or_replace_each_other
    group = workflow.dig("concurrency", "group").to_s
    segments = group.scan(/\$\{\{(.*?)\}\}/m).flatten.map { |segment| segment.strip.gsub(/\s+/, " ") }
    assert_includes segments, PUSH_GROUP, "every push run needs a concurrency group of its own commit"
    (segments - [PUSH_GROUP]).each do |segment|
      refute_match(/\bgithub\.(ref|ref_name|head_ref)\b/, segment, "only the push-aware segment may name the ref: #{segment}")
    end
    jobs.each { |name, job| refute job.key?("concurrency"), "#{name}: a job concurrency group could cancel a suite" }
  end

  def test_no_other_workflow_reports_the_gate_context
    WorkflowYaml.all(File.join(ROOT, ".github/workflows")).each do |file, data|
      next if file == File.basename(WORKFLOW)

      (data["jobs"] || {}).each do |key, job|
        refute_equal GATE, key, "#{file}: job #{key} would report the #{GATE} context"
        refute_equal GATE, (job.is_a?(Hash) ? job["name"] : nil).to_s.strip,
                     "#{file}: job #{key} would report the #{GATE} context"
      end
    end
  end

  def test_every_pull_request_job_needs_changes
    (SUITES - pull_request_jobs).each { |name| flunk "#{name} must stay a pull request job" }
    pull_request_jobs.each do |name|
      job = jobs.fetch(name)
      assert_includes Array(job["needs"]), "changes", "#{name} must need changes"
      parts = conjuncts(job["if"])
      assert_includes parts, RUN_CONDITION, "#{name} must run only on a dispatch or when changes says run"
      (parts - [RUN_CONDITION]).each do |part|
        refute_includes part, "||", "#{name}: an || outside the run condition could run it regardless"
        refute_match STATUS_FUNCTIONS, part, "#{name}: a status function would run it after changes failed"
      end
    end
    DISPATCH_ONLY.each do |name|
      job = jobs.fetch(name)
      assert_includes conjuncts(job["if"]), "github.event_name == 'workflow_dispatch'",
                      "#{name} must stay dispatch-only, so the gate sees it skipped on pull requests and pushes"
    end
    changes = jobs.fetch("changes")
    refute changes.key?("if"), "changes must run on every event"
    refute changes.key?("needs"), "changes must not wait for another job"
    assert_equal "ubuntu-24.04", changes["runs-on"]
  end

  def test_changes_job_compares_the_first_parent_or_the_pushed_range
    changes = jobs.fetch("changes")
    checkout = changes.fetch("steps").find { |step| step["uses"].to_s.start_with?("actions/checkout@") }
    refute_nil checkout, "changes must check out the commit it compares"
    assert_equal 2, checkout.fetch("with", {})["fetch-depth"], "the first parent must be in the clone"
    step = single_run_step(changes, "changes")
    assert_equal "${{ steps.#{step.fetch('id')}.outputs.run }}", changes.dig("outputs", "run"),
                 "the job output run must come from the deciding step"
    known = ["${{ github.event_name }}", "${{ github.event.before }}"]
    (step["env"] || {}).each_value { |value| assert_includes known, value, "unexpected env expression" }

    Dir.mktmpdir("source-contracts-changes") do |dir|
      git = lambda do |*args|
        out, status = Open3.capture2e(HERMETIC_GIT, "git", *args, chdir: dir)
        assert status.success?, "git #{args.join(' ')}: #{out}"
        out.strip
      end
      FileUtils.mkdir_p(File.join(dir, "scripts"))
      FileUtils.mkdir_p(File.join(dir, ".github"))
      FileUtils.cp(CHANGED_SCRIPT, File.join(dir, "scripts/source-contracts-changed.sh"))
      File.write(File.join(dir, ".github/source-contracts-paths.txt"), "app/**\n")
      commit = lambda do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.write(File.join(dir, path), text)
        git.call("add", "--", path)
        git.call("commit", "-q", "-m", "change #{path}")
        git.call("rev-parse", "HEAD")
      end
      decide = lambda do |event, before|
        Dir.mktmpdir("source-contracts-output") do |scratch|
          output = File.join(scratch, "output")
          File.write(output, "")
          values = { "${{ github.event_name }}" => event, "${{ github.event.before }}" => before }
          env = HERMETIC_GIT.merge("GITHUB_OUTPUT" => output)
          (step["env"] || {}).each { |name, value| env[name] = values.fetch(value) }
          out, status = run_bash(step.fetch("run"), env, dir)
          assert status.success?, "changes step failed for #{event}: #{out}"
          lines = File.read(output).lines.map(&:strip).grep(/\Arun=/)
          assert_equal 1, lines.size, "changes must write one run= line for #{event}, wrote #{lines.inspect}"
          lines.first
        end
      end

      git.call("init", "-q")
      git.call("add", ".")
      git.call("commit", "-q", "-m", "base")
      git.call("branch", "-M", "main")
      commit.call("app/a.txt", "base\n")
      before_app_change = commit.call("docs/a.md", "base\n")
      after_app_change = commit.call("app/a.txt", "changed\n")
      commit.call("docs/a.md", "changed\n")

      # A push compares github.event.before with HEAD, not the first parent.
      assert_equal "run=false", decide.call("push", after_app_change)
      assert_equal "run=true", decide.call("push", before_app_change)
      assert_equal "run=true", decide.call("push", "0" * 40)
      # A dispatch always runs.
      assert_equal "run=true", decide.call("workflow_dispatch", "")

      # A pull request is checked out as a merge commit whose first parent is the base branch tip.
      git.call("checkout", "-q", "-b", "feature")
      commit.call("docs/b.md", "feature\n")
      git.call("checkout", "-q", "main")
      git.call("merge", "-q", "--no-ff", "-m", "merge docs", "feature")
      assert_equal "run=false", decide.call("pull_request", "")
      git.call("checkout", "-q", "feature")
      commit.call("app/b.txt", "feature\n")
      git.call("checkout", "-q", "main")
      git.call("reset", "-q", "--hard", "HEAD^1")
      git.call("merge", "-q", "--no-ff", "-m", "merge app", "feature")
      assert_equal "run=true", decide.call("pull_request", "")
    end
  end

  def test_gate_needs_every_other_job
    assert_equal (jobs.keys - [GATE]).sort, Array(gate["needs"]).sort,
                 "the gate must wait for every other job, so none can fail unseen"
  end

  def test_gate_always_runs_and_is_named_source_contracts_gate
    assert_equal GATE, gate["name"], "the required check context is the job name"
    assert_equal GATE_CONDITION, expression(gate["if"])
    assert_equal "ubuntu-24.04", gate["runs-on"]
    named = jobs.reject { |key, _| key == GATE }.select { |_, job| job["name"] == GATE }
    assert_empty named.keys, "only the gate may report the #{GATE} context"
    jobs.each do |name, job|
      refute job.key?("continue-on-error"), "#{name}: continue-on-error would hide a failure from the gate"
      Array(job["steps"]).each_with_index do |step, index|
        label = (step["name"] || step["uses"] || step["run"]).to_s.lines.first.to_s.strip
        refute step.key?("continue-on-error"),
               "#{name} step #{index + 1} (#{label}): continue-on-error would end a failing step as success"
      end
    end
  end

  def test_gate_script_fails_on_failure_cancelled_or_unexpected_skip
    step = single_run_step(gate, GATE)
    assert_equal GATE_ENV, step["env"], "the gate reads the needed job results and the run decision from env"
    assert_equal "bash", step["shell"]
    needed = Array(gate["needs"])
    build = lambda do |run, overrides = {}|
      needed.each_with_object({}) do |name, all|
        result = if name == "changes" then "success"
                 elsif DISPATCH_ONLY.include?(name) || run != "true" then "skipped"
                 else "success"
                 end
        result = overrides.fetch(name, result)
        next if result == :absent

        all[name] = { "result" => result, "outputs" => name == "changes" ? { "run" => run } : {} }
      end
    end
    verdict = lambda do |needs_json, run|
      # A nil value unsets the variable, so a NEEDS_JSON in the caller's environment cannot leak in.
      env = { "NEEDS_JSON" => needs_json, "RUN" => run }
      out, status = run_bash(step.fetch("run"), env, ROOT)
      [status.success?, out]
    end
    passes = lambda do |label, needs_json, run|
      ok, out = verdict.call(needs_json, run)
      assert ok, "#{label}: the gate must pass\n#{out}"
    end
    fails = lambda do |label, needs_json, run, mention = nil|
      ok, out = verdict.call(needs_json, run)
      refute ok, "#{label}: the gate must fail\n#{out}"
      assert_includes out, mention, "#{label}: the gate must name #{mention}" if mention
    end

    passes.call("every suite ran and passed", JSON.generate(build.call("true")), "true")
    passes.call("nothing to run, suites skipped", JSON.generate(build.call("false")), "false")
    passes.call("nothing to run, a suite ran anyway and passed",
                JSON.generate(build.call("false", "web" => "success")), "false")

    pull_request_jobs.each do |name|
      fails.call("#{name} skipped although it had to run",
                 JSON.generate(build.call("true", name => "skipped")), "true", name)
      fails.call("#{name} missing from needs", JSON.generate(build.call("false", name => :absent)), "false", name)
    end
    (needed - ["changes"]).each do |name|
      %w[failure cancelled].each do |result|
        fails.call("#{name} #{result}", JSON.generate(build.call("true", name => result)), "true", name)
        fails.call("#{name} #{result} with nothing to run",
                   JSON.generate(build.call("false", name => result)), "false", name)
      end
    end
    # A changes job that failed after it wrote its output still proves nothing.
    %w[failure cancelled skipped].each do |result|
      ["", "false", "true"].each do |run|
        fails.call("changes #{result} with run=#{run}", JSON.generate(build.call(run, "changes" => result)), run, "changes")
      end
    end
    fails.call("changes missing", JSON.generate(build.call("true", "changes" => :absent)), "true", "changes")
    fails.call("unknown result", JSON.generate(build.call("true", "web" => "neutral")), "true", "web")
    fails.call("changes gave no decision", JSON.generate(build.call("")), "")
    fails.call("changes gave a malformed decision", JSON.generate(build.call("yes")), "yes")
    fails.call("needs is not JSON", "{not json", "true")
    fails.call("needs is not a mapping", "[]", "true")
    fails.call("needs is absent", nil, "true")
  end
end
