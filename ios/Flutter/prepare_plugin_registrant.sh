#!/bin/sh
set -efu

# Flutter passes --dart-define values to Xcode as comma-separated base64.
firebase_enabled=false
IFS=,
for encoded in ${DART_DEFINES:-}; do
    define=$(printf '%s' "$encoded" | /usr/bin/base64 -D)
    case "$define" in
        MARTEN_IOS_FIREBASE=true) firebase_enabled=true ;;
        MARTEN_IOS_FIREBASE=*) firebase_enabled=false ;;
    esac
done
unset IFS

if [ "$firebase_enabled" = true ]; then
    registrant=$(cat "$1")
else
    # Keep every other plugin in Flutter's generated order, including Workmanager.
    registrant=$(sed -e '/^#if __has_include(<firebase_/,/^#endif/d' \
        -e '/^[[:space:]]*\[FLTFirebase.*registerWithRegistrar:/d' "$1")
fi

if ! printf '%s\n' "$registrant" | cmp -s - "$2"; then
    printf '%s\n' "$registrant" > "$2"
fi
