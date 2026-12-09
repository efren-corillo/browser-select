#!/bin/bash

# Configuration
CACHE_DIR="$HOME/.config/browser-select"
CACHE_FILE="$CACHE_DIR/browsers.txt"

# Build deduplicated list of XDG application directories (including Flatpak & Snap)
DESKTOP_DIRS=()
add_desktop_dir() {
    local dir="${1%/}"
    [ -z "$dir" ] && return

    local existing
    for existing in "${DESKTOP_DIRS[@]}"; do
        if [ "$existing" == "$dir" ]; then
            return
        fi
    done
    DESKTOP_DIRS+=("$dir")
}

init_desktop_dirs() {
    DESKTOP_DIRS=()

    # User XDG data directory (highest priority per XDG spec)
    local xdg_data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
    add_desktop_dir "${xdg_data_home%/}/applications"

    # System XDG data directories
    local xdg_data_dirs="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    local xdg_dirs=()
    local base_dir
    IFS=':' read -r -a xdg_dirs <<< "$xdg_data_dirs"
    for base_dir in "${xdg_dirs[@]}"; do
        if [ -n "$base_dir" ]; then
            add_desktop_dir "${base_dir%/}/applications"
        fi
    done

    # Fallback standard locations (in case XDG_DATA_DIRS is unset or incomplete)
    add_desktop_dir "$HOME/.local/share/applications"
    add_desktop_dir "$HOME/.local/share/flatpak/exports/share/applications"
    add_desktop_dir "/var/lib/flatpak/exports/share/applications"
    add_desktop_dir "/var/lib/snapd/desktop/applications"
    add_desktop_dir "/usr/local/share/applications"
    add_desktop_dir "/usr/share/applications"
}

# Function to refresh the browser list
refresh_browsers() {
    mkdir -p "$CACHE_DIR"

    # Temporary file to store results
    local temp_file
    temp_file=$(mktemp)

    # Track seen desktop file basenames so higher-priority XDG dirs override lower ones
    local -A seen_ids=()
    local candidate_files=()

    local prev_nullglob=0
    shopt -q nullglob && prev_nullglob=1
    shopt -s nullglob

    local dir file desktop_id
    for dir in "${DESKTOP_DIRS[@]}"; do
        [ -d "$dir" ] || continue

        for file in "$dir"/*.desktop; do
            # Follow symlinks (e.g. Flatpak exports) and skip broken links
            [ -f "$file" ] || continue

            desktop_id="${file##*/}"

            # Exclude our own desktop file to avoid recursion
            if [ "$desktop_id" == "browser-select.desktop" ]; then
                continue
            fi

            # XDG spec: first occurrence of a desktop ID wins (including Hidden=true overrides)
            if [ -n "${seen_ids[$desktop_id]+x}" ]; then
                continue
            fi
            seen_ids["$desktop_id"]=1
            candidate_files+=("$file")
        done
    done

    if [ "$prev_nullglob" -eq 0 ]; then
        shopt -u nullglob
    fi

    if [ ${#candidate_files[@]} -gt 0 ]; then
        local parsed name try_exec
        while IFS= read -r -d '' file; do
            # Parse only the [Desktop Entry] section
            parsed=$(awk '
                { sub(/\r$/, "") }
                /^\[Desktop Entry\]$/ { in_entry = 1; next }
                /^\[/ { in_entry = 0; next }
                !in_entry { next }
                /^Type=/ { type = substr($0, 6); next }
                /^Name=/ { if (name == "") name = substr($0, 6); next }
                /^Categories=/ {
                    if (substr($0, 12) ~ /(^|;)WebBrowser(;|$)/) is_browser = 1
                    next
                }
                /^Hidden=/ { if (tolower(substr($0, 8)) == "true") hidden = 1; next }
                /^NoDisplay=/ { if (tolower(substr($0, 11)) == "true") nodisplay = 1; next }
                /^TryExec=/ { try_exec = substr($0, 9); next }
                END {
                    if (is_browser && !hidden && !nodisplay && (type == "" || type == "Application") && name != "") {
                        printf "%s\t%s\n", name, try_exec
                    }
                }
            ' "$file" 2>/dev/null)

            [ -n "$parsed" ] || continue

            IFS=$'\t' read -r name try_exec <<< "$parsed"

            if [ -n "$try_exec" ] && ! command -v "$try_exec" >/dev/null 2>&1; then
                continue
            fi

            if [ -n "$name" ]; then
                printf '%s|%s\n' "$name" "$file" >> "$temp_file"
            fi
        done < <(grep -lZ "WebBrowser" -- "${candidate_files[@]}" 2>/dev/null || true)
    fi

    # Keep first match per browser name (respecting XDG priority), then sort alphabetically
    if [ -s "$temp_file" ]; then
        awk -F'|' '!seen[$1]++' "$temp_file" | sort -t'|' -k1,1 > "$CACHE_FILE"
    else
        : > "$CACHE_FILE"
    fi
    rm -f "$temp_file"
}

# Check if the browser cache is missing or stale
needs_refresh() {
    if [ ! -f "$CACHE_FILE" ]; then
        return 0
    fi

    if [ "${BASH_SOURCE[0]}" -nt "$CACHE_FILE" ]; then
        return 0
    fi

    local dir
    for dir in "${DESKTOP_DIRS[@]}"; do
        if [ -d "$dir" ] && [ "$dir" -nt "$CACHE_FILE" ]; then
            return 0
        fi
    done

    local _ path
    while IFS='|' read -r _ path; do
        if [ -n "$path" ] && [ ! -f "$path" ]; then
            return 0
        fi
    done < "$CACHE_FILE"

    return 1
}

init_desktop_dirs

# If cache is missing/stale or --refresh is passed, refresh it
if [ "$1" == "--refresh" ] || needs_refresh; then
    refresh_browsers
    if [ "$1" == "--refresh" ]; then
        shift
        if [ -z "$1" ]; then
            echo "Browser list refreshed."
            exit 0
        fi
    fi
fi

# Read browsers from cache into arrays
NAMES=()
PATHS=()
while IFS='|' read -r name path; do
    if [ -n "$name" ]; then
        NAMES+=("$name")
        PATHS+=("$path")
    fi
done < "$CACHE_FILE"

# Exit if no browsers are found
if [ ${#NAMES[@]} -eq 0 ]; then
    zenity --error --text="No web browsers found. Try running with --refresh."
    exit 1
fi

# Create the selection menu
SELECTED_NAME=$(zenity --list --title="Select Browser" --column="Browser" --height=400 "${NAMES[@]}")

# If user cancels or closes window, exit
if [ -z "$SELECTED_NAME" ]; then
    exit 0
fi

# Find the desktop file path for the selected name
DESKTOP_PATH=""
for i in "${!NAMES[@]}"; do
    if [ "${NAMES[$i]}" == "$SELECTED_NAME" ]; then
        DESKTOP_PATH="${PATHS[$i]}"
        break
    fi
done

# Open the URL using gio launch
if [ -n "$DESKTOP_PATH" ]; then
    # gio launch handles the desktop file properly, respecting existing instances
    if [ -n "$1" ]; then
        gio launch "$DESKTOP_PATH" "$1" &
    else
        gio launch "$DESKTOP_PATH" &
    fi
    exit 0
else
    zenity --error --text="No browser selected or unrecognized option."
    exit 1
fi
