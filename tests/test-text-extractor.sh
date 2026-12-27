#!/usr/bin/env bash
# shellcheck disable=SC2016
set -Eeuo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-ocr-test.XXXXXXXX")
FAKE_BIN="$TEST_ROOT/bin"

cleanup() {
    case $TEST_ROOT in
        "${TMPDIR:-/tmp}"/myhypr-ocr-test.*) rm -rf -- "$TEST_ROOT" ;;
    esac
}
trap cleanup EXIT
fail() { printf 'OCR test failed: %s\n' "$*" >&2; exit 1; }

export HOME="$TEST_ROOT/home" OCR_LOG="$TEST_ROOT/log"
mkdir -p -- "$FAKE_BIN" "$HOME" "$TEST_ROOT/tmp" "$OCR_LOG"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/hyprpicker"
printf '#!/usr/bin/env bash\ntouch "$OCR_LOG/selection"\nprintf "0,0 10x10\\n"\n' > "$FAKE_BIN/slurp"
printf '#!/usr/bin/env bash\nprintf "image bytes"\n' > "$FAKE_BIN/grim"
printf '#!/usr/bin/env bash\ncat\n' > "$FAKE_BIN/magick"
cat > "$FAKE_BIN/tesseract" <<'MOCK'
#!/usr/bin/env bash
if [[ $# == 1 && $1 == --list-langs ]]; then
    printf 'diagnostic\n' >&2
    printf '%s\n' "$OCR_LIST"
    exit "${OCR_LIST_STATUS:-0}"
fi
printf '%s\n' "$@" > "$OCR_LOG/args"
[[ $(cat) == 'image bytes' && ${OCR_TEST_FAIL:-0} == 0 ]] || exit 9
printf 'recognized text\n'
MOCK
cat > "$FAKE_BIN/rofi" <<'MOCK'
#!/usr/bin/env bash
cat > "$OCR_LOG/menu"
printf '%s\n' "${OCR_CHOICE:-}"
exit "${OCR_MENU_STATUS:-0}"
MOCK
printf '%s\n' '#!/usr/bin/env bash' 'cat > "$OCR_LOG/copy"' > "$FAKE_BIN/wl-copy"
printf '%s\n' '#!/usr/bin/env bash' 'printf "tesseract-data-eng\n"' > "$FAKE_BIN/pacman"
chmod +x -- "$FAKE_BIN"/*

extractor="$REPO_ROOT/dotfiles/.config/hypr/scripts/text-extractor.sh"
run_extractor() {
    local status=0
    rm -f -- "${OCR_LOG:?}"/*
    OCR_LIST="$1" TMPDIR="$TEST_ROOT/tmp" PATH="$FAKE_BIN:/usr/bin:/bin" \
        "$extractor" 2>"$OCR_LOG/error" || status=$?
    [[ $status == "$2" ]] || fail "expected exit $2, got $status"
    [[ $status == 0 ]] || grep -q '^Error: ' "$OCR_LOG/error" || fail 'missing error message'
    [[ $status == 0 || ! -e $OCR_LOG/copy ]] || fail 'failed OCR wrote to clipboard'
    [[ -z $(ls -A "$TEST_ROOT/tmp") ]] || fail 'temporary OCR output was left behind'
}

assert_extracted() {
    [[ $(<"$OCR_LOG/args") == $'-\nstdout\n-l\n'"$1"$'\n--psm\n6' ]] || \
        fail "expected OCR with $1"
    [[ $(<"$OCR_LOG/copy") == 'recognized text' ]] || fail 'OCR output was not copied'
}

assert_no_capture() {
    [[ ! -e $OCR_LOG/selection && ! -e $OCR_LOG/args && ! -e $OCR_LOG/copy ]] || \
        fail 'unexpected selection, OCR or clipboard write'
}

single=$'List of available languages (1):\nfra'
run_extractor "$single" 0
assert_extracted fra
[[ ! -e $OCR_LOG/menu ]] || fail 'single language prompted'

run_extractor $'List of available languages (3):\n osd \r\n\tchi_sim \r\nchi_sim\n' 0
assert_extracted chi_sim
[[ ! -e $OCR_LOG/menu ]] || fail 'duplicate or orientation model prompted'

multiple=$'notice\nList of available languages in "test data" (4):\nscript/Latin\nosd\npt-BR\nsrp_latn\nnotice'
OCR_CHOICE=script/Latin run_extractor "$multiple" 0
[[ $(<"$OCR_LOG/menu") == $'pt-BR\nscript/Latin\nsrp_latn' ]] || fail 'incorrect model list'
assert_extracted script/Latin

for list in '' 'diagnostic' 'List of available languages (0):' $'List of available languages (1):\nosd' \
    $'List of available languages (6):\nWarning: missing data\n--help\n../eng\nscript/../eng\neng+fra\nbad name'; do
    run_extractor "$list" 1
    assert_no_capture
    [[ ! -e $OCR_LOG/menu ]] || fail 'unusable list prompted'
done
OCR_LIST_STATUS=1 run_extractor "$single" 1
assert_no_capture

OCR_MENU_STATUS=1 OCR_CHOICE=pt-BR run_extractor "$multiple" 0
assert_no_capture
OCR_CHOICE='' run_extractor "$multiple" 0
assert_no_capture
for choice in eng osd --help script/../eng $'pt-BR\nsrp_latn'; do
    OCR_CHOICE="$choice" run_extractor "$multiple" 1
    assert_no_capture
done

OCR_TEST_FAIL=1 run_extractor "$single" 1
[[ -e $OCR_LOG/args ]] || fail 'OCR failure fixture did not reach extraction'

printf 'OCR selects installed recognition models and copies only successful output.\n'
