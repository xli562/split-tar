
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

BUFFER_SIZE="3G"

usage() {
    cat <<'USAGE'
Usage:
  create-archive.sh -i INPUT [-o OUTPUT_DIR] [--max-split-size SIZE] [--compress-level 0-9]

Options:
  -i, --input             File or directory to archive (required)
  -o, --output            Output directory (default: INPUT/../split-archive)
      --max-split-size    Maximum size of each part, e.g. 3500000000 or 3500M
                          (default: unlimited; a single archive)
      --compress-level    gzip  compression level: 0 (none) to 9 (maximum)
                          (default: 0)
  -h, --help              Show this help

Progress is shown using pv (if installed), otherwise GNU dd.
With pv, creation percentage is an estimate based on input size.

Uses a 1 GiB RAM buffer to decouple HDD reading from compression/writing.
Output is streamed; no archive data is stored in /tmp.
USAGE
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

input=''
output=''
max_size=''
level=0

while (($#)); do
    case "$1" in
        -i|--input)
            (($# >= 2)) || die "Missing value for $1"
            input=$2
            shift 2
            ;;
        -o|--output)
            (($# >= 2)) || die "Missing value for $1"
            output=$2
            shift 2
            ;;
        --max-split-size)
            (($# >= 2)) || die "Missing value for $1"
            max_size=$2
            shift 2
            ;;
        --compress-level)
            (($# >= 2)) || die "Missing value for $1"
            level=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (see --help)"
            ;;
    esac
done

[[ -n "$input" ]] || die "--input is required"
[[ "$level" =~ ^[0-9]$ ]] || die "--compress-level must be an integer from 0 to 9"
[[ -z "$max_size" || "$max_size" =~ ^[1-9][0-9]*[bKMGTPZEY]?$ ]] || \
    die "--max-split-size must be a positive integer with optional GNU split suffix (e.g. 3500M)"

command -v mbuffer >/dev/null 2>&1 || \
    die "mbuffer is required. Install it with: sudo apt install mbuffer"

input=$(realpath -e -- "$input") || die "Input does not exist"
[[ "$input" != '/' ]] || die "Archiving / directly is not supported"

name=$(basename -- "$input")
parent=$(dirname -- "$input")

if [[ -z "$output" ]]; then
    output="$parent/split-archive"
fi

mkdir -p -- "$output"
output=$(realpath -e -- "$output")

# Prevent the archive from including its own output.
if [[ -d "$input" && ( "$output" == "$input" || "$output" == "$input/"* ) ]]; then
    die "Output directory must not be inside the input directory"
fi

if [[ "$level" == 0 ]]; then
    archive_name="$name.tar"
else
    archive_name="$name.tar.gz"
fi

[[ ! -e "$output/$archive_name" ]] || \
    die "Archive already exists: $output/$archive_name"

shopt -s nullglob
existing_parts=( "$output/$archive_name.part-"* )
((${#existing_parts[@]} == 0)) || \
    die "Existing archive parts found for $archive_name in $output"

# Temporary archive data stays on the output filesystem, never /tmp.
stage=$(mktemp -d -- "$output/.create-archive.XXXXXXXX")
published=()

cleanup() {
    local status=$?
    trap - EXIT
    trap '' INT TERM

    if (( status != 0 )); then
        printf '\nCreation aborted; removing incomplete archive data.\n' >&2

        if ((${#published[@]})); then
            rm -f -- "${published[@]}"
        fi
    fi

    rm -rf -- "$stage"
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Progress measures the TAR stream as it is read from the HDD.
progress_stream() {
    if command -v pv >/dev/null 2>&1; then
        pv -f -pterb -s "$estimated_bytes"
    else
        dd bs=4M iflag=fullblock status=progress
    fi
}

# Approximate progress total (TAR headers and padding not included).
estimated_bytes=1

if command -v pv >/dev/null 2>&1; then
    estimated_bytes=$(du -sb -- "$input" | cut -f1)
    (( estimated_bytes > 0 )) || estimated_bytes=1
fi

printf 'Input: %s\n' "$input"
printf 'Output: %s\n' "$output"
printf 'Compression level: %s\n' "$level"
printf 'RAM buffer: %s\n' "$BUFFER_SIZE"

if [[ -n "$max_size" ]]; then
    printf 'Maximum part size: %s\n' "$max_size"
else
    printf 'Maximum part size: unlimited\n'
fi

if command -v pv >/dev/null 2>&1; then
    printf 'Progress: approximate input bytes read\n'
else
    printf 'Progress: bytes read (install pv for an approximate percentage)\n'
fi

# mbuffer decouples the HDD reader from downstream processing.
# -m: allocate an in-memory buffer
# -q: suppress mbuffer's progress display (pv handles this)
# -e: stop on errors
#
# No -t option: no file-backed buffer.

buffer_stream() {
    mbuffer -m "$BUFFER_SIZE" -q -e
}

if [[ -n "$max_size" ]]; then
    if [[ "$level" == 0 ]]; then
        tar -C "$parent" -cf - -- "$name" |
            progress_stream |
            buffer_stream |
            split -b "$max_size" -a 4 - "$stage/$archive_name.part-"
    else
        tar -C "$parent" -cf - -- "$name" |
            progress_stream |
            buffer_stream |
            pigz  -n "-$level" |
            split -b "$max_size" -a 4 - "$stage/$archive_name.part-"
    fi

    parts=( "$stage/$archive_name.part-"* )
    ((${#parts[@]} > 0)) || die "No archive parts were produced"

    for part in "${parts[@]}"; do
        dest="$output/${part##*/}"
        published+=( "$dest" )
        mv -- "$part" "$dest"
    done

    printf 'Created: %s/%s.part-*\n' "$output" "$archive_name"
else
    if [[ "$level" == 0 ]]; then
        tar -C "$parent" -cf - -- "$name" |
            progress_stream |
            buffer_stream > "$stage/$archive_name"
    else
        tar -C "$parent" -cf - -- "$name" |
            progress_stream |
            buffer_stream |
            pigz  -n "-$level" > "$stage/$archive_name"
    fi

    published+=( "$output/$archive_name" )
    mv -- "$stage/$archive_name" "$output/"

    printf 'Created: %s/%s\n' "$output" "$archive_name"
fi
