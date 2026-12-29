#!/usr/bin/env ruby
# frozen_string_literal: true

# 校验 docs/dev/regression-cases.md：表里「测试方式」一列用反引号写出的每个测试函数或守卫脚本都必须真实存在。
# 测试被改名或删除而目录没跟上时，这里直接失败，避免回归目录悄悄变成空头支票。
#
# 标识符的三种写法：
#   `ci/check_engineering_guards.sh`              含 / 的按仓库根目录下的文件路径检查
#   `ChatScrollRecoveryTests.anchorRestoreCheck`  Suite.函数：测试目录里的 Suite.swift 要有 func 函数(
#   `duplicateKeysNeverTrap`                裸名：测试目录里任一 .swift 的 func，或 Packages/、Apps/、ci/ 下任一 .rb 的 def
#
# Swift 只看测试目录（路径里有 Tests/ 或 UITests/ 一级目录）：测试被删后，生产代码里的同名 func
# 不能让检查误判为「还在」。
#
# 用法：
#   ruby ci/check_regression_cases.rb [目录文件路径]
#   ruby ci/check_regression_cases.rb --self-test

require "tmpdir"
require "fileutils"

Encoding.default_external = Encoding::UTF_8

module RegressionCases
  HEADER = /^\|\s*#\s*\|\s*坑\s*\|\s*正确行为\s*\|\s*测试方式\s*\|\s*$/
  SEARCH_DIRS = %w[Packages Apps ci].freeze
  DEFAULT_CATALOG = "docs/dev/regression-cases.md"

  module_function

  # 返回 [rows, errors]；row = { number:, identifiers: [...] }
  def parse(text)
    lines = text.lines.map(&:chomp)
    start = lines.index { |l| l.match?(HEADER) }
    return [[], ["找不到表头「| # | 坑 | 正确行为 | 测试方式 |」"]] unless start

    rows = []
    errors = []
    lines[(start + 2)..].to_a.each do |line|
      break unless line.lstrip.start_with?("|")

      cells = line.strip.sub(/\A\|/, "").sub(/\|\z/, "").split("|", -1).map(&:strip)
      if cells.size != 4
        errors << "表格行列数不是 4：#{line}"
        next
      end
      number = cells[0]
      unless number.match?(/\A\d+\z/)
        errors << "编号不是数字：#{line}"
        next
      end
      identifiers = cells[3].scan(/`([^`]+)`/).flatten.map(&:strip).reject(&:empty?)
      errors << "##{number} 的测试方式里没有反引号标识符" if identifiers.empty?
      rows << { number: number.to_i, identifiers: identifiers }
    end

    errors << "表格没有任何用例" if rows.empty?
    rows.group_by { |r| r[:number] }.each do |n, group|
      errors << "编号 ##{n} 重复" if group.size > 1
    end
    [rows, errors]
  end

  TEST_DIR = %r{/(UI)?Tests/}

  # 测试目录里的 .swift，以及全部 .rb（守卫脚本和它们的自测）。
  def source_files(root)
    SEARCH_DIRS.flat_map do |dir|
      Dir.glob(File.join(root, dir, "**", "*.{swift,rb}"))
    end.reject { |f| f.include?("/.build/") }
      .select { |f| f.end_with?(".rb") || f.delete_prefix(root).match?(TEST_DIR) }
      .sort
  end

  def declares?(content, name)
    escaped = Regexp.escape(name)
    content.match?(/\bfunc\s+#{escaped}\s*[(<]/) || content.match?(/^\s*def\s+(self\.)?#{escaped}\b/)
  end

  # 返回缺失的标识符列表
  def missing_identifiers(rows, root)
    contents = nil
    load_contents = lambda do
      contents ||= source_files(root).map { |f| [f, File.read(f, encoding: "UTF-8")] }
    end

    missing = []
    rows.each do |row|
      row[:identifiers].each do |id|
        found =
          if id.include?("/")
            File.exist?(File.join(root, id))
          elsif id.match?(/\A[A-Za-z_]\w*\.[A-Za-z_]\w*\z/)
            suite, func = id.split(".", 2)
            load_contents.call.any? { |f, c| File.basename(f, ".swift") == suite && declares?(c, func) }
          elsif id.match?(/\A[A-Za-z_]\w*\z/)
            load_contents.call.any? { |_, c| declares?(c, id) }
          else
            false
          end
        missing << "##{row[:number]} `#{id}`" unless found
      end
    end
    missing
  end

  def check(catalog_path, root)
    unless File.exist?(catalog_path)
      return ["找不到回归用例目录：#{catalog_path}"]
    end

    rows, errors = parse(File.read(catalog_path, encoding: "UTF-8"))
    errors + missing_identifiers(rows, root).map { |m| "找不到：#{m}" }
  end

  def self_test
    Dir.mktmpdir("regression-cases-selftest") do |root|
      FileUtils.mkdir_p(File.join(root, "Packages/Kit/Tests"))
      FileUtils.mkdir_p(File.join(root, "ci"))
      File.write(File.join(root, "Packages/Kit/Tests/ScrollTests.swift"), <<~SWIFT)
        @Test("锚点恢复")
        func anchorRestoreCheck() {}
        @Test func genericCase<T>() {}
      SWIFT
      File.write(File.join(root, "ci/helper.rb"), "def test_guard_wired\nend\n")
      FileUtils.mkdir_p(File.join(root, "Packages/Kit/Sources/Kit"))
      File.write(File.join(root, "Packages/Kit/Sources/Kit/Logic.swift"), "func productionOnly() {}\n")
      File.write(File.join(root, "ci/guard.sh"), "#!/bin/sh\n")

      header = "| # | 坑 | 正确行为 | 测试方式 |\n|---|---|---|---|\n"
      good = header + <<~MD
        | 1 | 坑一 | 行为一 | `anchorRestoreCheck`、`ci/guard.sh` |
        | 2 | 坑二 | 行为二 | `ScrollTests.genericCase`、`test_guard_wired` |
      MD
      cases = {
        "全部存在" => [good, 0],
        "测试函数缺失" => [header + "| 1 | 坑 | 行为 | `anchorRestoreCheck`、`renamedAwayTest` |\n", 1],
        "脚本缺失" => [header + "| 1 | 坑 | 行为 | `ci/missing_guard.sh` |\n", 1],
        "Suite 不对" => [header + "| 1 | 坑 | 行为 | `OtherTests.anchorRestoreCheck` |\n", 1],
        "编号重复" => [good + "| 2 | 坑 | 行为 | `anchorRestoreCheck` |\n", 1],
        "没有标识符" => [header + "| 1 | 坑 | 行为 | 手动验证 |\n", 1],
        "没有表头" => ["# 空目录\n", 1],
        "只在生产代码里有同名 func" => [header + "| 1 | 坑 | 行为 | `productionOnly` |\n", 1],
      }

      failures = []
      cases.each do |name, (markdown, expected_errors)|
        path = File.join(root, "catalog.md")
        File.write(path, markdown)
        errors = check(path, root)
        actual = errors.empty? ? 0 : 1
        failures << "#{name}：期望#{expected_errors.zero? ? '通过' : '失败'}，实际 #{errors.inspect}" if actual != expected_errors
      end

      missing = check(File.join(root, "catalog.md").tap { |p| File.write(p, cases["测试函数缺失"][0]) }, root)
      failures << "缺失列表应只点名 renamedAwayTest，实际 #{missing.inspect}" unless missing == ["找不到：#1 `renamedAwayTest`"]

      if failures.empty?
        puts "check_regression_cases self-test: #{cases.size + 1} cases passed"
        true
      else
        warn failures.join("\n")
        false
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == "--self-test"
    exit(RegressionCases.self_test ? 0 : 1)
  end

  root = File.expand_path("..", __dir__)
  catalog = ARGV.first || File.join(root, RegressionCases::DEFAULT_CATALOG)
  errors = RegressionCases.check(catalog, root)
  if errors.empty?
    rows, = RegressionCases.parse(File.read(catalog, encoding: "UTF-8"))
    puts "regression cases OK: #{rows.size} cases, #{rows.sum { |r| r[:identifiers].size }} identifiers"
  else
    warn "回归用例目录校验失败（#{catalog}）："
    errors.each { |e| warn "  - #{e}" }
    warn "测试改名或删除时同步更新 docs/dev/regression-cases.md。"
    exit 1
  end
end
