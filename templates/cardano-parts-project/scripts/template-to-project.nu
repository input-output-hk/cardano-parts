#!/usr/bin/env nu
#
# template-to-project: batch pull cardano-parts template changes into this
# project repo. Run from the project repo root.
#
# Flow:
#   1. Collect changed template files in the upstream cardano-parts repo
#      (git diff --name-only <ref>, limited to templates/cardano-parts-project),
#      drop anything matched by ./.template-to-project.excludes, and classify
#      the remainder against this repo's files. Files previously marked
#      reviewed are hidden while neither copy has changed since.
#   2. Curate the annotated file list in $EDITOR; delete or comment out lines
#      to skip those files this run, or change a line's status to R to mark
#      it reviewed and hide it on later runs. Reviewed state is kept in the
#      gitignored ./.template-to-project.reviewed; rm it to reset.
#   3. Files not yet in this repo are offered for copy (y/n). Every other
#      curated file pair opens in a two-pane diff editor: local file on the
#      left, upstream template file on the right - edit the local file
#      directly and save. The tool is $TEMPLATE_TO_PROJECT_DIFF_CMD if set, else
#      $DIFFPROG, else `nvim -d`, invoked as: <tool> <local-file> <template-file>
#      The template file is opened read-only in vim-like tools, and with any
#      tool an edit to it is reported as an error at the end.
#   4. Print each file's result with the number of the last upstream commit
#      (vs <ref>) touching it, then those commits' subjects by number, for
#      reuse when committing here.
#
# The upstream path may be the cardano-parts repo root or its
# templates/cardano-parts-project directory (the TEMPLATE_PATH convention).
#
# Abort at either editor stage by exiting with an error (:cq in vim).
# Changes are left unstaged for review with `git diff` / `git add -p`.
const EXCLUDES_NAME = ".template-to-project.excludes"
const REVIEWED_NAME = ".template-to-project.reviewed"

const STATUSES = [
  "M"
  "N"
  "D"
  "I"
  "X"
  "R"
]
# Resolve the editor, honoring flags embedded in $EDITOR (e.g. "code --wait").
# Returns false when the editor exits non-zero so callers can abort.
def edit-file [file: path] {
  let editor = $env.EDITOR? | default "" | str trim
  let editor = if $editor == "" { "nvim" } else { $editor }
  let editor_parts = $editor | split row " " | where $it != ""
  try {
    run-external ($editor_parts | first) ...($editor_parts | skip 1) $file
    true
  } catch {
    false
  }
}
def classify [file: string, template_dir: path] {
  let template_file = $template_dir | path join $file
  let template_file_exists = $template_file | path exists
  let local_file_exists = $file | path exists
  # Symlinks (e.g. .claude/skills -> ../.ai/skills) can't be diffed as files and
  # point at content synced via its own path; skip so the differ never hashes or
  # opens a symlink whose target is a directory (which crashes it).
  let is_symlink = (($template_file | path type) == "symlink") or (($file | path type) == "symlink")
  let status = if $is_symlink {
    "L"
  } else if not $template_file_exists {
    if $local_file_exists { "D" } else { "X" }
  } else if not $local_file_exists {
    "N"
  } else if (do { ^cmp -s $template_file $file } | complete | get exit_code) == 0 {
    "I"
  } else {
    "M"
  }
  let dirty = ($local_file_exists and (
    do { ^git status --porcelain -- $file } | complete | get stdout | str trim | is-not-empty
  ))
  {file: $file, status: $status, dirty: $dirty}
}
# Content hash of one side of a file pair, or "-" when that side is absent
def side-hash [file: path] {
  if ($file | path exists) {
    open --raw $file | hash sha256
  } else { "-" }
}
# Reviewed-state records, one per file marked R: the project and template
# copies' hashes at the time, so the file resurfaces once either changes
def load-reviewed [state_file: path] {
  if not ($state_file | path exists) { return [] }
  open --raw $state_file | lines | where {|line| ($line | str trim) != "" and not ($line | str starts-with "#")} | each {|line|
    let fields = $line | split row --number 3 " "
    if ($fields | length) == 3 {
      {project: ($fields | get 0), template: ($fields | get 1), file: ($fields | get 2)}
    }
  } | compact
}
def save-reviewed [state_file: path, records: list<any>] {
  if ($records | is-empty) {
    rm --force $state_file
    return
  }
  [
    "# template-to-project reviewed files: <project sha256> <template sha256> <path>"
    "# Each file stays hidden until either copy changes. Delete this file to reset."
  ] | append (
    $records
    | sort-by file
    | each {|record| $"($record.project) ($record.template) ($record.file)"}
  ) | str join "\n" | $"($in)\n" | save -f $state_file
}
# Subject of the last upstream branch commit (vs <ref>) touching the file - a
# hint for grouping pulled changes into discrete local commits.
def last-commit [file: string, template_dir: path, ref: string] {
  let subject = (
    do { ^git -C $template_dir log -1 --no-color --format="%h %s" $"($ref)..HEAD" -- $file } | complete | get stdout | str trim | lines | get 0? | default ""
  )
  let subject = if $subject == "" { "(uncommitted)" } else { $subject }
  if ($subject | str length) > 80 { ($subject | str substring 0..<80) + "..." } else { $subject }
}
# Print the per-file results, each numbered with the last commit touching the
# file (as in the curation list), then the numbered commits' subjects, for
# grouping and describing the resulting commits. A trailing "..." marks a
# message with more lines than shown.
# Unchanged files and declined copies have nothing to commit, so they get no
# number.
# Numbers are arbitrary, counting up from 0 in oldest-first commit order.
def print-summary [summary: list<any>, template_dir: path, ref: string] {
  let rows = ($summary | each {|row|
    $row | insert hash (
      if $row.result == "unchanged" or $row.detail == "copy declined" { "" } else {
        do { ^git -C $template_dir log -1 --no-color --format=%H $"($ref)..HEAD" -- $row.file } | complete | get stdout | str trim
      }
    )
  })
  let commits = (
    do { ^git -C $template_dir log --reverse --topo-order --no-color --format=%H $"($ref)..HEAD" } | complete | get stdout | lines | where {|hash| $hash in $rows.hash} | enumerate
  )
  print ($rows | each {|row|
    let number = $commits | where item == $row.hash | get index | get 0?
    {
      file: $row.file
      result: $row.result
      detail: $row.detail
      commit: ($number | default "-")
    }
  } | table --index false)
  if ($commits | is-empty) { return }
  # Laid out by hand: a nu table would wrap and pad the messages, spoiling copies
  print ""
  print "commit  hash      message"
  for commit in $commits {
    let message_lines = (
      ^git -C $template_dir log -1 --no-color --format=%B $commit.item
      | str trim
      | lines
    )
    let subject = $message_lines | get 0? | default ""
    let message = if ($message_lines | length) > 1 { $"($subject) ..." } else { $subject }
    print $"($commit.index | fill --alignment right --width 6)  ($commit.item | str substring 0..<8)  ($message)"
  }
  print ""
  print "Show a full message with: git log -1 --format=%B <hash>"
}
# Copy new files into this repo and open each remaining file pair in a
# two-pane diff editor, editing the local file directly - changes land
# immediately, with no patch/apply step.
def pairwise-diff [curated_files: list<string>, template_dir: path, ref: string] {
  # Tool lookup order: explicit override, then the conventional two-pane diff
  # program variable (as used by pacdiff and friends), then nvim -d
  let diff_cmd = (
    [
      ($env.TEMPLATE_TO_PROJECT_DIFF_CMD? | default "")
      ($env.DIFFPROG? | default "")
      "nvim -d"
    ] | each {|candidate| $candidate | str trim} | where {|candidate| $candidate != ""} | first
  )
  let diff_cmd_parts = $diff_cmd | split row " " | where $it != ""
  # Lock the template side's buffer when the tool is a vim; other tools have no
  # common read-only flag, so they rely on the hash check after each file
  let lock_args = if ($diff_cmd_parts | first | path basename) in [
    "nvim"
    "vim"
    "vi"
    "gvim"
    "vimdiff"
    "nvimdiff"
    "gvimdiff"
  ] {
    [
      "-c"
      "call setbufvar(bufnr(argv(1)), '&modifiable', 0) | call setbufvar(bufnr(argv(1)), '&readonly', 1)"
    ]
  } else { [] }
  let total_count = $curated_files | length
  print $"Pairwise diff of ($total_count) files with '($diff_cmd)': local left, template right."
  print "Edit the local pane, then save and quit \(:wqa) for the next file; quit with an error \(:cq) to abort."
  mut summary = []
  mut wrongly_edited = []
  for entry in ($curated_files | enumerate) {
    let file = $entry.item
    let template_file = $template_dir | path join $file
    if not ($template_file | path exists) {
      $summary = (
        $summary
        | append {file: $file, result: "skipped", detail: "deleted upstream; remove the local file manually if desired"}
      )
      continue
    }
    if not ($file | path exists) {
      # New to this repo: no diff to resolve, offer to copy it over
      let answer = (
        input $"[($entry.index + 1)/($total_count)] ($file) - new to this repo; copy? [Y/n] "
      )
      if ($answer | str lowercase | str starts-with "n") {
        $summary = (
          $summary
          | append {file: $file, result: "skipped", detail: "copy declined"}
        )
        continue
      }
      mkdir ($file | path dirname)
      cp $template_file $file
      $summary = ($summary | append {file: $file, result: "copied", detail: ""})
      continue
    }
    let hash_before = open --raw $file | hash sha256
    let source_hash_before = (side-hash $template_file)
    print $"[($entry.index + 1)/($total_count)] ($file)"
    let editor_succeeded = (try {
      run-external ($diff_cmd_parts | first) ...($diff_cmd_parts | skip 1) ...$lock_args $file $template_file
      true
    } catch {
      false
    })
    if (side-hash $template_file) != $source_hash_before {
      $wrongly_edited = ($wrongly_edited | append $file)
    }
    if not $editor_succeeded {
      $summary = (
        $summary
        | append {file: $file, result: "aborted", detail: "editor exited with an error"}
      )
      break
    }
    let file_result = if (open --raw $file | hash sha256) == $hash_before {
      {file: $file, result: "unchanged", detail: ""}
    } else {
      {file: $file, result: "modified", detail: ""}
    }
    $summary = ($summary | append $file_result)
  }
  print ""
  print-summary $summary $template_dir $ref
  let unvisited_count = $total_count - ($summary | length)
  if $unvisited_count > 0 {
    print $"($unvisited_count) files not visited due to abort."
  }
  if ($summary | where result in ["copied", "modified"] | length) > 0 {
    print "Review the local changes with: git diff   \(then git add -p)"
  }
  if ($wrongly_edited | is-not-empty) {
    let bar = "" | fill --character "!" --width 78
    print $"\n(ansi red_bold)($bar)"
    print "ERROR: WRONG FILE EDITED"
    print "These template files changed during this run, but should only be read from:"
    for file in $wrongly_edited { print $"  ($template_dir | path expand | path join $file)" }
    print "The edits were left in place. Move or undo them by hand."
    print $"($bar)(ansi reset)"
  }
  if ($summary | where result == "aborted" | length) > 0 {
    error make --unspanned {msg: "Aborted: editor exited with an error."}
  }
  if ($wrongly_edited | is-not-empty) { exit 1 }
}
def main [
  upstream: string = "no-path-given"  # path to the upstream cardano-parts repo (or its template dir)
  --ref: string = "main"              # base ref for the upstream diff
] {
  if $upstream == "no-path-given" {
    print -e "No upstream path given. Pass one as an argument or set TEMPLATE_PATH."
    exit 1
  }
  if not ($upstream | path exists) {
    print -e $"Upstream path not found: ($upstream)"
    exit 1
  }
  # Accept either the cardano-parts repo root or the template dir itself
  let template_dir = if ($upstream | path join "templates/cardano-parts-project" | path exists) {
    $upstream | path join "templates/cardano-parts-project"
  } else {
    $upstream
  }
  if not ($template_dir | path join "Justfile" | path exists) {
    print -e $"($template_dir) does not look like the cardano-parts template; expected a Justfile in it."
    exit 1
  }
  # Template file paths relative to the upstream repo root, e.g.
  # "templates/cardano-parts-project/", for stripping from git diff output
  let show_prefix_result = do { ^git -C $template_dir rev-parse --show-prefix } | complete
  if $show_prefix_result.exit_code != 0 {
    print -e $"($template_dir) is not inside a git checkout of cardano-parts."
    exit 1
  }
  let template_path_prefix = $show_prefix_result.stdout | str trim
  # This repo declares its never-pulled paths in an excludes file
  let excludes_file = $EXCLUDES_NAME
  let exclude_patterns = if ($excludes_file | path exists) {
    open --raw $excludes_file | lines | each {|line| $line | str trim} | where {|line| $line != "" and not ($line | str starts-with "#")}
  } else {
    []
  }
  let all_changed_files = (
    ^git -C $template_dir diff --name-only $ref -- "." | lines | where {|line| ($line | str trim) != ""} | each {|line| $line | str replace $template_path_prefix ""}
  )
  if ($all_changed_files | is-empty) {
    print $"No upstream template changes vs '($ref)'."
    return
  }
  # The excludes file itself is never pulled; pathspecs are relative to the
  # template dir since git runs with -C into it
  let exclude_pathspecs = (
    $exclude_patterns
    | append $EXCLUDES_NAME
    | each {|pattern| ":(exclude)" + $pattern}
  )
  let changed_files = (
    ^git -C $template_dir diff --name-only $ref -- "." ...$exclude_pathspecs | lines | where {|line| ($line | str trim) != ""} | each {|line| $line | str replace $template_path_prefix ""}
  )
  let excluded_count = ($all_changed_files | length) - ($changed_files | length)
  print $"Classifying ($changed_files | length) changed files against this repo..."
  let classified_files = $changed_files | each {|file| classify $file $template_dir}
  let identical_count = $classified_files | where status == "I" | length
  let noop_count = $classified_files | where status == "X" | length
  let symlink_count = $classified_files | where status == "L" | length
  # Files marked reviewed on an earlier run stay hidden while both copies
  # still hash as they did when marked
  let state_file = $env.PWD | path join $REVIEWED_NAME
  let reviewed_records = (load-reviewed $state_file)
  let status_sort_order = {M: 0, N: 1, D: 2}
  let candidates = (
    $classified_files | where status in ["M", "N", "D"] | sort-by {|entry| $status_sort_order | get $entry.status} | each {|entry|
      let project_hash = (side-hash $entry.file)
      let template_hash = side-hash ($template_dir | path join $entry.file)
      let reviewed = $reviewed_records | any {|record| $record.file == $entry.file and $record.project == $project_hash and $record.template == $template_hash}
      $entry | insert project_hash $project_hash | insert template_hash $template_hash | insert reviewed $reviewed | insert commit (last-commit $entry.file $template_dir $ref)
    }
  )
  let list_entries = $candidates | where {|entry| not $entry.reviewed}
  let reviewed_entries = $candidates | where {|entry| $entry.reviewed}
  if ($candidates | is-empty) {
    print "Nothing to pull: all upstream changes are excluded, already in this repo, or no-ops."
    return
  }
  # --- Step 1: curate the file list ---------------------------------------
  let temp_dir = (mktemp --directory --tmpdir "template-to-project.XXXXXX")
  let list_file = $temp_dir | path join "1-file-list"
  let skip_notes = ([
    (if $excluded_count > 0 {
      $"#   ($excluded_count) matched by ($EXCLUDES_NAME) in this repo"
    })
    (if not ($excludes_file | path exists) {
      $"#   \(auto-exclude files by creating ($excludes_file) with one git pathspec per line)"
    })
    (if $identical_count > 0 {
      $"#   ($identical_count) already identical to this repo's copy"
    })
    (if $noop_count > 0 {
      $"#   ($noop_count) in neither the upstream template nor this repo - nothing to do"
    })
    (if $symlink_count > 0 {
      $"#   ($symlink_count) symlinks skipped - sync the link's target directly, not the link"
    })
  ] | where {|note| $note != null})
  mut list_legend = [
    "# template-to-project - step 1/2: curate the file list"
    $"# Upstream: ($template_dir) \(diffed against '($ref)')"
    "#"
    "# Keep a line to pull that file; delete or comment it out to skip it."
    "#   M  differs from this repo's copy - opens in the pairwise diff editor"
    "#   N  not in this repo - prompts to copy it over"
    "#   D  deleted upstream - skipped; remove the local file manually"
    "#   R  set by you: reviewed, nothing more to pull - hidden on later runs"
    "#      until either copy changes"
    "# After each file: the last upstream branch commit touching it, as a commit-grouping hint."
    "# Lines whose local file has uncommitted git changes start disabled."
    "# Save and quit to continue; quit with an error \(:cq in vim) to abort."
  ]
  if not ($skip_notes | is-empty) {
    $list_legend = ($list_legend | append "# Not listed:" | append $skip_notes)
  }
  let file_column_width = (
    $candidates | get file | each {|file| $file | str length} | math max
  )
  let format_line = {|entry| $"($entry.status) ($entry.file | fill --alignment left --character ' ' --width $file_column_width)  # ($entry.commit)" }
  if not ($reviewed_entries | is-empty) {
    $list_legend = ($list_legend | append [
      $"# Previously reviewed and unchanged since \(($reviewed_entries | length) hidden\); uncomment a line to"
      $"# pull that file again. To reset all reviewed state: rm ($state_file)"
    ] | append ($reviewed_entries | each {|entry| $"#   (do $format_line $entry)"}))
  }
  $list_legend = ($list_legend | append "#")
  let list_body = ($list_entries | each {|entry|
    let line = (do $format_line $entry)
    if $entry.dirty {
      $"# ($line)  <- local file dirty in git; commit or revert it first"
    } else {
      $line
    }
  })
  $list_legend | append $list_body | str join "\n" | $"($in)\n" | save -f $list_file
  if not (edit-file $list_file) {
    error make --unspanned {msg: "Aborted: editor exited with an error."}
  }
  let curated_lines = (
    open --raw $list_file | lines | each {|line| $line | str trim} | where {|line| $line != "" and not ($line | str starts-with "#")} | each {|line|
        let tokens = $line | split row --regex '\s+'
        if ($tokens | length) >= 2 and (($tokens | first) in $STATUSES) {
          {status: ($tokens | first), file: ($tokens | get 1)}
        } else {
          {status: "", file: ($tokens | first)}
        }
      }
  )
  let marked_files = (
    $curated_lines | where status == "R" | get file | uniq
  )
  let curated_files = (
    $curated_lines | where status != "R" | get file | uniq | where {|file| $file not-in $marked_files}
  )
  # Keep still-hidden records the user left commented, drop stale ones, and
  # record the newly marked files with both copies' current hashes
  let kept_records = ($reviewed_entries | where {|entry| $entry.file not-in $curated_files and $entry.file not-in $marked_files} | each {|entry|
    {project: $entry.project_hash, template: $entry.template_hash, file: $entry.file}
  })
  let marked_records = ($marked_files | each {|file|
    {project: (side-hash $file), template: (side-hash ($template_dir | path join $file)), file: $file}
  })
  save-reviewed $state_file ($kept_records | append $marked_records)
  if not ($marked_files | is-empty) {
    print $"Marked ($marked_files | length) files reviewed; hidden until either copy changes \(state: ($state_file))."
  }
  if ($curated_files | is-empty) {
    print "No files selected; nothing to do."
    return
  }
  pairwise-diff $curated_files $template_dir $ref
}
