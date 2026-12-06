#!/usr/bin/env ruby
# frozen_string_literal: true

# Formats clean, localized TestFlight "What to Test" release notes for both
# Simplified Chinese (`zh-Hans`) and English (`en-US`).
#
# App Store Connect rules enforced here:
#   1. TestFlight renders plain text with `\n` and `•` bullets, NOT Markdown.
#   2. App Store Connect rejects 4-byte non-BMP emoji (U+10000..U+10FFFF) in `whatsNew`
#      with HTTP 409 ENTITY_ERROR.ATTRIBUTE.INVALID.INVALID_TEXT; all non-BMP codepoints
#      are stripped automatically.
#   3. Always stamps the authoritative Marketing Version, Build Number, and short SHA.
#   4. Truncates safely by Unicode character count (<= 3800 chars, under ASC's 4000 limit).

require "open3"

MAX_CHARS = 3800

CATEGORY_HEADINGS = {
  "zh-Hans" => [
    [:feat, "【新增功能】"],
    [:perf, "【性能优化】"],
    [:fix, "【问题修复】"],
    [:other, "【测试与工程】"],
  ],
  "en-US" => [
    [:feat, "[New Features]"],
    [:perf, "[Performance]"],
    [:fix, "[Bug Fixes]"],
    [:other, "[Tests & Engineering]"],
  ],
}.freeze

def strip_non_bmp_characters(text)
  text.gsub(/[\u{10000}-\u{10FFFF}]/, "").gsub(/[ \t]{2,}/, " ")
end

def strip_inline_markdown(text)
  s = strip_non_bmp_characters(text.dup)
  s.gsub!(/\[([^\]]+)\]\([^)]+\)/, '\1')
  s.gsub!(/\*\*([^*]+)\*\*/, '\1')
  s.gsub!(/__([^_]+)__/, '\1')
  s.gsub!(/`([^`]+)`/, '\1')
  s.gsub!(/~~([^~]+)~~/, '\1')
  s.strip
end

def sanitize_markdown_to_testflight(raw, locale: "zh-Hans")
  text = raw.to_s.gsub("\r\n", "\n").gsub("\r", "\n").strip
  return "" if text.empty?

  lines = text.split("\n").map do |line|
    stripped = line.rstrip
    next "" if stripped.empty?
    next nil if stripped.match?(/\A(?:-{3,}|\*{3,}|_{3,})\z/)
    next nil if stripped.include?("Generated with [Claude Code]")

    if (m = stripped.match(/\A\#{1,6}\s+(.+)\z/))
      title = strip_inline_markdown(m[1])
      next title.empty? ? nil : (locale == "en-US" ? "[#{title}]" : "【#{title}】")
    end

    if (m = stripped.match(/\A\s*(?:[-*+]|\d+\.)\s+(?:\[[ xX]\]\s+)?(.+)\z/))
      item = strip_inline_markdown(m[1])
      next item.empty? ? nil : "• #{item}"
    end

    strip_inline_markdown(stripped)
  end.compact

  collapsed = []
  lines.each do |line|
    next if line.empty? && collapsed.last == ""
    collapsed << line
  end
  collapsed.shift while collapsed.first == ""
  collapsed.pop while collapsed.last == ""
  collapsed.join("\n")
end

def classify_commit(subject)
  clean = subject.to_s.strip
  return nil if clean.empty?
  return nil if clean.start_with?("Merge pull request", "Merge branch ")

  category = :other
  if (m = clean.match(/\A([a-zA-Z]+)(?:\([^)]+\))?!?:\s*(.+)\z/))
    type = m[1].downcase
    clean = m[2].strip
    return nil if %w[test tests ci chore docs style build].include?(type)
    category = case type
               when "feat" then :feat
               when "perf" then :perf
               when "fix" then :fix
               else :other
               end
  end

  clean = clean.sub(/\s*\(#\d+\)\z/, "").strip
  clean = strip_inline_markdown(clean)
  return nil if clean.empty?

  clean = clean[0].upcase + clean[1..] if clean.match?(/\A[a-z]/)
  [category, clean]
end

def git_commits_since(base_sha, max_count: 8)
  range = if base_sha && !base_sha.empty? && system("git", "cat-file", "-e", "#{base_sha}^{commit}", out: File::NULL, err: File::NULL)
            "#{base_sha}..HEAD"
          else
            nil
          end

  cmd = ["git", "log", "--no-merges", "-n", max_count.to_s, "--pretty=%s"]
  cmd << range if range
  stdout, status = Open3.capture2(*cmd)
  subjects = status.success? ? stdout.lines.map(&:strip).reject(&:empty?) : []

  if subjects.empty?
    fallback_out, fallback_status = Open3.capture2("git", "log", "--no-merges", "-n", "5", "--pretty=%s")
    subjects = fallback_status.success? ? fallback_out.lines.map(&:strip).reject(&:empty?) : []
  end
  subjects
end

def format_grouped_commits(subjects, locale: "zh-Hans")
  headings = CATEGORY_HEADINGS.fetch(locale, CATEGORY_HEADINGS["en-US"])
  buckets = Hash.new { |h, k| h[k] = [] }
  seen = {}

  subjects.each do |subject|
    classified = classify_commit(subject)
    next unless classified
    cat, text = classified
    key = text.downcase
    next if seen[key]
    seen[key] = true
    buckets[cat] << text
  end

  sections = []
  headings.each do |cat, heading|
    items = buckets[cat]
    next if items.empty?
    bullet_lines = items.map { |item| "• #{item}" }.join("\n")
    sections << "#{heading}\n#{bullet_lines}"
  end

  sections.join("\n\n")
end

def build_header(version:, build_number:, short_sha:, locale: "zh-Hans")
  parts = []
  parts << "Build #{build_number}" if build_number && !build_number.empty?
  parts << short_sha if short_sha && !short_sha.empty?
  if locale == "zh-Hans"
    suffix = parts.empty? ? "" : "（#{parts.join(' · ')}）"
    "HappyClaw #{version}#{suffix}"
  else
    suffix = parts.empty? ? "" : " (#{parts.join(' · ')})"
    "HappyClaw #{version}#{suffix}"
  end
end

def truncate_utf8_chars(text, max_chars: MAX_CHARS)
  return text if text.length <= max_chars
  "#{text[0, max_chars - 1].rstrip}…"
end

def load_curated_release_notes(locale)
  curated_path = File.join(__dir__, "RELEASE_NOTES.#{locale}.md")
  return "" unless File.exist?(curated_path)
  File.read(curated_path, encoding: "UTF-8").strip
end

def generate_notes(version:, build_number:, short_sha:, locale: "zh-Hans", custom_notes: "", base_sha: nil, commits: nil, use_curated: false)
  normalized_locale = CATEGORY_HEADINGS.key?(locale) ? locale : "en-US"
  header = build_header(version: version, build_number: build_number, short_sha: short_sha, locale: normalized_locale)
  cleaned_custom = sanitize_markdown_to_testflight(custom_notes, locale: normalized_locale)
  curated = use_curated ? sanitize_markdown_to_testflight(load_curated_release_notes(normalized_locale), locale: normalized_locale) : ""

  body = if !cleaned_custom.empty?
           stripped_dup = cleaned_custom.sub(/\AHappyClaw(?:\s+iOS)?[^\n]*\n*/i, "").strip
           stripped_dup.empty? ? cleaned_custom : stripped_dup
         elsif !curated.empty?
           curated
         else
           subjects = commits || git_commits_since(base_sha)
           grouped = format_grouped_commits(subjects, locale: normalized_locale)
           if !grouped.empty?
             grouped
           else
             sanitize_markdown_to_testflight(load_curated_release_notes(normalized_locale), locale: normalized_locale)
           end
         end

  result = body.empty? ? header : "#{header}\n\n#{body}"
  truncate_utf8_chars(strip_non_bmp_characters(result))
end

def run_self_test
  sample_commits = [
    "feat(apple): restructure happyclaw-apple monorepo & add macOS target",
    "perf(ios): single-RTT bundled sessions and in-flight GET coalescing",
    "fix(chat): resolve empty-session send failure (#9)",
    "test(ios): expand unit tests to 81 cases",
  ]

  zh = generate_notes(version: "0.4.0", build_number: "32", short_sha: "282a5b0", locale: "zh-Hans", commits: sample_commits)
  raise "zh header mismatch" unless zh.start_with?("HappyClaw 0.4.0（Build 32 · 282a5b0）\n\n")
  raise "zh feat heading missing" unless zh.include?("【新增功能】\n• Restructure happyclaw-apple monorepo")
  raise "zh leaked test commit" if zh.include?("Expand unit tests")
  raise "zh non-BMP leaked" if zh.match?(/[\u{10000}-\u{10FFFF}]/)

  en = generate_notes(version: "0.4.0", build_number: "32", short_sha: "282a5b0", locale: "en-US", commits: sample_commits)
  raise "en header mismatch" unless en.start_with?("HappyClaw 0.4.0 (Build 32 · 282a5b0)\n\n")
  raise "en feat heading missing" unless en.include?("[New Features]\n• Restructure happyclaw-apple monorepo")
  raise "en perf heading missing" unless en.include?("[Performance]\n• Single-RTT bundled sessions")
  raise "en fix heading missing" unless en.include?("[Bug Fixes]\n• Resolve empty-session send failure")
  raise "en leaked test commit" if en.include?("Expand unit tests")
  raise "en non-BMP leaked" if en.match?(/[\u{10000}-\u{10FFFF}]/)

  curated_zh = generate_notes(version: "0.4.0", build_number: "38", short_sha: "abc1234", locale: "zh-Hans", use_curated: true)
  raise "curated zh missing Chinese heading" unless curated_zh.include?("【新增功能】")
  raise "curated zh leaked raw test commit" if curated_zh.include?("Update palette count")

  curated_en = generate_notes(version: "0.4.0", build_number: "38", short_sha: "abc1234", locale: "en-US", use_curated: true)
  raise "curated en missing English heading" unless curated_en.include?("[New Features]")

  # Verify default mode uses dynamic commits (never stuck on stale curated static file)
  dynamic_zh = generate_notes(version: "0.4.0", build_number: "62", short_sha: "def5678", locale: "zh-Hans", commits: ["fix(chat): stop running tool row jitter"])
  raise "dynamic zh should show fresh commit" unless dynamic_zh.include?("Stop running tool row jitter")
  raise "dynamic zh should not repeat static curated text" if dynamic_zh.include?("支持工作区与会话左滑置顶")

  # Verify empty commit list gracefully falls back to curated notes rather than emitting an empty body
  fallback_zh = generate_notes(version: "0.4.0", build_number: "63", short_sha: "eee9999", locale: "zh-Hans", commits: [])
  raise "empty commit list should fall back to curated notes" unless fallback_zh.include?("【新增功能】")

  md = generate_notes(
    version: "0.4.0",
    build_number: "32",
    short_sha: "282a5b0",
    locale: "zh-Hans",
    custom_notes: "## 🚀 更新亮点\n- **置顶功能**：支持工作区与会话左滑置顶\n- 🐛 修复 `POST /api/messages` 发送问题\n"
  )
  raise "Markdown leaked" if md.include?("**") || md.include?("`")
  raise "Emoji leaked" if md.match?(/[\u{10000}-\u{10FFFF}]/)
  raise "Bullet missing" unless md.include?("【更新亮点】\n• 置顶功能：支持工作区与会话左滑置顶")

  long_cn = generate_notes(version: "0.4.0", build_number: "32", short_sha: "282a5b0", locale: "zh-Hans", custom_notes: "中" * 4500)
  raise "Length exceeded" if long_cn.length > MAX_CHARS
  raise "Invalid UTF-8" unless long_cn.valid_encoding?

  puts "ci/generate_release_notes.rb self-test passed (6/6: curated zh/en + commit filter + markdown + UTF-8)"
end

if __FILE__ == $PROGRAM_NAME
  if ARGV.include?("--self-test")
    run_self_test
    exit 0
  end

  locale_idx = ARGV.index("--locale")
  locale = locale_idx && ARGV[locale_idx + 1] ? ARGV[locale_idx + 1] : ENV.fetch("RELEASE_NOTES_LOCALE", "zh-Hans")

  version = ENV.fetch("MARKETING_VERSION", "0.4.0").strip
  build_number = ENV.fetch("BUILD_NUMBER", "").strip
  full_sha = ENV.fetch("GITHUB_SHA", "").strip
  short_sha = full_sha.empty? ? `git rev-parse --short=7 HEAD 2>/dev/null`.strip : full_sha[0, 7]
  custom_notes = ENV.fetch("CUSTOM_RELEASE_NOTES", "")
  base_sha = ENV.fetch("PREV_RELEASE_SHA", "").strip
  use_curated = ENV["USE_CURATED_NOTES"] == "1"

  notes = generate_notes(
    version: version,
    build_number: build_number,
    short_sha: short_sha,
    locale: locale,
    custom_notes: custom_notes,
    base_sha: base_sha.empty? ? nil : base_sha,
    use_curated: use_curated
  )

  if (out_file = ENV["OUTPUT_FILE"]) && !out_file.empty?
    File.write(out_file, notes)
  end

  puts notes
end
