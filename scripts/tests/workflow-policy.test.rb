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

  # The secrets each deployment environment holds or is about to hold. Two engine-ci names are listed ahead
  # of the environment and not held yet: SYMBOL_VAULT_TOKEN, which stays listed until the symbol vault moves
  # to the App credential (Task 16), and VORTX_BIN_APP_PRIVATE_KEY, which arrives with the App (Task 18), as
  # does the engine-bin-publish environment itself. Until then this test cannot flag a read of either name in
  # engine-ci, and such a read resolves to an empty value.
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

  # The only ref and repository a pull_request_target checkout may name: the base repository's own branch or
  # commit. Any other value can name pull request code, directly or through a value set earlier (an event
  # field such as after, env, a step output).
  BASE_CHECKOUT = {
    "ref" => %w[github.event.repository.default_branch github.base_ref github.sha].freeze,
    "repository" => %w[github.repository].freeze
  }.freeze
  SOLE_EXPRESSION = /\A\$\{\{\s*([\w.-]+)\s*\}\}\z/.freeze
  # The git subcommands a pull_request_target run may use. It reads pull request commits only as git data,
  # and a ref can name a pull request indirectly (FETCH_HEAD, a local ref written by the data fetch, a
  # variable), so every subcommand that can put other commits into the working tree is refused by omission.
  READ_ONLY_GIT = %w[fetch rev-list rev-parse log diff ls-tree cat-file show merge-base for-each-ref config].freeze
  # git's global options that take the next word as their value.
  GIT_VALUE_OPTIONS = %w[-C -c --git-dir --work-tree --namespace --super-prefix --config-env --attr-source].freeze
  # gh commands that put other commits on disk.
  GH_CHECKOUTS = [%w[pr checkout], %w[repo clone]].freeze
  # A git or gh word that is not part of a longer name, a path segment or a URL. Case-insensitive, since a
  # macOS runner's file system is.
  TOOL_WORD = %r{(?<![\w.-])(git|gh)(?![\w./@:-])}i.freeze
  # Unquoted characters that end a simple shell command.
  COMMAND_END = ";&|()<>`\n"
  # Event fields a pull_request_target script may interpolate: numbers, commit ids and the base repository's
  # default branch. Every other event field, github.head_ref and the whole github context can carry text a
  # pull request author or commenter wrote, which interpolated into a script runs as code; it reaches a step
  # only through env, read there as a shell variable.
  EVENT_SCALARS = %w[
    github.event.number github.event.pull_request.number github.event.pull_request.id
    github.event.pull_request.head.sha github.event.pull_request.base.sha
    github.event.repository.default_branch github.event.repository.id
    github.event.issue.number github.event.comment.id
  ].freeze
  # Contexts that hold whatever an earlier step, job or caller put there, which can be pull request text.
  CARRIED_CONTEXTS = %w[env steps needs matrix inputs].freeze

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
  # Everything it runs is in its own steps, where these rules can read it: a called workflow or a local action
  # runs in the same context (the event, the token, the secrets of any environment it names) unchecked.
  def pull_request_code_violations(file, spec)
    found = []
    secrets = WorkflowYaml.secret_names(spec)
    unless secrets.empty?
      found << "#{file}: reads #{secrets.join(', ')}; a pull_request_target workflow may read only GITHUB_TOKEN"
    end
    jobs_of(spec).each do |id, job|
      if job.key?("uses")
        found << "#{file} job #{id}: calls #{job['uses']}, which runs in this pull_request_target context " \
                 "where these rules do not read it; put its steps in this job"
      end
      steps_of(job).each_with_index do |step, index|
        found.concat(pull_request_step_violations("#{file} job #{id} step #{index + 1}", step))
      end
    end
    found
  end

  def pull_request_step_violations(where, step)
    found = []
    uses = step["uses"].to_s.strip
    with = action_inputs(step)
    if uses.start_with?("./")
      found << "#{where}: runs the local action #{uses}, which these rules do not read; put its steps here"
    end
    if uses.match?(%r{\Aactions/checkout@}i)
      named = BASE_CHECKOUT.keys.reject do |key|
        with[key].all? { |value| base_checkout_value?(value, BASE_CHECKOUT.fetch(key)) }
      end
      found << "#{where}: checks out a #{named.join(' and ')} other than the base repository's own" unless named.empty?
    end
    writes = tree_writing_commands(step["run"])
    unless writes.empty?
      found << "#{where}: runs #{writes.join(', ')}; a pull_request_target job reads pull request commits only " \
               "as data (git #{READ_ONLY_GIT.join(', ')})"
    end
    scripts = [step["run"], step["shell"]] + with["script"]
    reads = scripts.flat_map { |script| interpolated_reads(script) }.uniq
    unless reads.empty?
      found << "#{where}: interpolates #{reads.join(', ')} into a script; pass pull request text through env " \
               "and read it as a shell variable"
    end
    found
  end

  # A step's with values by lower-cased input name: the runner hands an action each input as
  # INPUT_<NAME in upper case>, so Ref and ref reach actions/checkout as the same input.
  def action_inputs(step)
    inputs = Hash.new { |_, _| [] }
    with = step["with"].is_a?(Hash) ? step["with"] : {}
    with.each { |name, value| inputs[name.to_s.downcase] += [value] }
    inputs
  end

  # An absent checkout input keeps the base; a set one must be exactly one of the allowed expressions.
  def base_checkout_value?(value, allowed)
    return true if value.nil? || value.to_s.strip.empty?

    match = value.to_s.strip.match(SOLE_EXPRESSION)
    !match.nil? && allowed.include?(match[1].downcase)
  end

  # The git subcommands and gh checkouts in a run script that are not read-only, as "git <subcommand>".
  def tree_writing_commands(script)
    text = script.to_s.gsub(/\\\r?\n/, " ")
    found = []
    text.scan(TOOL_WORD) do
      match = Regexp.last_match
      words = shell_words(text[match.end(0)..-1])
      if match[1].casecmp?("git")
        subcommand = git_subcommand(words)
        found << "git #{subcommand}" unless subcommand.nil? || READ_ONLY_GIT.include?(subcommand)
      else
        command = words.reject { |word| word.start_with?("-") }.first(2)
        found << "gh #{command.join(' ')}" if GH_CHECKOUTS.include?(command)
      end
    end
    found.uniq
  end

  # The word after git's global options, or nil when there is none (git --version).
  def git_subcommand(words)
    index = 0
    while index < words.size && words[index].start_with?("-")
      index += GIT_VALUE_OPTIONS.include?(words[index]) ? 2 : 1
    end
    words[index]
  end

  # The words of the simple shell command at the start of text, with quotes and backslashes resolved; it
  # ends at an unquoted operator or newline. An expansion stays as written ($), which no allowlist holds.
  def shell_words(text)
    words = []
    word = nil
    quote = nil
    index = 0
    while index < text.length
      char = text[index]
      if quote
        if char == quote
          quote = nil
        elsif quote == '"' && char == "\\" && index + 1 < text.length
          index += 1
          word << text[index]
        else
          word << char
        end
      elsif char == "'" || char == '"'
        quote = char
        word ||= +""
      elsif COMMAND_END.include?(char)
        break
      elsif char.match?(/\s/)
        words << word if word
        word = nil
      elsif char == "\\" && index + 1 < text.length
        index += 1
        word = (word || +"") << text[index]
      else
        word = (word || +"") << char
      end
      index += 1
    end
    words << word if word
    words
  end

  # The context reads in a script's expressions that can carry pull request or comment text.
  def interpolated_reads(script)
    paths = WorkflowYaml.expressions(script).flat_map { |expr| WorkflowYaml.context_paths(expr) }
    paths.select { |path| untrusted_read?(path) }.map { |path| path.map { |step| step || "[...]" }.join(".") }
  end

  def untrusted_read?(path)
    return CARRIED_CONTEXTS.include?(path.first) unless path.first == "github"
    return true if path.size == 1 || path[1].nil? || path[1] == "head_ref"
    return false unless path[1] == "event"

    path.include?(nil) || !EVENT_SCALARS.include?(path.join("."))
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

    # The runner ends an expression at the first }} outside a string literal, so a }} inside one hides nothing.
    no_environment = mutate(SECRET_BASE, "    environment: engine-ci\n", "")
    {
      "a secret read by index after a quoted }}" => "TOKEN: ${{ format('}}{0}', secrets['ENGINE_REPO_TOKEN']) }}",
      "the whole secrets context after a quoted }}" => "TOKEN: ${{ format('}}{0}', toJSON(secrets)) }}"
    }.each do |label, to|
      assert_fires_once(label, rule.call(mutate(no_environment, "TOKEN: ${{ secrets.ENGINE_REPO_TOKEN }}", to)))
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

  # A called workflow or a local action runs in the caller's pull_request_target context (its event, its
  # token, and the secrets of any environment it names), but these rules read only the caller's steps.
  def test_pull_request_target_jobs_call_no_other_workflow_or_local_action
    rule = ->(text) { pull_request_code_violations("fixture.yml", fixture(text)) }
    jobs = "jobs:\n  scan:\n"
    step = "      - name: Fetch the pull request head as data\n"
    {
      "a local reusable workflow" => [jobs, "jobs:\n  check:\n    uses: ./.github/workflows/cla-check.yml\n  scan:\n"],
      "a remote reusable workflow" =>
        [jobs, "jobs:\n  check:\n    uses: example/shared/.github/workflows/scan.yml@#{'0' * 40}\n  scan:\n"],
      "a local action" => [step, "      - uses: ./.github/actions/scan\n#{step}"],
      "a local action at the root" => [step, "      - uses: ./\n#{step}"]
    }.each do |label, (from, to)|
      assert_fires_once(label, rule.call(mutate(PR_TARGET_BASE, from, to)))
    end
  end

  def test_pull_request_target_checkout_names_only_the_base
    rule = ->(text) { pull_request_code_violations("fixture.yml", fixture(text)) }
    default_ref = "ref: ${{ github.event.repository.default_branch }}"
    credentials = "persist-credentials: false"
    {
      "no ref" => ["          #{default_ref}\n", ""],
      "the base ref" => [default_ref, "ref: ${{ github.base_ref }}"],
      "the base commit" => [default_ref, "ref: ${{ github.sha }}"],
      "the default branch without spaces" => [default_ref, "ref: ${{github.event.repository.default_branch}}"],
      "the base repository" => [credentials, "repository: ${{ github.repository }}\n          #{credentials}"]
    }.each do |label, (from, to)|
      assert_clean(label, rule.call(mutate(PR_TARGET_BASE, from, to)))
    end
    {
      "the event after sha" => [default_ref, "ref: ${{ github.event.after }}"],
      "a ref from env" => [default_ref, "ref: ${{ env.HEAD_SHA }}"],
      "a ref from a step output" => [default_ref, "ref: ${{ steps.pr.outputs.sha }}"],
      "a repository from env" => [credentials, "repository: ${{ env.HEAD_REPO }}\n          #{credentials}"],
      "an input name in another case" => [credentials, "Ref: ${{ github.event.after }}\n          #{credentials}"]
    }.each do |label, (from, to)|
      assert_fires_once(label, rule.call(mutate(PR_TARGET_BASE, from, to)))
    end
  end

  def test_pull_request_target_git_reads_commits_only_as_data
    rule = ->(text) { pull_request_code_violations("fixture.yml", fixture(text)) }
    fetch = %(git log -1 --format=%H refs/remotes/pr/head\n)
    with_command = ->(command) { mutate(PR_TARGET_BASE, fetch, "#{fetch}          #{command}\n") }
    [
      %(commits=$(git rev-list refs/remotes/pr/head --not "origin/${DEFAULT_BRANCH}")),
      %(git -C "$GITHUB_WORKSPACE" diff --name-only HEAD refs/remotes/pr/head),
      "git --no-pager show --stat refs/remotes/pr/head",
      "git -c core.quotepath=off ls-tree -r --name-only refs/remotes/pr/head",
      "git cat-file -t refs/remotes/pr/head",
      "git merge-base HEAD refs/remotes/pr/head",
      "git for-each-ref refs/remotes/pr",
      "git rev-parse refs/remotes/pr/head",
      "git config --get remote.origin.url",
      "git --version",
      "gh pr view \"$PR_NUMBER\" --json number"
    ].each do |command|
      assert_clean(command, rule.call(with_command.call(command)))
    end
    [
      "git reset --hard refs/remotes/pr/head",
      "git restore --source=refs/remotes/pr/head --worktree -- .",
      "git merge --ff-only refs/remotes/pr/head",
      %(git pull origin "pull/${PR_NUMBER}/head"),
      %(git clone "$HEAD_REPO_URL" pr),
      "git archive refs/remotes/pr/head | tar -x",
      %(git --work-tree "$GITHUB_WORKSPACE" checkout refs/remotes/pr/head -- .),
      "git -c advice.detachedHead=false \\\n          checkout refs/remotes/pr/head",
      "git read-tree -u --reset refs/remotes/pr/head",
      "git apply pr.patch",
      "git am pr.mbox",
      "git cherry-pick refs/remotes/pr/head",
      "git rebase refs/remotes/pr/head",
      "git stash pop",
      "git submodule update --init --remote",
      "git --git-dir .git checkout refs/remotes/pr/head",
      %(git "checkout" refs/remotes/pr/head),
      "/usr/bin/git checkout refs/remotes/pr/head",
      "head=$(git checkout refs/remotes/pr/head)",
      "git $(printf checkout) refs/remotes/pr/head",
      %(gh repo clone "$HEAD_REPO" pr)
    ].each do |command|
      assert_fires_once(command, rule.call(with_command.call(command)))
    end
  end

  def test_pull_request_target_scripts_interpolate_no_pull_request_text
    rule = ->(text) { pull_request_code_violations("fixture.yml", fixture(text)) }
    title = '"$PR_TITLE"'
    [
      '"${{ github.event.pull_request.number }}"',
      '"${{ github.event.pull_request.head.sha }}"',
      '"${{ github.event.repository.default_branch }}"',
      '"${{ github.repository }}"',
      '"${{ runner.temp }}"',
      %("${{ 'literal text' }}")
    ].each do |to|
      assert_clean(to, rule.call(mutate(PR_TARGET_BASE, title, to)))
    end
    [
      "'${{ toJSON(github.event.pull_request) }}'",
      "'${{ toJSON(github.event) }}'",
      "'${{ toJSON(github) }}'",
      %("${{ github.event.pull_request['title'] }}"),
      %("${{ github.event.pull_request.head['ref'] }}"),
      %("${{ github[format('{0}', 'event')].pull_request.title }}"),
      '"${{ github . event . pull_request . title }}"',
      '"${{ github.event.pull_request.*.title }}"',
      %("${{ format('}}{0}', github.event.pull_request.title) }}"),
      '"${{ env.PR_TITLE }}"',
      '"${{ steps.pr.outputs.title }}"',
      '"${{ needs.meta.outputs.title }}"'
    ].each do |to|
      assert_fires_once(to, rule.call(mutate(PR_TARGET_BASE, title, to)))
    end
    comment = "context.payload.comment ? context.payload.comment.body : ''"
    assert_fires_once("the comment as JSON in a script",
                      rule.call(mutate(PR_TARGET_BASE, comment, "'${{ toJSON(github.event.comment) }}'")))
    assert_fires_once("a script input name in another case",
                      rule.call(mutate(mutate(PR_TARGET_BASE, "script: |", "Script: |"),
                                       comment, "'${{ toJSON(github.event.comment) }}'")))
    assert_fires_once("the title in a custom shell",
                      rule.call(mutate(PR_TARGET_BASE, "        run: |\n",
                                       "        shell: bash -c \"${{ github.event.pull_request.title }}\" {0}\n" \
                                       "        run: |\n")))
  end

  def test_expression_scanner_reads_like_the_runner
    assert_equal [" format('}}{0}', x) ", " y "], WorkflowYaml.expressions("a ${{ format('}}{0}', x) }} b ${{ y }}")
    assert_equal [" 'it''s }}' "], WorkflowYaml.expressions("${{ 'it''s }}' }}")
    assert_equal [" unclosed }"], WorkflowYaml.expressions("${{ unclosed }")
    assert_equal [%w[github event pull_request title], %w[secrets x]],
                 WorkflowYaml.context_paths("format('{0} {1}', github.event.pull_request['title'], SECRETS.X)")
    assert_equal [%w[github event], ["github", nil], %w[env]],
                 WorkflowYaml.context_paths("toJSON(github . event) || github[env].sha")
    assert_equal [%w[github event pull_request labels 0 name]],
                 WorkflowYaml.context_paths("github.event.pull_request.labels[0].name == 'it''s github.head_ref'")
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
