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
  # One step of a property path after a context name: .name, .*, ['name'], [0], [*], or [ followed by an
  # expression, whose property nothing fixes.
  PROPERTY = /\A\s*\.\s*([\w-]+|\*)/.freeze
  QUOTED_INDEX = /\A\s*\[\s*'((?:[^']|'')*)'\s*\]/.freeze
  FIXED_INDEX = /\A\s*\[\s*(\d+|\*)\s*\]/.freeze
  OPEN_INDEX = /\A\s*\[/.freeze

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

  # The ${{ }} expressions in text, without their wrappers, found the way the runner's template reader finds
  # them: from ${{, a single quote opens or closes a string literal, and the expression ends at the first }}
  # outside one. An expression that never closes runs to the end of the text.
  def expressions(text)
    text = text.to_s
    found = []
    start = text.index("${{")
    until start.nil?
      finish = expression_end(text, start + 3)
      found << text[(start + 3)...(finish || text.length)]
      start = finish && text.index("${{", finish + 2)
    end
    found
  end

  def expression_end(text, from)
    in_string = false
    (from...(text.length - 1)).each do |index|
      if text[index] == "'"
        in_string = !in_string
      elsif !in_string && text[index, 2] == "}}"
        return index
      end
    end
    nil
  end

  # Every context read in an expression (no ${{ }} wrapper), as its lower-cased property path:
  # toJSON(github.event.pull_request['title']) gives ["github", "event", "pull_request", "title"]. A step
  # indexed by an expression is nil, since nothing fixes which property it reads; the index expression is
  # read in turn. Function names and string literals are not reads.
  def context_paths(expr)
    text = expr.to_s
    paths = []
    index = 0
    while index < text.length
      if text[index] == "'"
        index = string_end(text, index)
      elsif text[index].match?(/[A-Za-z_]/) && (index.zero? || !text[index - 1].match?(/[\w.-]/))
        name = text[index..-1][/\A[A-Za-z_][\w-]*/]
        index += name.length
        next if text[index..-1].match?(/\A\s*\(/)

        path, index = property_path(text, index, [name.downcase])
        paths << path
      else
        index += 1
      end
    end
    paths
  end

  # The index just past the string literal that opens at text[from]; '' inside one is a quote.
  def string_end(text, from)
    index = from + 1
    loop do
      close = text.index("'", index)
      return text.length if close.nil?
      return close + 1 unless text[close + 1] == "'"

      index = close + 2
    end
  end

  def property_path(text, index, path)
    loop do
      rest = text[index..-1]
      if (match = rest.match(PROPERTY) || rest.match(FIXED_INDEX))
        path << match[1].downcase
      elsif (match = rest.match(QUOTED_INDEX))
        path << match[1].gsub("''", "'").downcase
      elsif (match = rest.match(OPEN_INDEX))
        return [path << nil, index + match.end(0)]
      else
        return [path, index]
      end
      index += match.end(0)
    end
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
