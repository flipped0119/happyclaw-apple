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

require "json"
require "open3"

MAX_CHARS = 3800

CATEGORY_HEADINGS = {
  "zh-Hans" => [
    [:feat, "【新增功能】"],
    [:style, "【界面与体验】"],
    [:perf, "【性能优化】"],
    [:fix, "【问题修复】"],
    [:other, "【测试与工程】"],
  ],
  "en-US" => [
    [:feat, "[New Features]"],
    [:style, "[UI & Experience]"],
    [:perf, "[Performance]"],
    [:fix, "[Bug Fixes]"],
    [:other, "[Tests & Engineering]"],
  ],
}.freeze

def normalize_utf8(raw)
  s = raw.to_s.dup
  s.force_encoding(Encoding::UTF_8) unless s.encoding == Encoding::UTF_8
  s.valid_encoding? ? s : s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
end

def strip_non_bmp_characters(text)
  normalize_utf8(text).gsub(/[\u{10000}-\u{10FFFF}\u{200D}\u{FE0E}\u{FE0F}\u{0000}]/, "").gsub(/[ \t]{2,}/, " ")
end

def strip_inline_markdown(text)
  s = strip_non_bmp_characters(text)
  s.gsub!(/\[([^\]]+)\]\([^)]+\)/, '\1')
  s.gsub!(/\*\*([^*\n]+)\*\*/, '\1')
  s.gsub!(/__([^_\n]+)__/, '\1')
  s.gsub!(/`([^`\n]+)`/, '\1')
  s.gsub!(/~~([^~\n]+)~~/, '\1')
  s.gsub!(/\*([^*\n]+)\*/, '\1')
  s.gsub!("**", "")
  s.gsub!("__", "")
  s.gsub!("~~", "")
  s.gsub!("`", "")
  s.gsub!(/[ \t]{2,}/, " ")
  s.strip
end

def sanitize_markdown_to_testflight(raw, locale: "zh-Hans")
  text = normalize_utf8(raw).gsub("\r\n", "\n").gsub("\r", "\n").strip
  return "" if text.empty?

  lines = text.split("\n").map do |line|
    stripped = line.rstrip
    next "" if stripped.empty?
    next nil if stripped.match?(/\A\s*```/)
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

    if (m = stripped.match(/\A\s*•\s*(.+)\z/))
      item = strip_inline_markdown(m[1])
      next item.empty? ? nil : "• #{item}"
    end

    cleaned_line = strip_inline_markdown(stripped)
    cleaned_line.empty? ? nil : cleaned_line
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
  return nil if clean.start_with?("Merge pull request", "Merge branch ", "Merge remote-tracking branch ")

  category = :other
  if (m = clean.match(/\A([a-zA-Z]+)(?:\([^)]+\))?!?:\s*(.+)\z/))
    type = m[1].downcase
    clean = m[2].strip
    return nil if %w[test tests ci chore docs build].include?(type)
    category = case type
               when "feat" then :feat
               when "style" then :style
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

MAX_ITEMS = 25
FALLBACK_WINDOW = 10

# Subjects of the mainline commits shipped since base_sha (exclusive). Squash merges carry the
# PR title as their subject; for true merge commits the PR title is the first body line.
def git_commits_since(base_sha)
  known_base = base_sha && !base_sha.empty? &&
               system("git", "merge-base", "--is-ancestor", base_sha, "HEAD", out: File::NULL, err: File::NULL)
  cmd = ["git", "log", "--first-parent", "--format=%s%x1f%b%x1e"]
  if known_base
    cmd << "#{base_sha}..HEAD"
  else
    warn "generate_release_notes: previous release #{base_sha.to_s.empty? ? '(none)' : base_sha} is not an ancestor of HEAD; using the last #{FALLBACK_WINDOW} mainline commits"
    cmd += ["-n", FALLBACK_WINDOW.to_s]
  end
  stdout, status = Open3.capture2(*cmd)
  return [] unless status.success?

  stdout.split("\x1e").map do |record|
    subject, body = record.strip.split("\x1f", 2)
    next nil if subject.nil? || subject.empty?
    if subject.start_with?("Merge pull request")
      title = body.to_s.lines.map(&:strip).find { |l| !l.empty? }
      next nil unless title
      pr = subject[/#\d+/]
      pr ? "#{title} (#{pr})" : title
    else
      subject
    end
  end.compact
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
  remaining = MAX_ITEMS
  dropped = 0
  headings.each do |cat, heading|
    items = buckets[cat]
    next if items.empty?
    if items.length > remaining
      dropped += items.length - remaining
      items = items.first(remaining)
    end
    remaining -= items.length
    next if items.empty?
    bullet_lines = items.map { |item| "• #{item}" }.join("\n")
    sections << "#{heading}\n#{bullet_lines}"
  end

  if dropped.positive?
    sections << (locale == "zh-Hans" ? "……以及另外 #{dropped} 项改动" : "…and #{dropped} more changes")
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

GENERIC_NOTES = {
  "zh-Hans" => "• 稳定性与工程改进",
  "en-US" => "• Stability and engineering improvements",
}.freeze

def generate_notes(version:, build_number:, short_sha:, locale: "zh-Hans", custom_notes: "", base_sha: nil, commits: nil)
  normalized_locale = CATEGORY_HEADINGS.key?(locale) ? locale : "en-US"
  header = build_header(version: version, build_number: build_number, short_sha: short_sha, locale: normalized_locale)
  cleaned_custom = sanitize_markdown_to_testflight(custom_notes, locale: normalized_locale)

  body = if !cleaned_custom.empty?
           stripped_dup = cleaned_custom.sub(/\AHappyClaw(?:\s+iOS)?[^\n]*\n*/i, "").strip
           stripped_dup.empty? ? cleaned_custom : stripped_dup
         else
           subjects = commits || git_commits_since(base_sha)
           grouped = format_grouped_commits(subjects, locale: normalized_locale)
           grouped.empty? ? GENERIC_NOTES.fetch(normalized_locale) : grouped
         end

  result = body.empty? ? header : "#{header}\n\n#{body}"
  truncate_utf8_chars(strip_non_bmp_characters(result))
end

def sanitize_direct_notes(raw, locale: "zh-Hans")
  cleaned = sanitize_markdown_to_testflight(raw, locale: locale)
  return "" if cleaned.empty?
  truncate_utf8_chars(strip_non_bmp_characters(cleaned))
end

def parse_bilingual_json(raw)
  text = normalize_utf8(raw).strip
  return nil unless text.start_with?("{") && text.end_with?("}")

  parsed = JSON.parse(text)
  return nil unless parsed.is_a?(Hash)

  zh = parsed["zh-Hans"]
  en = parsed["en-US"]
  return nil unless zh.is_a?(String) && en.is_a?(String)

  zh = normalize_utf8(zh).strip
  en = normalize_utf8(en).strip
  return nil if zh.empty? || en.empty?

  [zh, en]
rescue JSON::ParserError
  nil
end

# Resolves localized TestFlight notes (`zh-Hans` and `en-US`) while preserving full
# backward compatibility:
#   1. Both `input_notes` and `input_notes_en` provided -> sanitize directly without adding
#      a version/commit header.
#   2. Only `input_notes` provided as a JSON object `{"zh-Hans": "...", "en-US": "..."}` ->
#      unpack and sanitize both directly without adding a version/commit header.
#   3. Otherwise -> fall back to `generate_notes` (plain custom notes, release body, or git log).
def resolve_bilingual_notes(version:, build_number:, short_sha:, input_notes: "", input_notes_en: "", release_body: "", base_sha: nil, commits: nil)
  raw_zh = normalize_utf8(input_notes).strip
  raw_en = normalize_utf8(input_notes_en).strip

  if !raw_zh.empty? && !raw_en.empty?
    zh = sanitize_direct_notes(raw_zh, locale: "zh-Hans")
    en = sanitize_direct_notes(raw_en, locale: "en-US")
    return { "zh-Hans" => zh, "en-US" => en } if !zh.empty? && !en.empty?
  elsif !raw_zh.empty? && raw_en.empty?
    if (pair = parse_bilingual_json(raw_zh))
      zh = sanitize_direct_notes(pair[0], locale: "zh-Hans")
      en = sanitize_direct_notes(pair[1], locale: "en-US")
      return { "zh-Hans" => zh, "en-US" => en } if !zh.empty? && !en.empty?
      raw_zh = ""
    end
  end

  custom_zh = raw_zh.empty? ? release_body.to_s : raw_zh
  zh_notes = generate_notes(
    version: version,
    build_number: build_number,
    short_sha: short_sha,
    locale: "zh-Hans",
    custom_notes: custom_zh,
    base_sha: base_sha,
    commits: commits
  )

  en_notes = if !raw_en.empty?
               sanitized_en = sanitize_direct_notes(raw_en, locale: "en-US")
               if sanitized_en.empty?
                 generate_notes(
                   version: version,
                   build_number: build_number,
                   short_sha: short_sha,
                   locale: "en-US",
                   custom_notes: release_body.to_s,
                   base_sha: base_sha,
                   commits: commits
                 )
               else
                 sanitized_en
               end
             else
               generate_notes(
                 version: version,
                 build_number: build_number,
                 short_sha: short_sha,
                 locale: "en-US",
                 custom_notes: custom_zh,
                 base_sha: base_sha,
                 commits: commits
               )
             end

  { "zh-Hans" => zh_notes, "en-US" => en_notes }
end

def run_git_self_test
  require "tmpdir"
  Dir.mktmpdir("hc-notes-") do |dir|
    git = ->(*args) { system("git", "-C", dir, *args, out: File::NULL, err: File::NULL) || raise("git #{args.first} failed") }
    git.call("init", "-q", "-b", "main")
    git.call("config", "user.email", "selftest@example.invalid")
    git.call("config", "user.name", "selftest")
    git.call("config", "commit.gpgsign", "false")
    commit = ->(msg) { git.call("commit", "-q", "--allow-empty", "-m", msg) }
    commit.call("feat: shipped earlier (#1)")
    base = Open3.capture2("git", "-C", dir, "rev-parse", "HEAD").first.strip
    commit.call("fix(chat): white screen after background (#2)")
    git.call("checkout", "-q", "-b", "topic")
    commit.call("wip inside a merged branch")
    git.call("checkout", "-q", "main")
    git.call("merge", "-q", "--no-ff", "topic", "-m", "Merge pull request #3 from someone/topic\n\nfeat(ios): resume reading position")
    subjects = Dir.chdir(dir) { git_commits_since(base) }
    expected = ["Merge pull request #3 from someone/topic", "fix(chat): white screen after background (#2)"]
    raise "range should exclude the base and branch-internal commits: #{subjects.inspect}" unless subjects.length == 2
    raise "merge commit should use its PR title: #{subjects.inspect}" unless subjects.first == "feat(ios): resume reading position (#3)"
    raise "squash subject missing" unless subjects.last == expected.last
    unknown = Dir.chdir(dir) { git_commits_since("0" * 40) }
    raise "unknown base should fall back to recent mainline commits" unless unknown.length == 3
  end
end

def run_self_test
  sample_commits = [
    "feat(apple): restructure happyclaw-apple monorepo & add macOS target",
    "style(duo): refine floating glass drawer and bottom-right bubble",
    "perf(ios): single-RTT bundled sessions and in-flight GET coalescing",
    "fix(chat): resolve empty-session send failure (#9)",
    "test(ios): expand unit tests to 81 cases",
  ]

  zh = generate_notes(version: "0.4.0", build_number: "32", short_sha: "282a5b0", locale: "zh-Hans", commits: sample_commits)
  raise "zh header mismatch" unless zh.start_with?("HappyClaw 0.4.0（Build 32 · 282a5b0）\n\n")
  raise "zh feat heading missing" unless zh.include?("【新增功能】\n• Restructure happyclaw-apple monorepo")
  raise "zh style heading missing" unless zh.include?("【界面与体验】\n• Refine floating glass drawer and bottom-right bubble")
  raise "zh leaked test commit" if zh.include?("Expand unit tests")
  raise "zh non-BMP leaked" if zh.match?(/[\u{10000}-\u{10FFFF}]/)

  en = generate_notes(version: "0.4.0", build_number: "32", short_sha: "282a5b0", locale: "en-US", commits: sample_commits)
  raise "en header mismatch" unless en.start_with?("HappyClaw 0.4.0 (Build 32 · 282a5b0)\n\n")
  raise "en feat heading missing" unless en.include?("[New Features]\n• Restructure happyclaw-apple monorepo")
  raise "en style heading missing" unless en.include?("[UI & Experience]\n• Refine floating glass drawer and bottom-right bubble")
  raise "en perf heading missing" unless en.include?("[Performance]\n• Single-RTT bundled sessions")
  raise "en fix heading missing" unless en.include?("[Bug Fixes]\n• Resolve empty-session send failure")
  raise "en leaked test commit" if en.include?("Expand unit tests")
  raise "en non-BMP leaked" if en.match?(/[\u{10000}-\u{10FFFF}]/)

  dynamic_zh = generate_notes(version: "0.4.0", build_number: "62", short_sha: "def5678", locale: "zh-Hans", commits: ["fix(chat): stop running tool row jitter"])
  raise "dynamic zh should show fresh commit" unless dynamic_zh.include?("Stop running tool row jitter")

  # Only engineering commits: a neutral line, never stale hand-written notes.
  ci_only = ["ci: shut down simulators (#40)", "test(ui): split sidebar cases (#41)"]
  generic_zh = generate_notes(version: "0.4.0", build_number: "63", short_sha: "eee9999", locale: "zh-Hans", commits: ci_only)
  raise "engineering-only zh should use the generic line" unless generic_zh.end_with?("\n\n• 稳定性与工程改进")
  generic_en = generate_notes(version: "0.4.0", build_number: "63", short_sha: "eee9999", locale: "en-US", commits: [])
  raise "empty en should use the generic line" unless generic_en.end_with?("\n\n• Stability and engineering improvements")

  many = (1..30).map { |i| "fix(chat): fix number #{i}" }
  capped = generate_notes(version: "0.4.0", build_number: "64", short_sha: "abc1234", locale: "zh-Hans", commits: many)
  raise "item cap not applied" unless capped.scan("• ").length == MAX_ITEMS && capped.include?("另外 5 项")

  run_git_self_test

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

  # Dual explicit bilingual inputs: sanitized directly without version/commit header.
  dual = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: "新增\n- 🚀 **消息同步**更流畅\n- 修复 `启动` 闪烁",
    input_notes_en: "New\n- 🎉 **Message sync** is faster\n- Fixed `launch` flicker",
    commits: sample_commits
  )
  raise "dual zh should not prepend header" if dual["zh-Hans"].include?("HappyClaw 0.4.1")
  raise "dual en should not prepend header" if dual["en-US"].include?("HappyClaw 0.4.1")
  raise "dual zh should not leak commits" if dual["zh-Hans"].include?("monorepo")
  raise "dual en should not leak commits" if dual["en-US"].include?("monorepo")
  raise "dual zh emoji/markdown leaked" if dual["zh-Hans"].match?(/[\u{10000}-\u{10FFFF}]/) || dual["zh-Hans"].include?("**") || dual["zh-Hans"].include?("`")
  raise "dual en emoji/markdown leaked" if dual["en-US"].match?(/[\u{10000}-\u{10FFFF}]/) || dual["en-US"].include?("**") || dual["en-US"].include?("`")
  raise "dual zh content mismatch: #{dual['zh-Hans'].inspect}" unless dual["zh-Hans"] == "新增\n• 消息同步更流畅\n• 修复 启动 闪烁"
  raise "dual en content mismatch: #{dual['en-US'].inspect}" unless dual["en-US"] == "New\n• Message sync is faster\n• Fixed launch flicker"

  # Single JSON bilingual input: unpacked and sanitized directly without version/commit header.
  json_payload = JSON.generate({
    "zh-Hans" => "• 优化列表滑动体验\n• 修复通知角标异常 🚀",
    "en-US" => "• Smoother list scrolling\n• Fixed notification badge updates 🎉",
  })
  from_json = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: json_payload,
    commits: sample_commits
  )
  raise "json zh should not prepend header" if from_json["zh-Hans"].include?("HappyClaw 0.4.1")
  raise "json en should not prepend header" if from_json["en-US"].include?("HappyClaw 0.4.1")
  raise "json zh mismatch: #{from_json['zh-Hans'].inspect}" unless from_json["zh-Hans"] == "• 优化列表滑动体验\n• 修复通知角标异常"
  raise "json en mismatch: #{from_json['en-US'].inspect}" unless from_json["en-US"] == "• Smoother list scrolling\n• Fixed notification badge updates"

  # Truncation for direct bilingual inputs (<= 3800 chars, valid UTF-8).
  long_dual = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: "中" * 4200,
    input_notes_en: "A" * 4200
  )
  raise "long dual zh exceeded" if long_dual["zh-Hans"].length > MAX_CHARS || !long_dual["zh-Hans"].valid_encoding?
  raise "long dual en exceeded" if long_dual["en-US"].length > MAX_CHARS || !long_dual["en-US"].valid_encoding?

  # Emoji-only JSON payload should fall back cleanly instead of dumping raw JSON.
  emoji_json = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: JSON.generate({ "zh-Hans" => "🚀🚀", "en-US" => "🎉🎉" }),
    commits: sample_commits
  )
  raise "emoji json leaked raw json" if emoji_json["zh-Hans"].include?("zh-Hans") || emoji_json["en-US"].include?("en-US")
  raise "emoji json should fall back to commit notes" unless emoji_json["zh-Hans"].include?("HappyClaw 0.4.1")

  # Legacy plain-text custom notes and empty inputs preserve original header/commit behavior.
  legacy_plain = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: "Manual release note",
    commits: sample_commits
  )
  raise "legacy plain zh missing header" unless legacy_plain["zh-Hans"].start_with?("HappyClaw 0.4.1（Build 27010201 · abc1234）")
  raise "legacy plain en missing header" unless legacy_plain["en-US"].start_with?("HappyClaw 0.4.1 (Build 27010201 · abc1234)")

  legacy_empty = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    commits: sample_commits
  )
  raise "legacy empty zh missing commits" unless legacy_empty["zh-Hans"].include?("【新增功能】")
  raise "legacy empty en missing commits" unless legacy_empty["en-US"].include?("[New Features]")

  # ASCII-8BIT env strings (e.g. under LC_ALL=C) must decode cleanly without Encoding::CompatibilityError.
  ascii_zh = "• 推送通知初始化 🚀".dup.force_encoding(Encoding::ASCII_8BIT)
  ascii_en = "• Push notifications setup 🎉".dup.force_encoding(Encoding::ASCII_8BIT)
  from_ascii = resolve_bilingual_notes(
    version: "0.4.1",
    build_number: "27010201",
    short_sha: "abc1234",
    input_notes: ascii_zh,
    input_notes_en: ascii_en
  )
  raise "ascii-8bit zh mismatch: #{from_ascii['zh-Hans'].inspect}" unless from_ascii["zh-Hans"] == "• 推送通知初始化"
  raise "ascii-8bit en mismatch: #{from_ascii['en-US'].inspect}" unless from_ascii["en-US"] == "• Push notifications setup"

  puts "ci/generate_release_notes.rb self-test passed (grouping, filtering, generic line, cap, git range, markdown, UTF-8, bilingual)"
end

if __FILE__ == $PROGRAM_NAME
  if ARGV.include?("--self-test")
    run_self_test
    exit 0
  end

  version = ENV.fetch("MARKETING_VERSION", "0.4.0").strip
  build_number = ENV.fetch("BUILD_NUMBER", "").strip
  full_sha = ENV.fetch("GITHUB_SHA", "").strip
  short_sha = full_sha.empty? ? `git rev-parse --short=7 HEAD 2>/dev/null`.strip : full_sha[0, 7]
  base_sha = ENV.fetch("PREV_RELEASE_SHA", "").strip

  if ARGV.include?("--write-bilingual")
    resolved = resolve_bilingual_notes(
      version: version,
      build_number: build_number,
      short_sha: short_sha,
      input_notes: ENV.fetch("INPUT_NOTES", ""),
      input_notes_en: ENV.fetch("INPUT_NOTES_EN", ""),
      release_body: ENV.fetch("RELEASE_BODY", ""),
      base_sha: base_sha.empty? ? nil : base_sha
    )
    if (zh_file = ENV["OUTPUT_ZH_FILE"]) && !zh_file.empty?
      File.write(zh_file, resolved["zh-Hans"], encoding: "UTF-8")
    end
    if (en_file = ENV["OUTPUT_EN_FILE"]) && !en_file.empty?
      File.write(en_file, resolved["en-US"], encoding: "UTF-8")
    end
    $stdout.write("#{resolved['zh-Hans']}\n")
    exit 0
  end

  locale_idx = ARGV.index("--locale")
  locale = locale_idx && ARGV[locale_idx + 1] ? ARGV[locale_idx + 1] : ENV.fetch("RELEASE_NOTES_LOCALE", "zh-Hans")
  custom_notes = ENV.fetch("CUSTOM_RELEASE_NOTES", "")

  notes = generate_notes(
    version: version,
    build_number: build_number,
    short_sha: short_sha,
    locale: locale,
    custom_notes: custom_notes,
    base_sha: base_sha.empty? ? nil : base_sha
  )

  if (out_file = ENV["OUTPUT_FILE"]) && !out_file.empty?
    File.write(out_file, notes)
  end

  puts notes
end
