#!/usr/bin/env ruby
# frozen_string_literal: true

# Formats clean, TestFlight-friendly "What to Test" release notes.
#
# TestFlight renders plain text with line breaks (`\n`) and bullet points (`•`),
# but does NOT parse Markdown (`**`, `###`, backticks, links). This script:
#   1. Always stamps a consistent header matching the actual Marketing Version,
#      selected Build Number, and short commit SHA.
#   2. Sanitizes Markdown into crisp plain-text sections when custom notes or
#      GitHub Release notes are provided.
#   3. Automatically groups commits since the previous TestFlight release into
#      readable categories (`✨ 新增功能`, `⚡ 性能优化`, `🐛 问题修复`, `🧪 测试与工程`)
#      when no custom notes are provided.
#   4. Truncates safely by Unicode character count (never splitting multi-byte
#      UTF-8 characters) within App Store Connect's 4000-character limit.

require "open3"

MAX_CHARS = 3800

CATEGORY_ORDER = [
  [:feat, "【新增功能】"],
  [:perf, "【性能优化】"],
  [:fix, "【问题修复】"],
  [:other, "【测试与工程】"],
].freeze

# App Store Connect rejects 4-byte non-BMP emoji (U+10000..U+10FFFF) in TestFlight `whatsNew`
# with HTTP 409 ENTITY_ERROR.ATTRIBUTE.INVALID.INVALID_TEXT. Strip them safely while keeping
# all CJK, punctuation, bullets (`•`), and BMP symbols intact.
def strip_non_bmp_characters(text)
  text.gsub(/[\u{10000}-\u{10FFFF}]/, "").gsub(/[ \t]{2,}/, " ")
end

def sanitize_markdown_to_testflight(raw)
  text = raw.to_s.gsub("\r\n", "\n").gsub("\r", "\n").strip
  return "" if text.empty?

  lines = text.split("\n").map do |line|
    stripped = line.rstrip
    next "" if stripped.empty?
    # Drop GitHub auto-attribution / horizontal rules
    next nil if stripped.match?(/\A(?:-{3,}|\*{3,}|_{3,})\z/)
    next nil if stripped.include?("Generated with [Claude Code]")

    # Convert Markdown headings to plain section titles
    if (m = stripped.match(/\A\#{1,6}\s+(.+)\z/))
      title = strip_inline_markdown(m[1]).strip
      next title.empty? ? nil : "【#{title}】"
    end

    # Convert Markdown bullets / task list items to native `•`
    if (m = stripped.match(/\A\s*(?:[-*+]|\d+\.)\s+(?:\[[ xX]\]\s+)?(.+)\z/))
      item = strip_inline_markdown(m[1]).strip
      next item.empty? ? nil : "• #{item}"
    end

    strip_inline_markdown(stripped)
  end.compact

  # Collapse 3+ consecutive blank lines into a single blank line
  collapsed = []
  lines.each do |line|
    if line.empty? && collapsed.last == ""
      next
    end
    collapsed << line
  end
  collapsed.shift while collapsed.first == ""
  collapsed.pop while collapsed.last == ""
  collapsed.join("\n")
end

def strip_inline_markdown(text)
  s = strip_non_bmp_characters(text.dup)
  # [label](url) -> label
  s.gsub!(/\[([^\]]+)\]\([^)]+\)/, '\1')
  # **bold** / __bold__ / `code` / ~~strike~~
  s.gsub!(/\*\*([^*]+)\*\*/, '\1')
  s.gsub!(/__([^_]+)__/, '\1')
  s.gsub!(/`([^`]+)`/, '\1')
  s.gsub!(/~~([^~]+)~~/, '\1')
  s.strip
end

def classify_commit(subject)
  clean = subject.to_s.strip
  return nil if clean.empty?
  return nil if clean.start_with?("Merge pull request", "Merge branch ")

  category = :other
  if (m = clean.match(/\A([a-zA-Z]+)(?:\([^)]+\))?!?:\s*(.+)\z/))
    type = m[1].downcase
    clean = m[2].strip
    category = case type
               when "feat" then :feat
               when "perf" then :perf
               when "fix" then :fix
               else :other
               end
  end

  # Remove trailing PR number noise if redundant, keep readable summary
  clean = clean.sub(/\s*\(#\d+\)\z/, "").strip
  clean = strip_inline_markdown(clean)
  return nil if clean.empty?

  # Capitalize first ASCII letter for neat English summaries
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

def format_grouped_commits(subjects)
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
  CATEGORY_ORDER.each do |cat, heading|
    items = buckets[cat]
    next if items.empty?
    bullet_lines = items.map { |item| "• #{item}" }.join("\n")
    sections << "#{heading}\n#{bullet_lines}"
  end

  sections.join("\n\n")
end

def build_header(version:, build_number:, short_sha:)
  parts = []
  parts << "Build #{build_number}" if build_number && !build_number.empty?
  parts << short_sha if short_sha && !short_sha.empty?
  suffix = parts.empty? ? "" : " (#{parts.join(' · ')})"
  "HappyClaw iOS #{version}#{suffix}"
end

def truncate_utf8_chars(text, max_chars: MAX_CHARS)
  return text if text.length <= max_chars
  "#{text[0, max_chars - 1].rstrip}…"
end

def generate_notes(version:, build_number:, short_sha:, custom_notes: "", base_sha: nil, commits: nil)
  header = build_header(version: version, build_number: build_number, short_sha: short_sha)
  cleaned_custom = sanitize_markdown_to_testflight(custom_notes)

  body = if !cleaned_custom.empty?
           # If caller already started with a matching HappyClaw iOS header, replace it
           # with the authoritative header so Build numbers never drift.
           stripped_dup = cleaned_custom.sub(/\AHappyClaw iOS[^\n]*\n*/i, "").strip
           stripped_dup.empty? ? cleaned_custom : stripped_dup
         else
           subjects = commits || git_commits_since(base_sha)
           format_grouped_commits(subjects)
         end

  result = body.empty? ? header : "#{header}\n\n#{body}"
  truncate_utf8_chars(strip_non_bmp_characters(result))
end

def run_self_test
  # 1. Auto-grouped commits (must contain zero non-BMP emoji so ASC never returns 409 INVALID_TEXT)
  out = generate_notes(
    version: "0.4.0",
    build_number: "30",
    short_sha: "457865e",
    commits: [
      "feat(ios): Liquid Glass model picker & workspace pinning (#8)",
      "perf(ios): single-RTT bundled sessions on startup",
      "fix(chat): resolve empty-session send failure",
      "test(ios): expand unit tests to 74 cases (#9)",
    ]
  )
  raise "Header missing" unless out.start_with?("HappyClaw iOS 0.4.0 (Build 30 · 457865e)\n\n")
  raise "Missing feat section" unless out.include?("【新增功能】\n• Liquid Glass model picker & workspace pinning")
  raise "Missing perf section" unless out.include?("【性能优化】\n• Single-RTT bundled sessions on startup")
  raise "Missing fix section" unless out.include?("【问题修复】\n• Resolve empty-session send failure")
  raise "Missing test section" unless out.include?("【测试与工程】\n• Expand unit tests to 74 cases")
  raise "Non-BMP emoji leaked" if out.match?(/[\u{10000}-\u{10FFFF}]/)

  # 2. Custom Markdown sanitization + emoji stripping + Build header normalization
  md = generate_notes(
    version: "0.4.0",
    build_number: "30",
    short_sha: "457865e",
    custom_notes: "## 🚀 更新亮点\n- **置顶功能**：支持工作区与会话左滑置顶\n- 🐛 修复 `POST /api/messages` 发送问题\n"
  )
  raise "Markdown ** leaked" if md.include?("**") || md.include?("`")
  raise "Non-BMP emoji leaked in custom notes" if md.match?(/[\u{10000}-\u{10FFFF}]/)
  raise "Bullet missing" unless md.include?("【更新亮点】\n• 置顶功能：支持工作区与会话左滑置顶")

  # 3. UTF-8 safe truncation
  long_cn = generate_notes(
    version: "0.4.0",
    build_number: "30",
    short_sha: "457865e",
    custom_notes: "中" * 4500
  )
  raise "Length exceeded" if long_cn.length > MAX_CHARS
  raise "Invalid UTF-8" unless long_cn.valid_encoding?

  puts "ci/generate_release_notes.rb self-test passed (3/3)"
end

if __FILE__ == $PROGRAM_NAME
  if ARGV.include?("--self-test")
    run_self_test
    exit 0
  end

  version = ENV.fetch("MARKETING_VERSION", "0.3.0").strip
  build_number = ENV.fetch("BUILD_NUMBER", "").strip
  full_sha = ENV.fetch("GITHUB_SHA", "").strip
  short_sha = full_sha.empty? ? `git rev-parse --short=7 HEAD 2>/dev/null`.strip : full_sha[0, 7]
  custom_notes = ENV.fetch("CUSTOM_RELEASE_NOTES", "")
  base_sha = ENV.fetch("PREV_RELEASE_SHA", "").strip

  notes = generate_notes(
    version: version,
    build_number: build_number,
    short_sha: short_sha,
    custom_notes: custom_notes,
    base_sha: base_sha.empty? ? nil : base_sha
  )

  if (out_file = ENV["OUTPUT_FILE"]) && !out_file.empty?
    File.write(out_file, notes)
  end

  puts notes
end
