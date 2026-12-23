# shellcheck shell=bash
# Hugging Face update checking and refresh commands.

fetch_latest_sha() {
  local repo_id="$1"
  # Ask only for the sha. The full response is nested, which the fallback
  # without jq cannot read.
  local api_url="https://huggingface.co/api/models/$repo_id?expand%5B%5D=sha"
  local response

  if ! response="$(curl -s --max-time 30 "$api_url" 2>/dev/null)"; then
    printf "\n"
    return 0
  fi
  if [[ -z "$response" ]]; then
    printf "\n"
    return 0
  fi

  if command -v jq >/dev/null 2>&1; then
    local latest_sha
    if ! latest_sha="$(printf "%s" "$response" | jq -er '.sha // empty' 2>/dev/null)"; then
      printf "\n"
      return 0
    fi
    printf "%s\n" "$latest_sha"
    return 0
  fi

  # Fallback: extract the top-level sha from a flat JSON object.
  printf "%s" "$response" | sed -n 's/^[[:space:]]*{[^{}]*"sha"[[:space:]]*:[[:space:]]*"\([^"]*\)"[^{}]*}.*/\1/p'
}

# Refuse to delete a cached file that can not be downloaded again.
check_remote_file() {
  local repo_id="$1"
  local file="$2"
  local response

  # Unlike a request for the file, this also works for gated repos.
  response="$(curl -s --max-time 30 "https://huggingface.co/api/models/$repo_id?expand%5B%5D=siblings")" || true
  if [[ "$response" != *'"siblings":'* ]]; then
    echo "Error: could not check whether $repo_id still offers $file (network error, repo not found, or private), keeping the cached version" >&2
    return 1
  fi
  if [[ "$response" != *"\"rfilename\":\"$file\""* ]]; then
    echo "Error: $repo_id no longer offers $file, keeping the cached version" >&2
    return 1
  fi
}

cmd_check_updates() {
  if [[ $# -gt 0 ]]; then
    echo "Error: check-updates does not accept arguments" >&2
    echo "Usage: $SCRIPT_NAME check-updates" >&2
    return 1
  fi

  require_command curl
  collect_models

  if [[ ${#MODELS[@]} -eq 0 ]]; then
    cat <<EOF
No GGUF files found in Hugging Face cache:
  $HF_CACHE_ROOT
EOF
    return 0
  fi

  # Keep these as indexed arrays: Bash 3.2 (macOS) does not support
  # associative arrays.
  local -a repo_names=()
  local -a repo_file_lists=()
  local path repo repo_index i

  for path in "${MODELS[@]}"; do
    repo="$(model_repo_from_path "$path")"
    if [[ "$repo" == "unknown/unknown" ]]; then
      continue
    fi

    repo_index=-1
    for i in "${!repo_names[@]}"; do
      if [[ "${repo_names[$i]}" == "$repo" ]]; then
        repo_index="$i"
        break
      fi
    done

    if (( repo_index < 0 )); then
      repo_names+=("$repo")
      repo_file_lists+=("$path")
    else
      repo_file_lists[repo_index]="${repo_file_lists[$repo_index]}"$'\n'"$path"
    fi
  done

  if [[ ${#repo_names[@]} -eq 0 ]]; then
    echo "No Hugging Face models found to check."
    return 0
  fi

  echo "Checking ${#repo_names[@]} repo(s) for updates..."
  echo

  local current_commit latest_commit commit snapshots file lines
  while IFS= read -r repo; do
    repo_index=-1
    for i in "${!repo_names[@]}"; do
      if [[ "${repo_names[$i]}" == "$repo" ]]; then
        repo_index="$i"
        break
      fi
    done
    latest_commit="$(fetch_latest_sha "$repo")"

    if [[ -z "$latest_commit" ]]; then
      printf "%s | unable to check (network error, repo not found, or private)\n" "$repo"
      continue
    fi

    # An update keeps the old snapshot, so check each file on its own.
    current_commit=""
    lines=""
    while IFS= read -r path; do
      snapshots="${path%%/snapshots/*}/snapshots"
      file="${path#"$snapshots/"}"
      commit="${file%%/*}"
      file="${file#*/}"
      if [[ "$commit" == "$latest_commit" ]]; then
        lines+="  - ${file##*/} (up to date)"$'\n'
      elif [[ ! -e "$snapshots/$latest_commit/$file" ]]; then
        current_commit="$commit"
        lines+="  - ${file##*/}"$'\n'
      fi
    done <<< "${repo_file_lists[$repo_index]}"

    if [[ -z "$current_commit" ]]; then
      printf "%s | up to date (%s)\n" "$repo" "$latest_commit"
    else
      printf "%s | update available\n" "$repo"
      printf "  current: %s\n" "$current_commit"
      printf "  latest:  %s\n" "$latest_commit"
    fi
    printf "%s" "$lines"
  done < <(printf "%s\n" "${repo_names[@]}" | sort)
}


cmd_update() {
  if [[ $# -lt 1 ]]; then
    usage_error "update requires [--clean] <index|query|repo-id>"
  fi

  require_command "$LLAMA_SERVER_CMD"

  local clean=0
  local -a args=()
  local seen_double_dash=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --clean)
        if [[ "$seen_double_dash" == "0" ]]; then
          clean=1
        else
          args+=("$1")
        fi
        shift
        ;;
      --)
        seen_double_dash=1
        shift
        args+=("$@")
        break
        ;;
      *)
        args+=("$1")
        shift
        ;;
    esac
  done

  if [[ ${#args[@]} -lt 1 ]]; then
    usage_error "update requires <index|query|repo-id>"
  fi

  local model_ref="${args[0]}"
  local -a user_server_args=("${args[@]:1}")

  if [[ "$model_ref" == *.gguf || "$model_ref" == *.GGUF ]]; then
    echo "Error: update does not accept file paths; use a repo id, index, or query" >&2
    return 1
  fi

  local repo_id quant="" file user_file
  user_file="$(hf_file_arg ${user_server_args[@]+"${user_server_args[@]}"})"
  file="$user_file"
  collect_models

  if [[ "$model_ref" == */* ]]; then
    repo_id="${model_ref%%:*}"
    [[ "$model_ref" == *:* ]] && quant="${model_ref#*:}"
    if [[ -z "$file" ]]; then
      file="$(list_cached_files "$repo_id" "$quant")"
    fi
    if [[ "$file" == *$'\n'* ]]; then
      echo "Error: several cached files match $model_ref. Please use an index, <repo-id>:<QUANT>, or --hf-file:" >&2
      printf "%s\n" "$file" | sed 's/^/  - /' >&2
      return 1
    fi
  else
    local model_path
    model_path="$(resolve_model "$model_ref")"
    repo_id="$(model_repo_from_path "$model_path")"
    file="${file:-$(model_file_from_path "$model_path")}"
  fi

  if [[ "$repo_id" == "unknown/unknown" || -z "$repo_id" ]]; then
    echo "Error: could not determine repo id from: $model_ref" >&2
    return 1
  fi

  if [[ "$clean" == "1" ]]; then
    clean_cached_file "$repo_id" "$file" || return 1
  else
    echo "Re-running llama-server -hf for $repo_id to fetch the latest version."
  fi

  # Without the file, llama-server would switch to its default quantization.
  local -a base_args=("-hf" "$repo_id")
  if [[ -z "$file" ]]; then
    base_args=("-hf" "$model_ref")
  elif [[ -z "$user_file" ]]; then
    base_args+=("--hf-file" "$file")
  fi
  run_llama_tool "server" "${#base_args[@]}" "${base_args[@]}" ${user_server_args[@]+"${user_server_args[@]}"}
}

# Delete all cached versions of one file of a repo after a confirmation.
clean_cached_file() {
  local repo_id="$1"
  local file="$2"
  local path
  local -a removal_targets=()

  for path in ${MODELS[@]+"${MODELS[@]}"}; do
    if [[ "$(model_repo_from_path "$path")" == "$repo_id" && "$(model_file_from_path "$path")" == "$file" ]]; then
      removal_targets+=("$path")
    fi
  done

  if [[ ${#removal_targets[@]} -eq 0 ]]; then
    echo "No matching cached files found for $repo_id. Proceeding to download."
    return 0
  fi

  check_remote_file "$repo_id" "$file" || return 1

  while IFS= read -r path; do
    removal_targets+=("$path")
  done < <(collect_unused_blobs "${removal_targets[@]}")

  echo "Will remove the following cached file(s) for $repo_id:"
  print_removal_targets "${removal_targets[@]}"

  if ! confirm "Remove these files and re-download the latest version?"; then
    return 1
  fi

  delete_targets "${removal_targets[@]}" || return 1
}
