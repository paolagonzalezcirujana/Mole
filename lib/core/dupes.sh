#!/bin/bash
# Mole - Duplicate File Detection and Cleanup
# Three-stage pipeline: size grouping → partial hash → full hash
# Uses only native macOS tools (find, md5, stat, osascript)
#
# Usage examples:
#   mo dupes                          # Scan current directory
#   mo dupes ~/Documents              # Scan specific path
#   mo dupes --dry-run                # Scan and report only
#   mo dupes --depth 3                # Limit recursion depth
#   mo dupes --min-size 4096          # Ignore files under 4KB
#   mo dupes --json                   # JSON output for scripting
#   mo dupes --auto-keep newest       # Auto-select newest to keep

set -euo pipefail

if [[ -n "${MOLE_DUPES_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_DUPES_LOADED=1

_MOLE_CORE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -z "${MOLE_BASE_LOADED:-}" ]] && source "$_MOLE_CORE_DIR/base.sh"

readonly DUPES_PARTIAL_HASH_BYTES=4096
readonly DUPES_EXCLUDED_DIRS=".git .svn node_modules __pycache__ .DS_Store"
readonly DUPES_PROTECTED_PREFIXES="/ /System /usr /bin /sbin"

show_dupes_help() {
    echo "Usage: mo dupes [PATH] [OPTIONS]"
    echo ""
    echo "Find and remove duplicate files."
    echo ""
    echo "Options:"
    echo "  --depth N              Limit recursion depth (default: unlimited)"
    echo "  --min-size N           Ignore files smaller than N bytes (default: 1024)"
    echo "  --dry-run, -n          Scan and report, no deletions"
    echo "  --json                 Output results as JSON for scripting"
    echo "  --auto-keep STRATEGY   Non-interactive mode: newest, oldest, largest, smallest"
    echo "  --force                Allow running as root"
    echo "  --debug                Show detailed operation logs"
    echo "  -h, --help             Show this help message"
}

# Move a file to macOS Trash via osascript (matching Mole's safety model)
_dupes_move_to_trash() {
    local path="$1"

    if [[ -n "${MOLE_TEST_TRASH_DIR:-}" ]]; then
        mkdir -p "$MOLE_TEST_TRASH_DIR" 2>/dev/null || return 1
        local dest="$MOLE_TEST_TRASH_DIR/$(basename "$path").$$.$(date +%s 2>/dev/null || echo 0)"
        mv "$path" "$dest" 2>/dev/null
        return $?
    fi

    if command -v trash >/dev/null 2>&1; then
        trash "$path" >/dev/null 2>&1 && return 0
    fi

    osascript - "$path" >/dev/null 2>&1 <<'APPLESCRIPT'
on run argv
    set p to POSIX file (item 1 of argv)
    tell application "Finder"
        delete p
    end tell
end run
APPLESCRIPT
}

# Build find command arguments for scanning
_dupes_build_find_args() {
    local scan_path="$1"
    local max_depth="$2"
    local min_size="$3"

    local -a find_args=("$scan_path")

    if [[ -n "$max_depth" ]]; then
        find_args+=("-maxdepth" "$max_depth")
    fi

    # Exclude directories
    local first_exclude=true
    for dir in $DUPES_EXCLUDED_DIRS; do
        if [[ "$first_exclude" == "true" ]]; then
            find_args+=("(" "-name" "$dir" "-prune" ")")
            first_exclude=false
        else
            find_args+=("-o" "(" "-name" "$dir" "-prune" ")")
        fi
    done

    find_args+=("-o" "-type" "f" "!" "-type" "l" "-size" "+${min_size}c" "-print0")

    printf '%s\0' "${find_args[@]}"
}

# Stage 1: Group files by size, return only sizes with duplicates
_dupes_group_by_size() {
    local scan_path="$1"
    local max_depth="$2"
    local min_size="$3"
    local size_map_file="$4"
    local file_count_file="$5"

    local total_files=0

    if [[ -t 1 ]]; then
        start_inline_spinner "Scanning files..."
    fi

    # Build find command
    local -a find_cmd=("$scan_path")

    if [[ -n "$max_depth" ]]; then
        find_cmd+=("-maxdepth" "$max_depth")
    fi

    # Build prune expression for excluded dirs
    local -a prune_expr=()
    local first=true
    for dir in $DUPES_EXCLUDED_DIRS; do
        if [[ "$first" == "true" ]]; then
            prune_expr+=("-name" "$dir")
            first=false
        else
            prune_expr+=("-o" "-name" "$dir")
        fi
    done

    # Run find, get size and path for each file
    while IFS= read -r -d '' filepath; do
        [[ -L "$filepath" ]] && continue
        local fsize
        fsize=$($STAT_BSD -f%z "$filepath" 2>/dev/null) || continue
        [[ "$fsize" =~ ^[0-9]+$ ]] || continue
        [[ "$fsize" -ge "$min_size" ]] || continue
        printf '%s\t%s\n' "$fsize" "$filepath" >> "$size_map_file"
        total_files=$((total_files + 1))
    done < <(command find "${find_cmd[@]}" \( "${prune_expr[@]}" \) -prune -o -type f ! -type l -size "+${min_size}c" -print0 2>/dev/null)

    echo "$total_files" > "$file_count_file"

    if [[ -t 1 ]]; then
        stop_inline_spinner
    fi
}

# Stage 2: Partial hash (first 4KB) for files with matching sizes
_dupes_partial_hash() {
    local filepath="$1"
    dd if="$filepath" bs=$DUPES_PARTIAL_HASH_BYTES count=1 2>/dev/null | md5 -q 2>/dev/null
}

# Stage 3: Full file hash
_dupes_full_hash() {
    local filepath="$1"
    md5 -q "$filepath" 2>/dev/null
}

# Format file modification time for display
_dupes_format_mtime() {
    local filepath="$1"
    local mtime
    mtime=$($STAT_BSD -f%m "$filepath" 2>/dev/null) || echo "0"
    if [[ "$mtime" =~ ^[0-9]+$ && "$mtime" -gt 0 ]]; then
        $_DATE_CMD -r "$mtime" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "Unknown"
    else
        echo "Unknown"
    fi
}

# Select which file to keep based on auto-keep strategy
_dupes_auto_select_keep() {
    local strategy="$1"
    shift
    local -a files=("$@")

    local best_idx=0
    local best_val=""

    for ((i = 0; i < ${#files[@]}; i++)); do
        local filepath="${files[$i]}"
        local val=""

        case "$strategy" in
            newest | oldest)
                val=$($STAT_BSD -f%m "$filepath" 2>/dev/null || echo "0")
                ;;
            largest | smallest)
                val=$($STAT_BSD -f%z "$filepath" 2>/dev/null || echo "0")
                ;;
        esac

        [[ ! "$val" =~ ^[0-9]+$ ]] && val=0

        if [[ -z "$best_val" ]]; then
            best_val="$val"
            best_idx=$i
            continue
        fi

        case "$strategy" in
            newest | largest)
                [[ "$val" -gt "$best_val" ]] && { best_val="$val"; best_idx=$i; }
                ;;
            oldest | smallest)
                [[ "$val" -lt "$best_val" ]] && { best_val="$val"; best_idx=$i; }
                ;;
        esac
    done

    echo "$best_idx"
}

# Output results as JSON
_dupes_output_json() {
    local groups_file="$1"
    local total_recoverable="$2"
    local group_count="$3"

    printf '{\n'
    printf '  "total_recoverable_bytes": %s,\n' "$total_recoverable"
    printf '  "group_count": %s,\n' "$group_count"
    printf '  "groups": [\n'

    local group_idx=0
    local current_hash=""
    local current_size=""
    local -a current_files=()
    local first_group=true

    while IFS=$'\t' read -r hash fsize filepath; do
        if [[ "$hash" != "$current_hash" ]]; then
            if [[ -n "$current_hash" && ${#current_files[@]} -gt 0 ]]; then
                [[ "$first_group" == "true" ]] && first_group=false || printf ',\n'
                printf '    {\n'
                printf '      "hash": "%s",\n' "$current_hash"
                printf '      "size": %s,\n' "$current_size"
                printf '      "files": [\n'
                local first_file=true
                for f in "${current_files[@]}"; do
                    [[ "$first_file" == "true" ]] && first_file=false || printf ',\n'
                    local mtime
                    mtime=$($STAT_BSD -f%m "$f" 2>/dev/null || echo "0")
                    # Escape backslashes and double quotes for JSON
                    local escaped_f="${f//\\/\\\\}"
                    escaped_f="${escaped_f//\"/\\\"}"
                    printf '        {"path": "%s", "mtime": %s}' "$escaped_f" "$mtime"
                done
                printf '\n      ]\n'
                printf '    }'
            fi
            current_hash="$hash"
            current_size="$fsize"
            current_files=()
        fi
        current_files+=("$filepath")
    done < "$groups_file"

    # Last group
    if [[ -n "$current_hash" && ${#current_files[@]} -gt 0 ]]; then
        [[ "$first_group" == "true" ]] && first_group=false || printf ',\n'
        printf '    {\n'
        printf '      "hash": "%s",\n' "$current_hash"
        printf '      "size": %s,\n' "$current_size"
        printf '      "files": [\n'
        local first_file=true
        for f in "${current_files[@]}"; do
            [[ "$first_file" == "true" ]] && first_file=false || printf ',\n'
            local mtime
            mtime=$($STAT_BSD -f%m "$f" 2>/dev/null || echo "0")
            local escaped_f="${f//\\/\\\\}"
            escaped_f="${escaped_f//\"/\\\"}"
            printf '        {"path": "%s", "mtime": %s}' "$escaped_f" "$mtime"
        done
        printf '\n      ]\n'
        printf '    }'
    fi

    printf '\n  ]\n'
    printf '}\n'
}

# Interactive group review
_dupes_interactive_review() {
    local groups_file="$1"
    local total_recoverable="$2"
    local group_count="$3"
    local dry_run="$4"

    local total_recovered=0
    local files_trashed=0

    # Parse groups into arrays
    local -a group_hashes=()
    local -a group_sizes=()
    local -a group_file_lists=()
    local current_hash=""
    local current_size=""
    local current_list=""

    while IFS=$'\t' read -r hash fsize filepath; do
        if [[ "$hash" != "$current_hash" ]]; then
            if [[ -n "$current_hash" ]]; then
                group_hashes+=("$current_hash")
                group_sizes+=("$current_size")
                group_file_lists+=("$current_list")
            fi
            current_hash="$hash"
            current_size="$fsize"
            current_list="$filepath"
        else
            current_list="${current_list}"$'\n'"${filepath}"
        fi
    done < "$groups_file"

    # Last group
    if [[ -n "$current_hash" ]]; then
        group_hashes+=("$current_hash")
        group_sizes+=("$current_size")
        group_file_lists+=("$current_list")
    fi

    local actual_groups=${#group_hashes[@]}

    hide_cursor
    trap 'show_cursor; exit 0' INT TERM

    # Calculate how many lines a group render takes so we can clear precisely.
    # Each file: 1 line for name + 1 line for info (or 2 info lines in detail mode)
    # Plus: 1 blank + 1 header + 1 blank + file lines + 1 blank + 1 controls = files*lines_per + 5
    _dupes_lines_rendered() {
        local file_count="$1"
        local detail="$2"
        local lines_per_file=2
        [[ "$detail" == "true" ]] && lines_per_file=3
        echo $((file_count * lines_per_file + 5))
    }

    _dupes_clear_group() {
        local count="$1"
        local i
        for ((i = 0; i < count; i++)); do
            printf '\033[1A\r\033[2K'
        done
    }

    for ((g = 0; g < actual_groups; g++)); do
        local fsize="${group_sizes[$g]}"
        local size_human
        size_human=$(bytes_to_human "$fsize")

        # Parse files for this group
        local -a files=()
        while IFS= read -r f; do
            [[ -n "$f" ]] && files+=("$f")
        done <<< "${group_file_lists[$g]}"

        local keep_idx=0
        local show_detail=false
        local needs_clear=false

        while true; do
            if [[ "$needs_clear" == "true" ]]; then
                local prev_lines
                prev_lines=$(_dupes_lines_rendered "${#files[@]}" "$show_detail")
                _dupes_clear_group "$prev_lines"
            fi
            needs_clear=true

            echo ""
            echo -e "${PURPLE_BOLD}${ICON_ARROW} Group $((g + 1)) of $actual_groups${NC}  ${GRAY}${size_human} each${NC}"
            echo ""

            for ((i = 0; i < ${#files[@]}; i++)); do
                local filepath="${files[$i]}"
                local display_path="${filepath/#$HOME/~}"
                local mtime
                mtime=$(_dupes_format_mtime "$filepath")
                local dir_name
                dir_name=$(dirname "$filepath")
                dir_name="${dir_name/#$HOME/~}"

                if [[ $i -eq $keep_idx ]]; then
                    printf '  %s%s %d. %s%s\n' "$GREEN" "$ICON_SUCCESS" "$((i + 1))" "$display_path" "$NC"
                else
                    printf '     %d. %s\n' "$((i + 1))" "$display_path"
                fi

                if [[ "$show_detail" == "true" ]]; then
                    local inode
                    inode=$($STAT_BSD -f%i "$filepath" 2>/dev/null || echo "?")
                    local ctime
                    ctime=$($STAT_BSD -f%B "$filepath" 2>/dev/null || echo "0")
                    local ctime_fmt="Unknown"
                    if [[ "$ctime" =~ ^[0-9]+$ && "$ctime" -gt 0 ]]; then
                        ctime_fmt=$($_DATE_CMD -r "$ctime" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "Unknown")
                    fi
                    printf '       %sModified: %s  Created: %s  Inode: %s%s\n' "$GRAY" "$mtime" "$ctime_fmt" "$inode" "$NC"
                    printf '       %sFolder: %s%s\n' "$GRAY" "$dir_name" "$NC"
                else
                    printf '       %s%s  %s%s\n' "$GRAY" "$mtime" "$dir_name" "$NC"
                fi
            done

            echo ""

            if [[ "$dry_run" == "true" ]]; then
                printf '  %sEnter%s next  %s1-%d%s change keep  %sD%s detail  %sQ%s quit\n' \
                    "$GREEN" "$NC" "$GREEN" "${#files[@]}" "$NC" "$GREEN" "$NC" "$GREEN" "$NC"
            else
                printf '  %sEnter%s keep #%d, trash rest  %s1-%d%s change keep  %sN%s skip  %sD%s detail  %sQ%s quit\n' \
                    "$GREEN" "$NC" "$((keep_idx + 1))" "$GREEN" "${#files[@]}" "$NC" "$GREEN" "$NC" "$GREEN" "$NC" "$GREEN" "$NC"
            fi

            local key
            if ! key=$(read_key); then
                continue
            fi

            drain_pending_input

            case "$key" in
                "ENTER")
                    if [[ "$dry_run" == "true" ]]; then
                        needs_clear=false
                        break
                    fi

                    # Move all except keep_idx to Trash
                    local group_recovered=0
                    for ((i = 0; i < ${#files[@]}; i++)); do
                        [[ $i -eq $keep_idx ]] && continue
                        local target="${files[$i]}"
                        if _dupes_move_to_trash "$target"; then
                            group_recovered=$((group_recovered + fsize))
                            files_trashed=$((files_trashed + 1))
                            log_operation "dupes" "TRASHED" "$target" "$(bytes_to_human "$fsize")"
                        else
                            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to trash: ${files[$i]}"
                        fi
                    done
                    total_recovered=$((total_recovered + group_recovered))
                    echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Kept #$((keep_idx + 1)), trashed $((${#files[@]} - 1)) duplicate(s)"
                    needs_clear=false
                    break
                    ;;
                "CHAR:n" | "CHAR:N" | "SPACE")
                    needs_clear=false
                    break
                    ;;
                "CHAR:d" | "CHAR:D")
                    # Toggle detail — loop will clear old lines via needs_clear before redrawing
                    show_detail=$([[ "$show_detail" == "true" ]] && echo false || echo true)
                    continue
                    ;;
                "QUIT")
                    show_cursor
                    echo ""
                    echo -e "${GRAY}Quit interactive review${NC}"
                    _dupes_show_summary "$total_recovered" "$files_trashed" "$dry_run"
                    return 0
                    ;;
                CHAR:[0-9])
                    local num="${key#CHAR:}"
                    if [[ "$num" -ge 1 && "$num" -le ${#files[@]} ]]; then
                        keep_idx=$((num - 1))
                    fi
                    # Redraw via needs_clear
                    continue
                    ;;
                *)
                    # Unrecognized key — just wait for next input without redrawing
                    needs_clear=false
                    continue
                    ;;
            esac
        done
    done

    show_cursor
    _dupes_show_summary "$total_recovered" "$files_trashed" "$dry_run"
}

# Auto-keep mode (non-interactive)
_dupes_auto_keep_review() {
    local groups_file="$1"
    local total_recoverable="$2"
    local group_count="$3"
    local strategy="$4"
    local dry_run="$5"

    # Parse all groups
    local -a all_keep_files=()
    local -a all_trash_files=()
    local -a all_trash_sizes=()
    local current_hash=""
    local current_size=""
    local -a current_files=()
    local total_to_trash=0

    while IFS=$'\t' read -r hash fsize filepath; do
        if [[ "$hash" != "$current_hash" ]]; then
            if [[ -n "$current_hash" && ${#current_files[@]} -gt 1 ]]; then
                local keep_idx
                keep_idx=$(_dupes_auto_select_keep "$strategy" "${current_files[@]}")
                for ((i = 0; i < ${#current_files[@]}; i++)); do
                    if [[ $i -eq $keep_idx ]]; then
                        all_keep_files+=("${current_files[$i]}")
                    else
                        all_trash_files+=("${current_files[$i]}")
                        all_trash_sizes+=("$current_size")
                        total_to_trash=$((total_to_trash + current_size))
                    fi
                done
            fi
            current_hash="$hash"
            current_size="$fsize"
            current_files=()
        fi
        current_files+=("$filepath")
    done < "$groups_file"

    # Last group
    if [[ -n "$current_hash" && ${#current_files[@]} -gt 1 ]]; then
        local keep_idx
        keep_idx=$(_dupes_auto_select_keep "$strategy" "${current_files[@]}")
        for ((i = 0; i < ${#current_files[@]}; i++)); do
            if [[ $i -eq $keep_idx ]]; then
                all_keep_files+=("${current_files[$i]}")
            else
                all_trash_files+=("${current_files[$i]}")
                all_trash_sizes+=("$current_size")
                total_to_trash=$((total_to_trash + current_size))
            fi
        done
    fi

    local trash_count=${#all_trash_files[@]}
    local trash_human
    trash_human=$(bytes_to_human "$total_to_trash")

    echo ""
    echo -e "${PURPLE_BOLD}Auto-keep: $strategy${NC}"
    echo -e "  ${ICON_LIST} Keeping ${#all_keep_files[@]} files (${strategy})"
    echo -e "  ${ICON_LIST} Trashing $trash_count duplicates, $trash_human"
    echo ""

    if [[ "$dry_run" == "true" ]]; then
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Dry run, no files will be moved to Trash"
        _dupes_show_summary "0" "0" "$dry_run"
        return 0
    fi

    printf '%s%s%s Press %sEnter%s to confirm, %sESC%s to cancel: ' \
        "$PURPLE" "$ICON_ARROW" "$NC" "$GREEN" "$NC" "$GRAY" "$NC"

    local key
    if ! key=$(read_key); then
        echo ""
        return 0
    fi

    if [[ "$key" != "ENTER" ]]; then
        echo -e " ${GRAY}Canceled${NC}"
        return 0
    fi
    printf "\r\033[K"

    if [[ -t 1 ]]; then
        start_inline_spinner "Moving duplicates to Trash..."
    fi

    local total_recovered=0
    local files_trashed=0

    for ((i = 0; i < ${#all_trash_files[@]}; i++)); do
        local target="${all_trash_files[$i]}"
        local fsize="${all_trash_sizes[$i]}"
        if _dupes_move_to_trash "$target"; then
            total_recovered=$((total_recovered + fsize))
            files_trashed=$((files_trashed + 1))
            log_operation "dupes" "TRASHED" "$target" "$(bytes_to_human "$fsize")"
        fi
    done

    if [[ -t 1 ]]; then
        stop_inline_spinner
    fi

    _dupes_show_summary "$total_recovered" "$files_trashed" "$dry_run"
}

# Show final summary
_dupes_show_summary() {
    local total_recovered="$1"
    local files_trashed="$2"
    local dry_run="$3"

    echo ""

    local summary_heading=""
    local -a summary_details=()

    if [[ "$dry_run" == "true" ]]; then
        summary_heading="Dry run complete - no changes made"
    else
        summary_heading="Duplicate cleanup complete"
    fi

    if [[ $total_recovered -gt 0 ]]; then
        local recovered_human
        recovered_human=$(bytes_to_human "$total_recovered")
        local summary_line="Space recovered: ${GREEN}${recovered_human}${NC}"
        [[ $files_trashed -gt 0 ]] && summary_line+=" | Files trashed: $files_trashed"
        summary_details+=("$summary_line")
        summary_details+=("Files are in Trash and can be restored")
    elif [[ "$dry_run" != "true" ]]; then
        summary_details+=("No duplicates were removed")
    fi

    summary_details+=("Free space: $(get_free_space)")

    print_summary_block "$summary_heading" "${summary_details[@]}"
    printf '\n'
}

# Main scan orchestrator
run_dupes_scan() {
    local scan_path="$1"
    local max_depth="$2"
    local min_size="$3"
    local dry_run="$4"
    local json_mode="$5"
    local auto_keep="$6"

    export MOLE_CURRENT_COMMAND="dupes"
    log_operation_session_start "dupes"

    if [[ -t 1 && "$json_mode" != "true" ]]; then
        printf '\033[2J\033[H'
    fi

    if [[ "$json_mode" != "true" ]]; then
        printf '\n'
        echo -e "${PURPLE_BOLD}Find Duplicate Files${NC}"
        echo -e "${GRAY}${scan_path/#$HOME/\~}${NC}"
        echo ""

        if [[ "$dry_run" == "true" ]]; then
            echo -e "${YELLOW}${ICON_DRY_RUN} Dry Run Mode${NC}, Scan only, no deletions"
            echo ""
        fi
    fi

    # Create temp files for pipeline
    local size_map_file file_count_file
    size_map_file=$(create_temp_file)
    file_count_file=$(create_temp_file)

    # Stage 1: Group by size
    _dupes_group_by_size "$scan_path" "$max_depth" "$min_size" "$size_map_file" "$file_count_file"

    local total_files
    total_files=$(cat "$file_count_file" 2>/dev/null || echo "0")

    if [[ "$json_mode" != "true" ]]; then
        echo -e "  ${BLUE}${ICON_INFO}${NC} Scanned ${total_files} files"
    fi

    if [[ ! -s "$size_map_file" ]]; then
        if [[ "$json_mode" == "true" ]]; then
            printf '{"total_recoverable_bytes": 0, "group_count": 0, "groups": []}\n'
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} No duplicate candidates found"
            echo ""
            print_summary_block "Scan complete" "No duplicates detected" "Free space: $(get_free_space)"
            printf '\n'
        fi
        log_operation_session_end "dupes" "0" "0"
        return 0
    fi

    # Find sizes that appear more than once
    local dup_sizes_file
    dup_sizes_file=$(create_temp_file)
    awk -F'\t' '{print $1}' "$size_map_file" | sort | uniq -d > "$dup_sizes_file"

    if [[ ! -s "$dup_sizes_file" ]]; then
        if [[ "$json_mode" == "true" ]]; then
            printf '{"total_recoverable_bytes": 0, "group_count": 0, "groups": []}\n'
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} No files share the same size"
            echo ""
            print_summary_block "Scan complete" "No duplicates detected" "Free space: $(get_free_space)"
            printf '\n'
        fi
        log_operation_session_end "dupes" "0" "0"
        return 0
    fi

    # Build filtered file list (only files with duplicate sizes)
    local candidates_file
    candidates_file=$(create_temp_file)
    while IFS= read -r dup_size; do
        [[ -z "$dup_size" ]] && continue
        awk -F'\t' -v sz="$dup_size" '$1 == sz {print $0}' "$size_map_file" >> "$candidates_file"
    done < "$dup_sizes_file"

    local candidate_count
    candidate_count=$(wc -l < "$candidates_file" | tr -d ' ')

    if [[ "$json_mode" != "true" ]]; then
        echo -e "  ${BLUE}${ICON_INFO}${NC} ${candidate_count} files share sizes with others"
    fi

    # Stage 2: Partial hash
    if [[ -t 1 && "$json_mode" != "true" ]]; then
        start_inline_spinner "Computing partial hashes..."
    fi

    local partial_hash_file
    partial_hash_file=$(create_temp_file)

    while IFS=$'\t' read -r fsize filepath; do
        [[ -f "$filepath" ]] || continue
        local phash
        phash=$(_dupes_partial_hash "$filepath") || continue
        [[ -n "$phash" ]] || continue
        printf '%s_%s\t%s\t%s\n' "$fsize" "$phash" "$fsize" "$filepath" >> "$partial_hash_file"
    done < "$candidates_file"

    if [[ -t 1 && "$json_mode" != "true" ]]; then
        stop_inline_spinner
    fi

    # Find partial hash groups with duplicates
    local dup_partial_file
    dup_partial_file=$(create_temp_file)
    awk -F'\t' '{print $1}' "$partial_hash_file" | sort | uniq -d > "$dup_partial_file"

    if [[ ! -s "$dup_partial_file" ]]; then
        if [[ "$json_mode" == "true" ]]; then
            printf '{"total_recoverable_bytes": 0, "group_count": 0, "groups": []}\n'
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} No duplicates found after partial hash"
            echo ""
            print_summary_block "Scan complete" "No duplicates detected" "Free space: $(get_free_space)"
            printf '\n'
        fi
        log_operation_session_end "dupes" "0" "0"
        return 0
    fi

    # Stage 3: Full hash only for partial-hash matches
    local stage3_candidates
    stage3_candidates=$(create_temp_file)
    while IFS= read -r pkey; do
        [[ -z "$pkey" ]] && continue
        awk -F'\t' -v k="$pkey" '$1 == k {print $2 "\t" $3}' "$partial_hash_file" >> "$stage3_candidates"
    done < "$dup_partial_file"

    local stage3_count
    stage3_count=$(wc -l < "$stage3_candidates" | tr -d ' ')

    if [[ "$json_mode" != "true" ]]; then
        echo -e "  ${BLUE}${ICON_INFO}${NC} ${stage3_count} files need full verification"
    fi

    if [[ -t 1 && "$json_mode" != "true" ]]; then
        start_inline_spinner "Computing full hashes..."
    fi

    local full_hash_file
    full_hash_file=$(create_temp_file)

    while IFS=$'\t' read -r fsize filepath; do
        [[ -f "$filepath" ]] || continue
        local fhash
        fhash=$(_dupes_full_hash "$filepath") || continue
        [[ -n "$fhash" ]] || continue
        printf '%s\t%s\t%s\n' "$fhash" "$fsize" "$filepath" >> "$full_hash_file"
    done < "$stage3_candidates"

    if [[ -t 1 && "$json_mode" != "true" ]]; then
        stop_inline_spinner
    fi

    # Find confirmed duplicate groups (same full hash)
    local confirmed_groups_file
    confirmed_groups_file=$(create_temp_file)
    sort -t$'\t' -k1,1 "$full_hash_file" > "${full_hash_file}.sorted"
    mv "${full_hash_file}.sorted" "$full_hash_file"

    # Extract only hashes that appear more than once
    local dup_full_hashes
    dup_full_hashes=$(create_temp_file)
    awk -F'\t' '{print $1}' "$full_hash_file" | sort | uniq -d > "$dup_full_hashes"

    if [[ ! -s "$dup_full_hashes" ]]; then
        if [[ "$json_mode" == "true" ]]; then
            printf '{"total_recoverable_bytes": 0, "group_count": 0, "groups": []}\n'
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} No confirmed duplicates"
            echo ""
            print_summary_block "Scan complete" "No duplicates detected" "Free space: $(get_free_space)"
            printf '\n'
        fi
        log_operation_session_end "dupes" "0" "0"
        return 0
    fi

    # Build final groups file
    while IFS= read -r dhash; do
        [[ -z "$dhash" ]] && continue
        awk -F'\t' -v h="$dhash" '$1 == h {print $0}' "$full_hash_file" >> "$confirmed_groups_file"
    done < "$dup_full_hashes"

    # Calculate stats
    local group_count=0
    local total_recoverable=0
    local prev_hash=""

    while IFS=$'\t' read -r hash fsize filepath; do
        if [[ "$hash" != "$prev_hash" ]]; then
            group_count=$((group_count + 1))
            prev_hash="$hash"
        else
            total_recoverable=$((total_recoverable + fsize))
        fi
    done < "$confirmed_groups_file"

    local recoverable_human
    recoverable_human=$(bytes_to_human "$total_recoverable")

    if [[ "$json_mode" == "true" ]]; then
        _dupes_output_json "$confirmed_groups_file" "$total_recoverable" "$group_count"
        log_operation_session_end "dupes" "$group_count" "0"
        return 0
    fi

    echo ""
    echo -e "  Found ${GREEN}${group_count}${NC} duplicate groups ${ICON_LIST} ${GREEN}${recoverable_human}${NC} recoverable"

    if [[ -n "$auto_keep" ]]; then
        _dupes_auto_keep_review "$confirmed_groups_file" "$total_recoverable" "$group_count" "$auto_keep" "$dry_run"
    else
        _dupes_interactive_review "$confirmed_groups_file" "$total_recoverable" "$group_count" "$dry_run"
    fi

    log_operation_session_end "dupes" "$group_count" "0"
}
