
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'USAGE'
Usage:
  extract-archive.sh -i SOURCE_DIR [-o OUTPUT_DIR]

Options:
  -i, --input     Directory containing archives made by create-archive.sh (required)
  -o, --output    Extraction directory (default: parent of SOURCE_DIR)
  -h, --help      Show this help

Supported formats:
  NAME.tar, NAME.tar.gz
  NAME.tar.part-aaaa, NAME.tar.part-aaab, ...
  NAME.tar.gz.part-aaaa, NAME.tar.gz.part-aaab, ...

All supported archives in SOURCE_DIR are extracted into OUTPUT_DIR.
Progress uses pv (if installed), otherwise GNU dd.
Files are extracted into a staging directory on the output filesystem.
On failure/interruption the staged files are removed; existing files are not
replaced. No archive data is stored in /tmp or reconstructed on disk.
USAGE
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

input=''
output=''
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
        -h|--help)
            usage
            exit 0
            ;;
        *) die "Unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$input" ]] || die "--input is required"
[[ -d "$input" ]] || die "Input must be an existing directory: $input"
input=$(realpath -e -- "$input")

if [[ -z "$output" ]]; then
    output=$(dirname -- "$input")
fi

# Discover archives before extracting anything.
shopt -s nullglob
whole=( "$input"/*.tar "$input"/*.tar.gz )
part_files=( "$input"/*.tar.part-* "$input"/*.tar.gz.part-* )
((${#whole[@]} + ${#part_files[@]} > 0)) || die "No supported archives in $input"

# Group split parts by their common archive filename.
declare -A seen=()
split_names=()
for part in "${part_files[@]}"; do
    [[ -f "$part" ]] || die "Not a regular file: $part"
    part_name=${part##*/}
    [[ "$part_name" =~ ^(.+\.tar(\.gz)?)\.part-([a-z]{4})$ ]] || \
        die "Invalid split part name: $part_name"
    archive_name=${BASH_REMATCH[1]}
    if [[ ! -v seen["$archive_name"] ]]; then
        seen["$archive_name"]=1
        split_names+=( "$archive_name" )
    fi
done

# GNU split -a 4 starts at 'aaaa' and increments alphabetically.
suffix_for_index() {
    local n=$1 i result='' alphabet=abcdefghijklmnopqrstuvwxyz
    for ((i = 0; i < 4; ++i)); do
        result="${alphabet:n%26:1}${result}"
        n=$((n / 26))
    done
    printf '%s' "$result"
}

# Check for a missing first/middle part before starting any extraction.
for archive_name in "${split_names[@]}"; do
    parts=( "$input/$archive_name.part-"* )
    for ((i = 0; i < ${#parts[@]}; ++i)); do
        suffix=${parts[i]##*.part-}
        expected=$(suffix_for_index "$i")
        [[ "$suffix" == "$expected" ]] || \
            die "Missing or misnamed part in $archive_name: expected .part-$expected, got .part-$suffix"
    done
    [[ ! -e "$input/$archive_name" ]] || \
        die "Both split and unsplit versions exist for $archive_name"
done

mkdir -p -- "$output"
output=$(realpath -e -- "$output")
printf 'Input: %s\nOutput: %s\n' "$input" "$output"

# Stage extracted files on the destination filesystem. If interrupted,
# nothing extracted is published and /tmp remains unused.
stage=$(mktemp -d -- "$output/.extract-archive.XXXXXXXX")
cleanup() {
    local status=$?
    trap - EXIT
    trap '' INT TERM  # Finish cleanup even if Ctrl+C is pressed again.
    if (( status != 0 )); then
        printf '\nExtraction aborted; removing incomplete extracted files.\n' >&2
    fi
    rm -rf -- "$stage"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

progress_stream() {
    local bytes=$1
    if command -v pv >/dev/null 2>&1; then
        pv -f -pterb -s "$bytes"
    else
        dd bs=4M iflag=fullblock status=progress
    fi
}

if ! command -v pv >/dev/null 2>&1; then
    printf 'Progress: bytes processed (install pv for a percentage)\n'
fi

for archive in "${whole[@]}"; do
    [[ -f "$archive" ]] || die "Not a regular file: $archive"
    bytes=$(stat -Lc '%s' -- "$archive")
    printf 'Extracting: %s (%s bytes)\n' "${archive##*/}" "$bytes"
    if [[ "$archive" == *.tar.gz ]]; then
        cat -- "$archive" | progress_stream "$bytes" | tar -xzf - -C "$stage"
    else
        cat -- "$archive" | progress_stream "$bytes" | tar -xf - -C "$stage"
    fi
done

for archive_name in "${split_names[@]}"; do
    parts=( "$input/$archive_name.part-"* )
    bytes=0
    for part in "${parts[@]}"; do
        part_size=$(stat -Lc '%s' -- "$part")
        bytes=$((bytes + part_size))
    done
    printf 'Extracting: %s (%d parts, %s bytes)\n' "$archive_name" "${#parts[@]}" "$bytes"
    if [[ "$archive_name" == *.tar.gz ]]; then
        cat -- "${parts[@]}" | progress_stream "$bytes" | tar -xzf - -C "$stage"
    else
        cat -- "${parts[@]}" | progress_stream "$bytes" | tar -xf - -C "$stage"
    fi
done

# Publish only on successful extraction. Each archive made by create-archive.sh
# has one top-level entry, so the move to the final path is an atomic rename.
shopt -s dotglob
entries=( "$stage"/* )
for entry in "${entries[@]}"; do
    dest="$output/${entry##*/}"
    if [[ -e "$dest" || -L "$dest" ]]; then
        die "Destination already exists (will not overwrite): $dest"
    fi
done
for entry in "${entries[@]}"; do
    mv -T -- "$entry" "$output/${entry##*/}"
done

printf 'Extraction complete: %s\n' "$output"
