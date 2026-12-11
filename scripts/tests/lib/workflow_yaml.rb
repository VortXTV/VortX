# frozen_string_literal: true

require "yaml"

# GitHub Actions workflow files as plain Ruby data, for contract tests.
#
# Only the standard library: YAML.safe_load builds no Ruby objects beyond hashes, arrays, strings,
# numbers, booleans and nil. YAML 1.1 reads the bare key `on` as the boolean true, so load maps that
# key back to "on"; every other key is kept as written.
module WorkflowYaml
  # A read of the secrets context that names no fixed secret (secrets[...], toJSON(secrets)), and a reusable
  # workflow call with `secrets: inherit`. Neither says which secret it reads, so no environment holds them.
  UNNAMED_SECRETS = "secrets (no fixed name)"
  INHERITED_SECRETS = "secrets: inherit"
  NAMED_SECRET = /(?<![\w.-])secrets\.([A-Za-z_][A-Za-z0-9_]*)/i.freeze
  ANY_SECRETS = /(?<![\w.-])secrets(?![\w-])/i.freeze
  EXPRESSION = /\$\{\{(.*?)\}\}/m.freeze

  module_function

  def load(path)
    parse(File.read(path), path)
  end

  # A workflow from YAML text; label names it in errors.
  def parse(text, label = "workflow")
    data = YAML.safe_load(text, aliases: true)
    raise ArgumentError, "#{label}: a workflow must be a mapping" unless data.is_a?(Hash)
    raise ArgumentError, "#{label}: both on and a key read as true" if data.key?(true) && data.key?("on")

    data.each_with_object({}) { |(key, value), copy| copy[key == true ? "on" : key] = value }
  end

  # Every workflow in dir, by file name.
  def all(dir = ".github/workflows")
    Dir.glob(File.join(dir, "*.{yml,yaml}")).sort.each_with_object({}) do |path, workflows|
      workflows[File.basename(path)] = load(path)
    end
  end

  # The ${{ }} expressions in text, without their wrappers.
  def expressions(text)
    text.to_s.scan(EXPRESSION).flatten
  end

  # Secret names read anywhere in node (a workflow, a job or any part of one), upper-cased and sorted,
  # with GITHUB_TOKEN left out: every job gets that token, and its scope is the permissions block. A named
  # read counts wherever its text appears; an unnamed read counts inside an expression, which an `if`
  # value is even without its ${{ }} wrapper.
  def secret_names(node, key = nil)
    names = case node
            when Hash
              node.flat_map do |child_key, value|
                inherited = child_key == "secrets" && value.is_a?(String) && value.strip == "inherit"
                (inherited ? [INHERITED_SECRETS] : []) + secret_names(value, child_key)
              end
            when Array then node.flat_map { |value| secret_names(value, key) }
            when String then string_secret_names(node, key == "if")
            else []
            end
    (names - ["GITHUB_TOKEN"]).uniq.sort
  end

  # The secrets each job reads, by job id, as secret_names lists them; jobs that read none are left out.
  def jobs_with_secret(spec)
    jobs = spec["jobs"]
    return {} unless jobs.is_a?(Hash)

    jobs.each_with_object({}) do |(id, job), found|
      names = secret_names(job)
      found[id] = names unless names.empty?
    end
  end

  def string_secret_names(text, bare_expression)
    names = text.scan(NAMED_SECRET).flatten.map(&:upcase)
    exprs = bare_expression && !text.include?("${{") ? [text] : expressions(text)
    unnamed = exprs.any? { |expr| expr.gsub(NAMED_SECRET, "").match?(ANY_SECRETS) }
    unnamed ? names + [UNNAMED_SECRETS] : names
  end
end
