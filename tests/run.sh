#!/usr/bin/env bash
# Tests the commands against a fake Hugging Face cache, with stand-ins for
# llama-server, curl and the confirmation prompt. Needs nothing but Bash.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
REPO="acme/Demo-GGUF"
OLD="1111111111111111111111111111111111111111"
NEW="2222222222222222222222222222222222222222"
FAILED=0
PASSED=0

# Creates a real symlink in Git Bash too, or fails.
export MSYS="winsymlinks:nativestrict"

new_cache() {
  WORK="$(mktemp -d)"
  CACHE="$WORK/hub/models--acme--Demo-GGUF"
  mkdir -p "$CACHE/blobs" "$CACHE/refs"
  printf "%s" "$NEW" > "$CACHE/refs/main"
}

# add_file <commit> <path in the repo> <blob>
add_file() {
  local link="$CACHE/snapshots/$1/$2"
  local up="../../blobs"

  [[ "$2" == */* ]] && up="../../../blobs"
  mkdir -p "$(dirname "$link")" "$CACHE/blobs"
  [[ -e "$CACHE/blobs/$3" ]] || printf "content of %s" "$3" > "$CACHE/blobs/$3"
  ln -s "$up/$3" "$link"
}

# Runs in a subshell, because it replaces commands and may exit.
sandbox() {
  local answer="$1"
  shift

  export HF_HUB_CACHE="$WORK/hub" LLAMA_ENABLE_TOOLS=0 LLAMA_SERVER_CMD=fake_server
  source "$ROOT/llama-models.sh"

  confirm() { [[ "$answer" == "y" ]]; }
  # FAIL_RM simulates content that a running server still has open.
  rm() {
    [[ -n "${FAIL_RM:-}" && "$*" == *"/blobs/"* ]] && return 1
    builtin command rm "$@"
  }
  fake_server() { printf "%s\n" "$*" > "$WORK/server-args"; }
  command() {
    [[ "$*" == "-v jq" ]] && return 1
    builtin command "$@"
  }
  # Answers like huggingface.co: the full response is nested, and
  # "expand" limits it to the requested fields.
  curl() {
    case "$*" in
      *"expand%5B%5D=siblings"*)
        [[ -z "${OFFLINE:-}" && "$*" == *"/$REPO?"* ]] || return 28
        printf '{"_id":"1","id":"%s","siblings":[{"rfilename":"README.md"},{"rfilename":"%s"}]}' "$REPO" "${OFFERED:-demo-Q8_0.gguf}"
        ;;
      *"/api/models/$REPO?expand"*) printf '{"_id":"1","id":"%s","sha":"%s"}' "$REPO" "$NEW" ;;
      *"/api/models/$REPO") printf '{"_id":"1","tags":["gguf"],"sha":"%s","gguf":{"total":1}}' "$NEW" ;;
      *) printf '{"error":"Repository not found"}' ;;
    esac
  }

  main "$@"
}

# run <answer to the prompt> <command> [args...]; sets OUTPUT, STATUS and SERVER_ARGS
run() {
  rm -f "$WORK/server-args"
  OUTPUT="$(sandbox "$@" 2>&1)"
  STATUS=$?
  SERVER_ARGS="$(cat "$WORK/server-args" 2>/dev/null)"
}

fail() {
  echo "  FAILED: $1"
  TEST_FAILED=1
}

gone() { [[ ! -e "$1" && ! -L "$1" ]] || fail "should be deleted: ${1#"$CACHE/"}"; }
kept() { [[ -e "$1" ]] || fail "should still exist: ${1#"$CACHE/"}"; }
succeeded() { [[ $STATUS -eq 0 ]] || fail "exit status is $STATUS"; }
refused() { [[ $STATUS -ne 0 ]] || fail "should not succeed"; }
printed() { [[ "$OUTPUT" == *"$1"* ]] || fail "output should contain: $1"; }
served() { [[ " $SERVER_ARGS " == *" $1 "* ]] || fail "server arguments should contain '$1': $SERVER_ARGS"; }
not_served() { [[ " $SERVER_ARGS " != *" $1 "* ]] || fail "server arguments should not contain '$1': $SERVER_ARGS"; }
not_printed() { [[ "$OUTPUT" != *"$1"* ]] || fail "output should not contain: $1"; }
not_started() { [[ -z "$SERVER_ARGS" ]] || fail "server should not start: $SERVER_ARGS"; }

# --- remove ---------------------------------------------------------------

test_remove_frees_the_disk_space() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  run y remove demo-Q8_0
  succeeded
  gone "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
  gone "$CACHE/blobs/q8"
  kept "$CACHE/snapshots/$NEW/demo-Q4_K_M.gguf"
  printed "blobs/q8"
}

test_remove_keeps_content_that_another_snapshot_uses() {
  add_file "$OLD" demo-Q8_0.gguf q8
  add_file "$NEW" demo-Q8_0.gguf q8
  run y remove 1
  succeeded
  gone "$CACHE/snapshots/$OLD/demo-Q8_0.gguf"
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
  printed "still used by another snapshot"
  run y remove 1
  gone "$CACHE/blobs/q8"
}

test_remove_deletes_the_content_of_the_mmproj() {
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" mmproj-F16.gguf mm
  run y remove 1
  succeeded
  gone "$CACHE/blobs/q8"
  gone "$CACHE/blobs/mm"
}

test_remove_handles_files_in_a_subfolder() {
  add_file "$NEW" Q8_0/demo-Q8_0.gguf q8
  run y remove 1
  succeeded
  gone "$CACHE/blobs/q8"
}

test_remove_works_without_symlinks() {
  mkdir -p "$CACHE/snapshots/$NEW"
  echo model > "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
  run y remove 1
  succeeded
  gone "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
}

test_remove_deletes_only_the_link_outside_of_the_cache() {
  echo model > "$WORK/original.gguf"
  ln -s "$WORK/original.gguf" "$WORK/link.gguf"
  run y remove "$WORK/link.gguf"
  succeeded
  gone "$WORK/link.gguf"
  kept "$WORK/original.gguf"
}

test_remove_accepts_other_spellings_of_the_path() {
  add_file "$OLD" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  run y remove "$CACHE/snapshots/$OLD/..//$NEW/demo-Q8_0.gguf"
  succeeded
  gone "$CACHE/blobs/q8"

  cd "$CACHE" || return
  run y remove "snapshots/$OLD/demo-Q4_K_M.gguf"
  cd "$ROOT" || return
  succeeded
  gone "$CACHE/blobs/q4"
}

test_remove_deletes_all_parts() {
  add_file "$NEW" demo-Q8_0-00001-of-00002.gguf p1
  add_file "$NEW" demo-Q8_0-00002-of-00002.gguf p2
  add_file "$NEW" mmproj-F16.gguf mm
  run y remove 2
  succeeded
  gone "$CACHE/blobs/p1"
  gone "$CACHE/blobs/p2"
  gone "$CACHE/blobs/mm"
}

test_remove_keeps_an_mmproj_that_another_model_uses() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" mmproj-F16.gguf mm
  run y remove demo-Q8_0
  succeeded
  kept "$CACHE/snapshots/$NEW/mmproj-F16.gguf"
}

test_remove_keeps_the_content_if_a_snapshot_is_unreadable() {
  add_file "$OLD" demo-Q8_0.gguf q8
  add_file "$NEW" demo-Q8_0.gguf q8
  chmod 000 "$CACHE/snapshots/$NEW"
  # Neither root nor Git Bash is stopped by the permissions.
  if ! ls "$CACHE/snapshots/$NEW" >/dev/null 2>&1; then
    run y remove "$CACHE/snapshots/$OLD/demo-Q8_0.gguf"
  fi
  chmod 755 "$CACHE/snapshots/$NEW"
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
}

test_remove_of_an_old_attachment_keeps_the_current_one() {
  local file
  add_file "$NEW" demo-Q8_0.gguf q8
  for file in mmproj-F16.gguf mtp-demo.gguf; do
    add_file "$OLD" "$file" "$file"
    add_file "$NEW" "$file" "$file"
  done
  for file in mmproj-F16.gguf mtp-demo.gguf; do
    run y remove "$CACHE/snapshots/$OLD/$file"
    succeeded
    gone "$CACHE/snapshots/$OLD/$file"
    kept "$CACHE/snapshots/$NEW/$file"
  done
}

test_remove_keeps_an_mmproj_that_a_subfolder_uses() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" mmproj-F16.gguf mm
  add_file "$NEW" BF16/demo-BF16.gguf bf
  run y remove demo-Q4_K_M
  succeeded
  kept "$CACHE/snapshots/$NEW/mmproj-F16.gguf"
}

test_remove_deletes_all_attachments() {
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" mmproj-F16.gguf mm
  add_file "$NEW" mtp-demo.gguf mtp
  run y remove 1
  succeeded
  gone "$CACHE/blobs/q8"
  gone "$CACHE/blobs/mm"
  gone "$CACHE/blobs/mtp"
}

test_remove_deletes_a_part_without_content() {
  add_file "$NEW" demo-Q8_0-00001-of-00002.gguf p1
  add_file "$NEW" demo-Q8_0-00002-of-00002.gguf p2
  rm "$CACHE/blobs/p2"
  run y remove 1
  succeeded
  gone "$CACHE/snapshots/$NEW/demo-Q8_0-00002-of-00002.gguf"
}

test_failed_deletion_can_be_repeated() {
  local command
  add_file "$NEW" demo-Q8_0.gguf q8
  for command in "remove 1" "update --clean 1"; do
    # shellcheck disable=SC2086 # the command has to be split
    FAIL_RM=1 run y $command
    refused
    not_started
    not_printed "Removed:"
    kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
  done
}

test_cache_behind_a_symlink() {
  add_file "$NEW" demo-Q8_0.gguf q8
  mv "$WORK/hub" "$WORK/elsewhere"
  ln -s "$WORK/elsewhere" "$WORK/hub"
  run y remove 1
  succeeded
  gone "$CACHE/blobs/q8"
}

test_remove_changes_nothing_without_confirmation() {
  add_file "$NEW" demo-Q8_0.gguf q8
  run n remove 1
  refused
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
}

# --- update ---------------------------------------------------------------

test_update_keeps_the_variant() {
  add_file "$OLD" demo-Q4_K_M.gguf q4
  add_file "$OLD" demo-Q8_0.gguf q8
  run y update demo-Q8_0
  succeeded
  served "-hf $REPO --hf-file demo-Q8_0.gguf"
}

test_update_by_repo_keeps_the_only_cached_variant() {
  add_file "$OLD" Q8_0/demo-Q8_0.gguf old
  add_file "$NEW" Q8_0/demo-Q8_0.gguf q8
  run y update "$REPO" --port 8080
  succeeded
  served "-hf $REPO --hf-file Q8_0/demo-Q8_0.gguf"
  served "--port 8080"
}

test_update_by_repo_asks_which_variant() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  run y update "$REPO"
  refused
  not_started
  printed "demo-Q4_K_M.gguf"
  printed "demo-Q8_0.gguf"
}

test_update_accepts_a_quantization() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  run y update "$REPO:q8_0"
  succeeded
  served "--hf-file demo-Q8_0.gguf"
  run y update "$REPO:Q5_K_M"
  succeeded
  served "-hf $REPO:Q5_K_M"
  not_served "--hf-file"
}

test_update_does_not_mistake_a_similar_quantization() {
  add_file "$NEW" demo-UD-Q4_K_M.gguf ud
  run y update --clean "$REPO:Q4_K_M"
  succeeded
  kept "$CACHE/snapshots/$NEW/demo-UD-Q4_K_M.gguf"
  served "-hf $REPO:Q4_K_M"
  not_served "--hf-file"
  run y update "$REPO:UD-Q4_K_M"
  served "--hf-file demo-UD-Q4_K_M.gguf"
}

test_update_ignores_draft_models() {
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" eagle3-demo-Q8_0.gguf e3
  add_file "$NEW" dflash-demo-Q8_0.gguf df
  run y update "$REPO"
  succeeded
  served "--hf-file demo-Q8_0.gguf"
}

test_update_handles_a_folder_named_snapshots() {
  add_file "$NEW" snapshots/demo-Q8_0.gguf q8
  run y update 1
  succeeded
  served "--hf-file snapshots/demo-Q8_0.gguf"
  run y remove 1
  succeeded
  gone "$CACHE/blobs/q8"
}

test_update_leaves_an_explicit_file_alone() {
  add_file "$NEW" demo-Q4_K_M.gguf q4
  add_file "$NEW" demo-Q8_0.gguf q8
  run y update "$REPO" -hff demo-Q5_K_M.gguf
  succeeded
  served "-hff demo-Q5_K_M.gguf"
  not_served "--hf-file"
  run y update 1 --hf-file=demo-Q5_K_M.gguf
  succeeded
  not_served "--hf-file"
}

test_update_starts_a_split_model_with_its_first_part() {
  add_file "$NEW" demo-Q8_0-00001-of-00002.gguf p1
  add_file "$NEW" demo-Q8_0-00002-of-00002.gguf p2
  run y update 2
  succeeded
  served "--hf-file demo-Q8_0-00001-of-00002.gguf"
  run y update "$REPO"
  succeeded
}

test_update_of_an_unknown_repo_uses_the_default() {
  run y update "$REPO"
  succeeded
  served "-hf $REPO"
  not_served "--hf-file"
}

test_clean_update_deletes_only_the_chosen_variant() {
  add_file "$OLD" demo-Q8_0.gguf old8
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" demo-Q4_K_M.gguf q4
  run y update --clean "$REPO:Q8_0"
  succeeded
  gone "$CACHE/blobs/old8"
  gone "$CACHE/blobs/q8"
  gone "$CACHE/snapshots/$OLD/demo-Q8_0.gguf"
  kept "$CACHE/snapshots/$NEW/demo-Q4_K_M.gguf"
  served "--hf-file demo-Q8_0.gguf"
}

test_clean_update_deletes_all_parts() {
  add_file "$NEW" demo-Q8_0-00001-of-00002.gguf p1
  add_file "$NEW" demo-Q8_0-00002-of-00002.gguf p2
  OFFERED=demo-Q8_0-00001-of-00002.gguf run y update --clean 1
  succeeded
  gone "$CACHE/blobs/p1"
  gone "$CACHE/blobs/p2"
}

test_clean_update_keeps_a_file_that_is_no_longer_offered() {
  add_file "$NEW" demo-Q5_K_M.gguf q8
  run y update --clean 1
  refused
  not_started
  printed "no longer offers"
  kept "$CACHE/snapshots/$NEW/demo-Q5_K_M.gguf"
}

test_clean_update_keeps_the_file_if_the_check_fails() {
  add_file "$NEW" demo-Q8_0.gguf q8
  OFFLINE=1 run y update --clean 1
  refused
  not_started
  printed "could not check"
  not_printed "no longer offers"
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"

  local other="$WORK/hub/models--acme--Unknown"
  CACHE="$other" add_file "$NEW" other.gguf o
  run y update --clean acme/Unknown
  refused
  kept "$other/snapshots/$NEW/other.gguf"
}

test_clean_update_changes_nothing_without_confirmation() {
  add_file "$NEW" demo-Q8_0.gguf q8
  run n update --clean 1
  refused
  not_started
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
}

test_clean_after_a_double_dash_belongs_to_the_server() {
  add_file "$NEW" demo-Q8_0.gguf q8
  run y update 1 -- --clean
  kept "$CACHE/snapshots/$NEW/demo-Q8_0.gguf"
  served "--clean"
}

test_clean_update_leaves_other_repos_alone() {
  local other="$WORK/hub/models--other--Demo-GGUF"
  add_file "$NEW" demo-Q8_0.gguf q8
  CACHE="$other" add_file "$NEW" demo-Q8_0.gguf q8
  run y update --clean "$REPO"
  succeeded
  gone "$CACHE/blobs/q8"
  kept "$other/snapshots/$NEW/demo-Q8_0.gguf"
}

test_clean_update_works_with_an_empty_cache() {
  run y update --clean "$REPO"
  succeeded
  served "-hf $REPO"
}

# --- other commands -------------------------------------------------------

test_check_updates_works_without_jq() {
  add_file "$OLD" demo-Q8_0.gguf q8
  run y check-updates
  succeeded
  printed "update available"
  printed "latest:  $NEW"
}

test_check_updates_after_an_update_kept_the_old_version() {
  local older="9999999999999999999999999999999999999999"
  add_file "$older" demo-Q8_0.gguf old
  add_file "$NEW" demo-Q8_0.gguf q8
  run y check-updates
  printed "up to date"
  not_printed "update available"

  add_file "$OLD" demo-Q4_K_M.gguf q4
  run y check-updates
  printed "update available"
  printed "current: $OLD"
  printed "demo-Q8_0.gguf (up to date)"
  not_printed "demo-Q4_K_M.gguf (up to date)"
}

test_index_with_a_leading_zero() {
  local i
  for i in 1 2 3 4 5 6 7 8; do add_file "$NEW" "demo-$i.gguf" "b$i"; done
  run y start 08
  succeeded
  served "-m $CACHE/snapshots/$NEW/demo-8.gguf"
}

test_start_respects_short_and_alternative_flags() {
  local flags
  add_file "$NEW" demo-Q8_0.gguf q8
  add_file "$NEW" mmproj-F16.gguf mm
  add_file "$NEW" mtp-demo.gguf mtp
  for flags in "-mm mine.gguf -md draft.gguf" "--no-mmproj --spec-draft-model draft.gguf" "--mmproj-url http://x -hfd a/b"; do
    # shellcheck disable=SC2086 # the flags have to be split
    run y start demo-Q8_0 $flags
    succeeded
    not_served "--mmproj"
    not_served "--model-draft"
  done
}

for test_name in $(declare -F | sed -n 's/^declare -f \(test_.*\)/\1/p'); do
  TEST_FAILED=0
  new_cache
  echo "$test_name"
  "$test_name"
  if [[ $TEST_FAILED -eq 0 ]]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    printf "%s\n" "$OUTPUT" | sed 's/^/    | /'
  fi
  rm -rf "${WORK:?}"
done

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
