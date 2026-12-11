# frozen_string_literal: true

# Policy for every workflow under .github/workflows.
#
# Secrets live only in deployment environments, so a job that reads one must name the environment that
# holds it; a job without one reads an empty value today and whatever a later repository-level copy holds
# tomorrow. pull_request_target runs with the base repository's token on pull request events, so only the
# files listed in PR_TARGET_FILES may use it, and they never run pull request code or read a secret beyond
# GITHUB_TOKEN. Every workflow declares its token scope at the top, so a job added later without a block of
# its own starts from that scope instead of the repository default. No workflow keeps the production app
# identity on a debug build.
#
# Each rule returns one message per violation. The tests run every rule over the real workflows (no
# violation allowed) and over in-memory fixtures, where each mutation of a clean fixture must produce
# exactly one violation, so a rule that stopped firing is caught here and not on a real workflow.
require "minitest/autorun"
require_relative "lib/workflow_yaml"

class WorkflowPolicyTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOWS = File.join(ROOT, ".github/workflows")

  # The secrets each deployment environment holds. SYMBOL_VAULT_TOKEN stays listed until the symbol vault
  # moves to the App credential.
  ENV_SECRETS = {
    "engine-ci" => %w[
      ANDROID_KEYSTORE_BASE64 ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD
      ENGINE_REPO_TOKEN SIMKL_CLIENT_ID SIMKL_CLIENT_SECRET TRAKT_CLIENT_ID TRAKT_CLIENT_SECRET
      VORTX_EDGE_SECRET VORTX_KEYSTORE_PASSWORD VORTX_KEYSTORE_PATH VORTX_KEY_ALIAS VORTX_KEY_PASSWORD
      VORTX_BIN_APP_PRIVATE_KEY SYMBOL_VAULT_TOKEN
    ].freeze,
    "release-approval" => %w[RELEASE_FEED_RECEIPT_SECRET].freeze,
    "engine-bin-publish" => %w[VORTX_BIN_APP_PRIVATE_KEY].freeze
  }.freeze
  # The only workflow files that may run on pull_request_target.
  PR_TARGET_FILES = %w[cla.yml engine-leak-guard-pr.yml].freeze
  PRODUCTION_IDENTITY = "vortx.debug.productionIdentity"

  # A checkout ref or repository that names pull request code.
  PULL_REQUEST_REF = %r{github\.event\.pull_request|github\.event\.number|github\.head_ref|refs/pull/}i.freeze
  # A command that puts other commits into the working tree. A pull_request_target job reads pull request
  # commits only as git data, so it has no use for any of these, and a ref can name a pull request
  # indirectly (FETCH_HEAD, a local ref written by the data fetch, a variable).
  WORKTREE_SWITCH = /\bgit(?:\s+-[Cc]\s+\S+|\s+--?[\w-]+(?:=\S+)?)*\s+(?:checkout|switch|worktree\s+add)\b|\bgh\s+pr\s+checkout\b/.freeze
  # Text a pull request author or commenter controls. Interpolated into a script it runs as code; it may
  # reach a step only through env.
  UNTRUSTED_TEXT = /\bgithub\.head_ref\b|\bgithub\.event\.[\w.*\[\]]*?\.(?:body|title|message|page_name|
                    head\.(?:ref|label|repo\.default_branch)|author\.(?:name|email))\b/ix.freeze

  def workflows
    @workflows ||= WorkflowYaml.all(WORKFLOWS)
  end

  def workflow_texts
    Dir.glob(File.join(WORKFLOWS, "*.{yml,yaml}")).sort.map { |path| [File.basename(path), File.read(path)] }
  end

  def jobs_of(spec)
    jobs = spec["jobs"]
    jobs.is_a?(Hash) ? jobs.select { |_, job| job.is_a?(Hash) } : {}
  end

  def steps_of(job)
    Array(job["steps"]).select { |step| step.is_a?(Hash) }
  end

  def triggers(spec)
    on = spec["on"]
    names = case on
            when Hash then on.keys
            when Array then on
            else [on]
            end
    names.compact.map(&:to_s)
  end

  def environment_name(job)
    environment = job["environment"]
    (environment.is_a?(Hash) ? environment["name"] : environment).to_s.strip
  end

  def write_all?(permissions)
    permissions.is_a?(String) && permissions.strip == "write-all"
  end

  # Rule S1: a job reads only secrets that the environment it names holds.
  def secret_environment_violations(file, spec)
    found = []
    outside = WorkflowYaml.secret_names(spec.reject { |key, _| key == "jobs" })
    unless outside.empty?
      found << "#{file}: reads #{outside.join(', ')} outside any job, where no environment can hold it"
    end
    WorkflowYaml.jobs_with_secret(spec).each do |id, names|
      environment = environment_name(spec.fetch("jobs").fetch(id))
      held = ENV_SECRETS[environment]
      if environment.empty?
        found << "#{file} job #{id}: reads #{names.join(', ')} without naming an environment"
      elsif held.nil?
        found << "#{file} job #{id}: reads #{names.join(', ')} from environment #{environment}, which holds no listed secret"
      elsif !(names - held).empty?
        found << "#{file} job #{id}: reads #{(names - held).join(', ')}, which environment #{environment} does not hold"
      end
    end
    found
  end

  # Rule S8: pull_request_target only in the allowed files.
  def pull_request_target_file_violations(all)
    all.each_with_object([]) do |(file, spec), found|
      next unless triggers(spec).include?("pull_request_target")
      next if PR_TARGET_FILES.include?(file)

      found << "#{file}: pull_request_target is allowed only in #{PR_TARGET_FILES.join(' and ')}"
    end
  end

  # Rule S8: a pull_request_target workflow never runs pull request code and reads no secret but GITHUB_TOKEN.
  def pull_request_code_violations(file, spec)
    found = []
    secrets = WorkflowYaml.secret_names(spec)
    unless secrets.empty?
      found << "#{file}: reads #{secrets.join(', ')}; a pull_request_target workflow may read only GITHUB_TOKEN"
    end
    jobs_of(spec).each do |id, job|
      steps_of(job).each_with_index do |step, index|
        where = "#{file} job #{id} step #{index + 1}"
        with = step["with"].is_a?(Hash) ? step["with"] : {}
        if step["uses"].to_s.match?(%r{\Aactions/checkout@}i) &&
           %w[ref repository].any? { |key| with[key].to_s.match?(PULL_REQUEST_REF) }
          found << "#{where}: checks out pull request code"
        end
        if step["run"].to_s.match?(WORKTREE_SWITCH)
          found << "#{where}: changes the working tree with git; read pull request commits only as data"
        end
        scripts = [step["run"], with["script"]].compact.map(&:to_s)
        if scripts.any? { |text| WorkflowYaml.expressions(text).any? { |expr| expr.match?(UNTRUSTED_TEXT) } }
          found << "#{where}: interpolates pull request or comment text into a script; pass it through env"
        end
      end
    end
    found
  end

  # Rule S8: an explicit token scope at the top of every workflow, and write-all nowhere.
  def permission_violations(file, spec)
    found = []
    if spec["permissions"].nil?
      found << "#{file}: no top-level permissions block, so a job without its own block gets the repository default"
    end
    found << "#{file}: top-level permissions is write-all" if write_all?(spec["permissions"])
    jobs_of(spec).each do |id, job|
      found << "#{file} job #{id}: permissions is write-all" if write_all?(job["permissions"])
    end
    found
  end

  # Rule 7.17: the production identity opt-out is for the owner's own machine, never CI.
  def production_identity_violations(file, text)
    return [] unless text.include?(PRODUCTION_IDENTITY)

    ["#{file}: sets #{PRODUCTION_IDENTITY}, which keeps the production app identity on a debug build"]
  end

  def fixture(text)
    WorkflowYaml.parse(text, "fixture.yml")
  end

  # base with from replaced by to; from must occur exactly once, so a mutation is never a silent no-op.
  def mutate(base, from, to)
    assert_equal 1, base.scan(from).size, "the fixture must hold #{from.inspect} exactly once"
    base.sub(from) { to }
  end

  def assert_fires_once(label, violations)
    assert_equal 1, violations.size, "#{label}: expected exactly one violation, got #{violations.inspect}"
  end

  def assert_clean(label, violations)
    assert_empty violations, "#{label}: expected no violation, got #{violations.inspect}"
  end

  SECRET_BASE = <<~YAML
    name: fixture
    on: workflow_dispatch
    permissions:
      contents: read
    jobs:
      build:
        runs-on: ubuntu-24.04
        environment: engine-ci
        steps:
          - id: secrets
            run: echo "ready=true" >> "$GITHUB_OUTPUT"
          - run: test -n "$TOKEN"
            env:
              TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}
      report:
        runs-on: ubuntu-24.04
        steps:
          - if: steps.secrets.outputs.ready == 'true'
            run: gh api repos/example/example
            env:
              GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
  YAML

  PR_TARGET_BASE = <<~YAML
    name: fixture
    on:
      pull_request_target:
        types: [opened, synchronize, reopened]
    permissions:
      contents: read
    jobs:
      scan:
        runs-on: ubuntu-24.04
        steps:
          - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
            with:
              ref: ${{ github.event.repository.default_branch }}
              persist-credentials: false
              fetch-depth: 0
          - name: Fetch the pull request head as data
            env:
              PR_NUMBER: ${{ github.event.pull_request.number }}
              PR_TITLE: ${{ github.event.pull_request.title }}
            run: |
              git fetch --no-tags origin "+refs/pull/${PR_NUMBER}/head:refs/remotes/pr/head"
              git log -1 --format=%H refs/remotes/pr/head
              printf '%s\\n' "$PR_TITLE" | wc -c
          - uses: actions/github-script@3a2844b7e9c422d3c10d287c895573f7108da1b3 # v9.0.0
            with:
              github-token: ${{ secrets.GITHUB_TOKEN }}
              script: |
                const body = context.payload.comment ? context.payload.comment.body : '';
                core.info(String(body.length));
  YAML

  PERMISSIONS_BASE = <<~YAML
    name: fixture
    on: workflow_dispatch
    permissions:
      contents: read
    jobs:
      build:
        runs-on: ubuntu-24.04
        permissions: {}
        steps:
          - run: ./gradlew assembleDebug
  YAML

  def test_secret_use_requires_matching_environment
    violations = workflows.flat_map { |file, spec| secret_environment_violations(file, spec) }
    assert_empty violations, violations.join("\n")
    readers = workflows.values.flat_map { |spec| WorkflowYaml.jobs_with_secret(spec).keys }
    refute_empty readers, "the scan found no job that reads a secret; it would pass anything"
  end

  def test_secret_environment_rule_fires_once_per_mutation
    rule = ->(text) { secret_environment_violations("fixture.yml", fixture(text)) }
    assert_clean("clean fixture", rule.call(SECRET_BASE))
    assert_clean("environment as a mapping",
                 rule.call(mutate(SECRET_BASE, "environment: engine-ci\n",
                                  "environment:\n      name: engine-ci\n      url: https://example.invalid\n")))
    assert_clean("secret names are case-insensitive",
                 rule.call(mutate(SECRET_BASE, "secrets.ENGINE_REPO_TOKEN", "secrets.engine_repo_token")))
    assert_clean("the job may read another secret its environment holds",
                 rule.call(mutate(SECRET_BASE, "secrets.ENGINE_REPO_TOKEN", "secrets.VORTX_EDGE_SECRET")))

    {
      "no environment" => ["    environment: engine-ci\n", ""],
      "an environment without that secret" => ["environment: engine-ci", "environment: release-approval"],
      "an environment chosen by expression" => ["environment: engine-ci", "environment: ${{ inputs.target }}"],
      "a job without an environment reads a secret" =>
        ["GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}", "GH_TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}"],
      "a bare if reads a secret" =>
        ["if: steps.secrets.outputs.ready == 'true'", "if: secrets.VORTX_EDGE_SECRET != ''"],
      "the whole secrets context" =>
        ["TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}", "TOKEN: ${{ toJSON(secrets) }}"],
      "a secret read by index" =>
        ["TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}", "TOKEN: ${{ secrets['ENGINE_REPO_TOKEN'] }}"],
      "a workflow-level secret" =>
        ["permissions:\n", "env:\n  TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}\npermissions:\n"],
      "a reusable call that inherits secrets" =>
        ["    runs-on: ubuntu-24.04\n    steps:\n      - if:",
         "    uses: ./.github/workflows/fixture-called.yml\n    secrets: inherit\n  unused:\n    runs-on: ubuntu-24.04\n    steps:\n      - if:"]
    }.each do |label, (from, to)|
      assert_fires_once(label, rule.call(mutate(SECRET_BASE, from, to)))
    end
  end

  def test_unknown_secret_names_fail
    rule = ->(text) { secret_environment_violations("fixture.yml", fixture(text)) }
    violations = rule.call(mutate(SECRET_BASE, "secrets.ENGINE_REPO_TOKEN", "secrets.NOPE"))
    assert_fires_once("an unknown secret in engine-ci", violations)
    assert_includes violations.first, "NOPE"
    assert_includes violations.first, "engine-ci"
    ENV_SECRETS.each do |environment, held|
      other = ENV_SECRETS.values.flatten.uniq.sort.find { |name| !held.include?(name) }
      text = mutate(mutate(SECRET_BASE, "environment: engine-ci", "environment: #{environment}"),
                    "secrets.ENGINE_REPO_TOKEN", "secrets.#{other}")
      assert_fires_once("#{other} read in #{environment}", rule.call(text))
    end
  end

  def test_pull_request_target_only_in_allowed_files
    violations = pull_request_target_file_violations(workflows)
    assert_empty violations, violations.join("\n")

    allowed = PR_TARGET_FILES.each_with_object({}) { |file, all| all[file] = fixture(PR_TARGET_BASE) }
    allowed["android.yml"] = fixture(PERMISSIONS_BASE)
    assert_clean("the allowed files", pull_request_target_file_violations(allowed))
    {
      "a mapping trigger" => PR_TARGET_BASE,
      "a string trigger" => mutate(PERMISSIONS_BASE, "on: workflow_dispatch", "on: pull_request_target"),
      "a list trigger" => mutate(PERMISSIONS_BASE, "on: workflow_dispatch", "on: [push, pull_request_target]")
    }.each do |label, text|
      assert_fires_once(label, pull_request_target_file_violations(allowed.merge("other.yml" => fixture(text))))
    end
  end

  def test_pull_request_target_jobs_never_run_pr_code
    targets = workflows.select { |_, spec| triggers(spec).include?("pull_request_target") }
    violations = targets.flat_map { |file, spec| pull_request_code_violations(file, spec) }
    assert_empty violations, violations.join("\n")

    rule = ->(text) { pull_request_code_violations("fixture.yml", fixture(text)) }
    assert_clean("clean fixture", rule.call(PR_TARGET_BASE))
    default_ref = "ref: ${{ github.event.repository.default_branch }}"
    fetch = %(git log -1 --format=%H refs/remotes/pr/head\n)
    {
      "checkout of the head sha" => [default_ref, "ref: ${{ github.event.pull_request.head.sha }}"],
      "checkout of the head ref" => [default_ref, "ref: ${{ github.head_ref }}"],
      "checkout of the merge ref" => [default_ref, "ref: refs/pull/${{ github.event.number }}/merge"],
      "checkout of the fork repository" =>
        [default_ref, "repository: ${{ github.event.pull_request.head.repo.full_name }}"],
      "git checkout of the fetched head" => [fetch, "#{fetch}          git checkout refs/remotes/pr/head\n"],
      "git switch to the fetched head" => [fetch, "#{fetch}          git switch --detach FETCH_HEAD\n"],
      "git worktree of the fetched head" => [fetch, "#{fetch}          git worktree add ../pr refs/remotes/pr/head\n"],
      "git -C checkout" => [fetch, %(#{fetch}          git -C "$GITHUB_WORKSPACE" checkout FETCH_HEAD\n)],
      "gh pr checkout" => [fetch, %(#{fetch}          gh pr checkout "$PR_NUMBER"\n)],
      "a secret beyond GITHUB_TOKEN" =>
        ["github-token: ${{ secrets.GITHUB_TOKEN }}", "github-token: ${{ secrets.ENGINE_REPO_TOKEN }}"],
      "the title in a run" => ['"$PR_TITLE"', '"${{ github.event.pull_request.title }}"'],
      "the body in a run" => ['"$PR_TITLE"', '"${{ github.event.pull_request.body }}"'],
      "the head ref in a run" => ['"$PR_TITLE"', '"${{ github.event.pull_request.head.ref }}"'],
      "a comment in a run" => ['"$PR_TITLE"', '"${{ github.event.comment.body }}"'],
      "the fork default branch in a run" =>
        ['"$PR_TITLE"', '"${{ github.event.pull_request.head.repo.default_branch }}"'],
      "a comment in a script" =>
        ["context.payload.comment ? context.payload.comment.body : ''", "'${{ github.event.comment.body }}'"]
    }.each do |label, (from, to)|
      assert_fires_once(label, rule.call(mutate(PR_TARGET_BASE, from, to)))
    end
  end

  def test_every_workflow_declares_top_level_permissions
    refute_empty workflows, "no workflow found under #{WORKFLOWS}"
    violations = workflows.flat_map { |file, spec| permission_violations(file, spec) }
    assert_empty violations, violations.join("\n")

    rule = ->(text) { permission_violations("fixture.yml", fixture(text)) }
    assert_clean("clean fixture", rule.call(PERMISSIONS_BASE))
    assert_clean("an empty top-level block", rule.call(mutate(PERMISSIONS_BASE, "permissions:\n  contents: read\n",
                                                               "permissions: {}\n")))
    assert_clean("read-all", rule.call(mutate(PERMISSIONS_BASE, "permissions:\n  contents: read\n",
                                              "permissions: read-all\n")))
    {
      "no top-level block" => ["permissions:\n  contents: read\n", ""],
      "an empty top-level key" => ["permissions:\n  contents: read\n", "permissions:\n"],
      "write-all at the top" => ["permissions:\n  contents: read\n", "permissions: write-all\n"],
      "write-all on a job" => ["permissions: {}", "permissions: write-all"]
    }.each do |label, (from, to)|
      assert_fires_once(label, rule.call(mutate(PERMISSIONS_BASE, from, to)))
    end
  end

  def test_debug_production_identity_never_set_in_ci
    texts = workflow_texts
    refute_empty texts, "no workflow found under #{WORKFLOWS}"
    violations = texts.flat_map { |file, text| production_identity_violations(file, text) }
    assert_empty violations, violations.join("\n")

    assert_clean("clean fixture", production_identity_violations("fixture.yml", PERMISSIONS_BASE))
    {
      "a Gradle flag" => "./gradlew assembleDebug -P#{PRODUCTION_IDENTITY}=true",
      "a Gradle project variable" =>
        "./gradlew assembleDebug\n        env:\n          ORG_GRADLE_PROJECT_#{PRODUCTION_IDENTITY}: \"true\""
    }.each do |label, command|
      text = mutate(PERMISSIONS_BASE, "./gradlew assembleDebug", command)
      fixture(text)
      assert_fires_once(label, production_identity_violations("fixture.yml", text))
    end
  end
end
