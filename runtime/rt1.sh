#!/bin/sh
set -eu

out=$1
rt1="$PWD/rt1"
mkdir -p "$rt1"

# Unpack base-files first if present, then remaining Runtime 1 fixture .debs.
for deb in /in/debs/*.deb; do
    pkg=$(dpkg-deb -f "$deb" Package)
    if [ "$pkg" = "base-files" ]; then
        dpkg-deb -x "$deb" "$rt1"
    fi
done
for deb in /in/debs/*.deb; do
    pkg=$(dpkg-deb -f "$deb" Package)
    if [ "$pkg" != "base-files" ]; then
        dpkg-deb -x "$deb" "$rt1"
    fi
done

tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -cf "/out/$out" -C "$rt1" .
