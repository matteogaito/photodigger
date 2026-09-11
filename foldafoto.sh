#!/bin/bash

set -u

WORKDIR="$1"
DESTSHARE="$2"

DEFAULT_OWNER="matte"
DEFAULT_GROUP="multimedia-user"
DEFAULT_MODE="664"

if ! cd "$WORKDIR"; then
    echo "failed to enter in $WORKDIR"
    exit 2
fi

if ! command -v exiftool >/dev/null 2>&1; then
    echo "exiftool missing"
    exit 2
fi

HEIF_CONVERT="/usr/local/bin/heif-convert"

if [ ! -x "$HEIF_CONVERT" ]; then
    echo "heif-convert missing: $HEIF_CONVERT"
    exit 2
fi

mkdir -p archived


set_permissions()
{
    local file="$1"
    local destdir="$2"

    #
    # Prima scelta:
    # usa owner/group di un file già presente nella directory.
    #
    reference_file=$(find "$destdir" -maxdepth 1 -type f -print -quit 2>/dev/null)

    if [ -n "${reference_file:-}" ]; then
        chown --reference="$reference_file" "$file"
        chmod --reference="$reference_file" "$file"
        return
    fi

    #
    # Se la directory è vuota, eredita owner/group dalla directory.
    #
    owner=$(stat -c '%U' "$destdir")
    group=$(stat -c '%G' "$destdir")

    if [ "$owner" = "UNKNOWN" ] || [ -z "$owner" ]; then
        owner="$DEFAULT_OWNER"
    fi

    if [ "$group" = "UNKNOWN" ] || [ -z "$group" ]; then
        group="$DEFAULT_GROUP"
    fi

    chown "$owner:$group" "$file"
    chmod "$DEFAULT_MODE" "$file"
}


find . -maxdepth 1 -type f \
    \( -iname "*.jpg" -o -iname "*.jpeg" -o -iname "*.heic" \) \
    -print0 |
while IFS= read -r -d '' foto; do

    DATEBITS=(
        $(exiftool -CreateDate -FileModifyDate -DateTimeOriginal "$foto" \
            | awk -F: '{ print $2 ":" $3 ":" $4 ":" $5 ":" $6 }' \
            | sed 's/+[0-9]*//' \
            | sort \
            | grep -v '^1970:' \
            | cut -d: -f1-6 \
            | tr ':' ' ' \
            | head -1)
    )

    YR="${DATEBITS[0]}"
    MO="${DATEBITS[1]}"

    DESTDAY="${YR}/${MO}"
    DESTDIR="${DESTSHARE%/}/${DESTDAY}"

    mkdir -p "$DESTDIR"

    extension="${foto##*.}"
    filename="$(basename "${foto%.*}")"

    if [[ "${extension,,}" == "heic" ]]; then

        destfile="${DESTDIR}/${filename}.jpg"

        echo "Converting: $foto -> $destfile"

        if "$HEIF_CONVERT" "$foto" "$destfile"; then

            set_permissions "$destfile" "$DESTDIR"

            mv -v "$foto" archived/

        else
            echo "ERROR: conversion failed for $foto" >&2
            rm -f "$destfile"
        fi

    else

        destfile="${DESTDIR}/$(basename "$foto")"

        echo "Copying: $foto -> $destfile"

        if cp "$foto" "$destfile"; then

            set_permissions "$destfile" "$DESTDIR"

            mv -v "$foto" archived/

        else
            echo "ERROR: copy failed for $foto" >&2
            rm -f "$destfile"
        fi

    fi

done
