#!/usr/bin/env bash
# Script by https://github.com/anshifmonz

set -Eeuo pipefail
umask 077

PICKER_PID=''
ocr_output=''
SLURP_TIMEOUT=10
DEPS=(grim slurp magick tesseract wl-copy timeout hyprpicker rofi)

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
safe_kill() { [[ -n "${1:-}" ]] && kill "$1" 2>/dev/null || true; }
stop_picker() {
    safe_kill "$PICKER_PID"
    PICKER_PID=''
}
cleanup() {
    stop_picker
    [[ -z $ocr_output ]] || rm -f -- "$ocr_output"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ocr_output=$(mktemp "${TMPDIR:-/tmp}/myhypr-ocr.XXXXXXXX")

# Check dependencies
check_deps() {
    local missing_dependencies=()
    local dep
    for dep in "${DEPS[@]}"; do
        command -v "$dep" >/dev/null 2>&1 || missing_dependencies+=("$dep")
    done
    ((${#missing_dependencies[@]} == 0)) || \
        die "Missing dependencies: ${missing_dependencies[*]}"
}

check_deps

# Tesseract 4 and 5 print a counted list, optionally naming the data directory.
# Only allow individual model names and the script/ namespace.
languages=$(
    tesseract --list-langs 2>/dev/null | LC_ALL=C awk '
        { gsub(/^[[:space:]]+|[[:space:]]+$/, "") }
        /^List of available languages( in .*)? \([0-9]+\):$/ {
            remaining = substr($NF, 2) + 0
            next
        }
        remaining > 0 && /^(script\/)?[A-Za-z0-9_][A-Za-z0-9_.-]*$/ {
            remaining--
            if ($0 != "osd") print
        }
    ' | LC_ALL=C sort -u
) || die 'Failed to list Tesseract languages'
[[ -n $languages ]] || die 'No usable Tesseract recognition models found'

rofi_cmd() {
    rofi -dmenu -replace -config "$HOME/.config/rofi/config-ocr-lang.rasi" \
        -i -no-show-icons -l 3 -width 30 -p 'Select the OCR language'
}

OCR_LANGUAGE=$languages
if [[ $languages == *$'\n'* ]]; then
    OCR_LANGUAGE=$(rofi_cmd <<< "$languages") || exit 0
    [[ -n $OCR_LANGUAGE ]] || exit 0
    if [[ $OCR_LANGUAGE == *$'\n'* ]] || ! grep -Fxq -- "$OCR_LANGUAGE" <<< "$languages"; then
        die 'Invalid OCR language selected'
    fi
    sleep 0.5
fi

hyprpicker -r -z &
PICKER_PID=$!
sleep 0.1 || true

REGION=$(timeout "$SLURP_TIMEOUT" slurp -b '#00000080' -c '#888888ff' -w 1) || \
    die 'No region selected (timeout or cancelled)'
[[ -n $REGION ]] || die 'No region selected'
stop_picker

grim -g "$REGION" - \
    | magick - -colorspace Gray -normalize -contrast-stretch 2% \
        -sharpen 0x1.0 -resize 200% png:- \
    | tesseract - stdout -l "$OCR_LANGUAGE" --psm 6 \
        > "$ocr_output" \
    || die 'Failed to capture or process text'
[[ -s $ocr_output ]] || die 'OCR did not produce any text'
wl-copy < "$ocr_output" || die 'Failed to copy extracted text'
