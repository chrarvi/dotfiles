#!/usr/bin/env bash
# Search Bitwarden login items with rofi and autotype a field into the
# currently focused window.
#
# Dependencies: bw (Bitwarden CLI), rofi, jq, xdotool
# Optional: dunstify/notify-send for progress and error notifications

set -uo pipefail

APP_NAME="rofi-bitwarden"

progress_id=""
tmpdir=""

clear_progress() {
    if [[ -n "$progress_id" ]]; then
        dunstify -C "$progress_id" >/dev/null 2>&1 || true
        progress_id=""
    fi
}

cleanup() {
    clear_progress
    if [[ -n "$tmpdir" ]]; then
        rm -rf "$tmpdir"
    fi
}
trap cleanup EXIT

show_progress() {
    local summary=$1 message=$2 percent=${3:-}
    command -v dunstify >/dev/null 2>&1 || return 0

    local args=(-a "$APP_NAME" -u low -t 0)
    [[ -n "$percent" ]] && args+=(-h "int:value:$percent")

    if [[ -z "$progress_id" ]]; then
        progress_id=$(dunstify "${args[@]}" -p "$summary" "$message" 2>/dev/null) \
            || progress_id=""
    else
        dunstify "${args[@]}" -r "$progress_id" "$summary" "$message" \
            >/dev/null 2>&1 || true
    fi
}

notify_error() {
    local summary=$1 message=${2:-}
    if command -v dunstify >/dev/null 2>&1; then
        dunstify -a "$APP_NAME" -u critical -t 0 "$summary" "$message" \
            >/dev/null 2>&1 || true
    elif command -v notify-send >/dev/null 2>&1; then
        notify-send -a "$APP_NAME" -u critical -t 0 "$summary" "$message" \
            >/dev/null 2>&1 || true
    fi
}

die() {
    local summary=$1 message=${2:-}
    clear_progress
    notify_error "$summary" "$message"

    local dialog=$summary
    [[ -n "$message" ]] && dialog="$summary"$'\n'"$message"
    rofi -e "$dialog" >/dev/null 2>&1 || true

    printf '%s%s\n' "$summary" "${message:+: $message}" >&2
    exit 1
}

read_error() {
    local file=$1 text
    text=$(tr '\r\n' '  ' < "$file" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')
    printf '%s' "${text:0:240}"
}

escape_markup() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

for dep in bw rofi jq xdotool; do
    command -v "$dep" >/dev/null 2>&1 || die "Missing dependency: $dep"
done

type_text() {
    printf '%s' "$1" | xdotool type --clearmodifiers --delay 12 --file - \
        || die "Failed to type text with xdotool."
}

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/rofi-bitwarden.XXXXXX") \
    || die "Could not create temporary directory."
err_file="$tmpdir/stderr"

show_progress "Bitwarden" "Checking vault status…" 10
status_json=$(bw status 2>"$err_file")
if [[ $? -ne 0 ]]; then
    die "Could not get Bitwarden status." "$(read_error "$err_file")"
fi
status=$(jq -r '.status // empty' <<<"$status_json" 2>"$err_file")
if [[ $? -ne 0 ]]; then
    die "Could not parse Bitwarden status." "$(read_error "$err_file")"
fi

case "$status" in
    unlocked)
        ;;
    locked)
        unlock_error=""
        attempt=0
        while true; do
            attempt=$((attempt + 1))
            show_progress "Bitwarden" "Waiting for master password…" 15
            rofi_args=(-dmenu -password -p "Bitwarden master password")
            if [[ -n "$unlock_error" ]]; then
                mesg=$(printf '%s' "$unlock_error" | escape_markup)
                rofi_args+=(-mesg "$mesg")
            fi

            master_password=$(rofi "${rofi_args[@]}" </dev/null) || exit 0
            [[ -n "$master_password" ]] || exit 0

            show_progress "Bitwarden" "Unlocking vault…" 25
            if session=$(BW_PASSWORD="$master_password" \
                bw unlock --raw --passwordenv BW_PASSWORD 2>"$err_file") \
                && [[ -n "$session" ]]; then
                unset master_password
                export BW_SESSION="$session"
                unset session
                break
            fi

            unset master_password
            unlock_error=$(read_error "$err_file")
            [[ -n "$unlock_error" ]] || unlock_error="Could not unlock Bitwarden vault."
            clear_progress

            if (( attempt >= 3 )); then
                die "Could not unlock Bitwarden vault." "$unlock_error"
            fi
        done
        ;;
    unauthenticated)
        die "Not logged in to Bitwarden CLI. Run 'bw login' in a terminal first."
        ;;
    *)
        die "Unexpected Bitwarden status: '${status:-unknown}'."
        ;;
esac

show_progress "Bitwarden" "Loading vault items…" 55
items_json=$(bw list items 2>"$err_file")
if [[ $? -ne 0 ]]; then
    die "Could not fetch Bitwarden items." "$(read_error "$err_file")"
fi

show_progress "Bitwarden" "Preparing logins…" 80
login_items=$(jq -c '[.[] | select(.type == 1)]' <<<"$items_json" 2>"$err_file")
if [[ $? -ne 0 ]]; then
    die "Could not parse Bitwarden items." "$(read_error "$err_file")"
fi
unset items_json

if ! jq -e 'length > 0' >/dev/null <<<"$login_items"; then
    die "No login items found in Bitwarden vault."
fi

menu=$(jq -r '
    to_entries[]
    | ((.value.name // "Untitled") | gsub("[\r\n\t]"; " ")) as $name
    | ((.value.login.username // "") | gsub("[\r\n\t]"; " ")) as $user
    | if $user == "" then $name else "\($name) — \($user)" end
' <<<"$login_items")

clear_progress
selected_index=$(printf '%s\n' "$menu" \
    | rofi -dmenu -i -format i -no-custom -p "Bitwarden")
[[ "$selected_index" =~ ^[0-9]+$ ]] || exit 0

item_name=$(jq -r --argjson idx "$selected_index" \
    '((.[$idx].name // "Untitled") | gsub("[\r\n\t]"; " "))' <<<"$login_items")
username=$(jq -r --argjson idx "$selected_index" \
    '.[$idx].login.username // ""' <<<"$login_items")
password=$(jq -r --argjson idx "$selected_index" \
    '.[$idx].login.password // ""' <<<"$login_items")

action=$(printf '%s\n' "Username" "Password" "Username + Password" \
    | rofi -dmenu -i -no-custom -p "$item_name")
[[ -n "$action" ]] || exit 0

case "$action" in
    Username)
        [[ -n "$username" ]] || die "Selected item has no username."
        sleep 0.2
        type_text "$username"
        ;;
    Password)
        [[ -n "$password" ]] || die "Selected item has no password."
        sleep 0.2
        type_text "$password"
        ;;
    "Username + Password")
        [[ -n "$username" ]] || die "Selected item has no username."
        [[ -n "$password" ]] || die "Selected item has no password."
        sleep 0.2
        type_text "$username"
        sleep 0.05
        xdotool key --clearmodifiers Tab || die "Failed to press Tab with xdotool."
        type_text "$password"
        ;;
    *)
        exit 0
        ;;
esac
