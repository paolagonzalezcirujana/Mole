#!/bin/bash
# Mole - Dupes command.
# Finds and removes duplicate files.
# Supports dry-run, JSON output, and auto-keep.

set -euo pipefail

export LC_ALL=C
export LANG=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/core/common.sh"
source "$SCRIPT_DIR/../lib/core/log.sh"

# Load the dupes module
source "$SCRIPT_DIR/../lib/core/dupes.sh"

main() {
    local scan_path=""
    local max_depth=""
    local min_size=1024
    local dry_run=false
    local json_mode=false
    local auto_keep=""
    local force_root=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            "--help" | "-h")
                show_dupes_help
                exit 0
                ;;
            "--debug")
                export MO_DEBUG=1
                ;;
            "--dry-run" | "-n")
                dry_run=true
                export MOLE_DRY_RUN=1
                ;;
            "--json")
                json_mode=true
                ;;
            "--depth")
                shift
                if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+$ ]]; then
                    echo "Missing or invalid value for --depth" >&2
                    exit 1
                fi
                max_depth="$1"
                ;;
            "--min-size")
                shift
                if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+$ ]]; then
                    echo "Missing or invalid value for --min-size" >&2
                    exit 1
                fi
                min_size="$1"
                ;;
            "--auto-keep")
                shift
                if [[ $# -eq 0 ]]; then
                    echo "Missing value for --auto-keep" >&2
                    exit 1
                fi
                case "$1" in
                    newest | oldest | largest | smallest)
                        auto_keep="$1"
                        ;;
                    *)
                        echo "Invalid --auto-keep value: $1" >&2
                        echo "Must be one of: newest, oldest, largest, smallest" >&2
                        exit 1
                        ;;
                esac
                ;;
            "--force")
                force_root=true
                ;;
            -*)
                echo "Unknown option for mo dupes: $1" >&2
                echo "Run 'mo dupes --help' for usage." >&2
                exit 1
                ;;
            *)
                if [[ -n "$scan_path" ]]; then
                    echo "Only one scan path allowed" >&2
                    exit 1
                fi
                scan_path="$1"
                ;;
        esac
        shift
    done

    [[ -z "$scan_path" ]] && scan_path="$(pwd)"

    if [[ ! -d "$scan_path" ]]; then
        log_error "Not a directory: $scan_path"
        exit 1
    fi

    # Resolve to absolute path
    scan_path="$(cd "$scan_path" && pwd)"

    # Refuse to run as root without --force
    if is_root_user && [[ "$force_root" != "true" ]]; then
        log_error "Running as root is not recommended. Use --force to override."
        exit 1
    fi

    # Refuse to scan protected system paths
    case "$scan_path" in
        / | /System | /System/* | /bin | /bin/* | /sbin | /sbin/* | /usr | /usr/bin | /usr/bin/*)
            log_error "Refusing to scan protected system path: $scan_path"
            exit 1
            ;;
    esac

    run_dupes_scan \
        "$scan_path" \
        "$max_depth" \
        "$min_size" \
        "$dry_run" \
        "$json_mode" \
        "$auto_keep"
}

main "$@"
