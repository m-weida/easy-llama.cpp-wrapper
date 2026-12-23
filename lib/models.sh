# shellcheck shell=bash
# Hugging Face cache discovery and model resolution.

model_repo_from_path() {
  local model_path="$1"
  local rel owner repo

  rel="${model_path#*models--}"
  rel="${rel%%/snapshots/*}"

  if [[ "$rel" == "$model_path" || -z "$rel" ]]; then
    echo "unknown/unknown"
    return
  fi

  owner="${rel%%--*}"
  repo="${rel#*--}"
  echo "$owner/$repo"
}

collect_models() {
  MODELS=()

  if [[ ! -d "$HF_CACHE_ROOT" ]]; then
    return
  fi

  while IFS= read -r path; do
    local base base_lower
    base="$(basename "$path")"
    base_lower="$(printf "%s" "$base" | tr '[:upper:]' '[:lower:]')"
    # skip GGUF files that were generated from .mmproj exports
    # (they often include the substring 'mmproj' in the filename)
    if [[ "$base" == *mmproj* ]]; then
      continue
    fi
    # skip standalone MTP draft models; they are loaded alongside the main model
    if [[ "$base_lower" == mtp-*.gguf ]]; then
      continue
    fi
    MODELS+=("$path")
  done < <(find -H "$HF_CACHE_ROOT" \( -type f -o -type l \) \( -name '*.gguf' -o -name '*.GGUF' \) 2>/dev/null | sort)
}

print_model_line() {
  local idx="$1"
  local model_path="$2"
  local show_path="${3:-0}"
  local repo file

  repo="$(model_repo_from_path "$model_path")"
  file="$(basename "$model_path")"

  printf "%3s | %s | %s\n" "$idx" "$repo" "$file"
  if [[ "$show_path" == "1" ]]; then
    printf "      %s\n" "$model_path"
  fi
}

# Path of a cached file inside its repo, which is what --hf-file expects.
# For a split model this is always the first part.
model_file_from_path() {
  local file="$1"
  local split_pattern='^(.+)-[0-9]{5}(-of-[0-9]{5}\.[Gg][Gg][Uu][Ff])$'

  if [[ "$file" == *models--*/snapshots/* ]]; then
    file="${file#*models--}"
    file="${file#*/snapshots/}"
    file="${file#*/}"
  fi
  if [[ "$file" =~ $split_pattern ]]; then
    file="${BASH_REMATCH[1]}-00001${BASH_REMATCH[2]}"
  fi

  printf "%s\n" "$file"
}

# List the distinct model files of a repo in MODELS, optionally only those with
# the given quantization.
list_cached_files() {
  local repo_id="$1"
  local quant="$2"
  local path file file_lower
  local seen=$'\n'

  quant="$(printf "%s" "$quant" | tr '[:upper:]' '[:lower:]')"

  for path in ${MODELS[@]+"${MODELS[@]}"}; do
    [[ "$(model_repo_from_path "$path")" == "$repo_id" ]] || continue
    file="$(model_file_from_path "$path")"
    [[ "$seen" != *$'\n'"$file"$'\n'* ]] || continue

    # llama-server never picks these as the model either.
    case "${file##*/}" in
      *imatrix*|*mtp-*|*eagle3-*|*dflash-*) continue ;;
    esac

    if [[ -n "$quant" ]]; then
      file_lower="/$(printf "%s" "$file" | tr '[:upper:]' '[:lower:]')"
      [[ "$file_lower" == *[-./_]"$quant"[.-]* ]] || continue
      # UD-Q4_K_M and i1-Q4_K_M are other files than Q4_K_M.
      [[ "$file_lower" != *[-./_]ud-"$quant"[.-]* && "$file_lower" != *[-./_]i1-"$quant"[.-]* ]] || continue
    fi

    seen+="$file"$'\n'
    printf "%s\n" "$file"
  done
}

# The files in snapshots/ are usually links to blobs/, where the content is.
# Print the blobs that are no longer needed once the given links are gone.
# When in doubt, a blob is kept.
collect_unused_blobs() {
  local link path repo_dir blob links other target users removed
  local printed=$'\n'

  for link in "$@"; do
    [[ -L "$link" ]] || continue
    path="$(cd -- "$(dirname -- "$link")" && pwd -P)/$(basename -- "$link")"
    [[ "$path" == *models--*/snapshots/* ]] || continue

    repo_dir="${path#*models--}"
    repo_dir="${path%"/snapshots/${repo_dir#*/snapshots/}"}"
    # A linked blobs folder may be shared with other repos.
    [[ -d "$repo_dir/blobs" && ! -L "$repo_dir/blobs" ]] || continue

    blob="$(resolve_physical_path "$link" 2>/dev/null)" || continue
    [[ -f "$blob" && "$blob" == "$repo_dir/blobs"/* ]] || continue
    [[ "$printed" != *$'\n'"$blob"$'\n'* ]] || continue

    if ! links="$(find "$repo_dir/snapshots/" -type l 2>/dev/null)"; then
      echo "Info: could not check all snapshots, keeping the content: $blob" >&2
      continue
    fi

    # Compare numbers instead of paths, which can be spelled in several ways.
    users=0
    while IFS= read -r other; do
      if [[ "$other" -ef "$blob" ]]; then users=$((users + 1)); fi
    done <<< "$links"
    removed=0
    for target in "$@"; do
      if [[ -L "$target" && "$target" -ef "$blob" ]]; then removed=$((removed + 1)); fi
    done
    if (( users > removed )); then
      echo "Info: content is still used by another snapshot, keeping: $blob" >&2
      continue
    fi

    printed+="$blob"$'\n'
    printf "%s\n" "$blob"
  done
}

print_removal_targets() {
  local target

  for target in "$@"; do
    if [[ -f "$target" && ! -L "$target" ]]; then
      printf "  - %s (%s)\n" "$target" "$(du -h "$target" | cut -f1 | tr -d ' ')"
    else
      printf "  - %s\n" "$target"
    fi
  done
}

# Delete in reverse order, so that a blob goes before its link. If deleting the
# blob fails, the model is still listed and the command can be repeated.
delete_targets() {
  local i target

  for ((i = $#; i > 0; i--)); do
    target="${!i}"
    if [[ -e "$target" || -L "$target" ]]; then
      if ! rm -f -- "$target"; then
        echo "Error: could not delete: $target" >&2
        return 1
      fi
      echo "Removed: $target"
    else
      echo "Skipped missing path: $target" >&2
    fi
  done
}
