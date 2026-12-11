# frozen_string_literal: true

require "yaml"

# GitHub Actions workflow files as plain Ruby data, for contract tests.
#
# Only the standard library: YAML.safe_load builds no Ruby objects beyond hashes, arrays, strings,
# numbers, booleans and nil. YAML 1.1 reads the bare key `on` as the boolean true, so load maps that
# key back to "on"; every other key is kept as written.
module WorkflowYaml
  module_function

  def load(path)
    data = YAML.safe_load(File.read(path), aliases: true)
    raise ArgumentError, "#{path}: a workflow must be a mapping" unless data.is_a?(Hash)
    raise ArgumentError, "#{path}: both on and a key read as true" if data.key?(true) && data.key?("on")

    data.each_with_object({}) { |(key, value), copy| copy[key == true ? "on" : key] = value }
  end

  # Every workflow in dir, by file name.
  def all(dir = ".github/workflows")
    Dir.glob(File.join(dir, "*.{yml,yaml}")).sort.each_with_object({}) do |path, workflows|
      workflows[File.basename(path)] = load(path)
    end
  end
end
