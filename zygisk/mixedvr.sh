#!/system/bin/sh
# Recover the tracking state left by older vdhs_zygisk installations.
MODDIR=${0%/*}
ROOT=/data/adb/vdhs_mixedvr
BIN="$MODDIR/bin/vdhs-mixedvrd"

die() { echo "vdhs-mixedvr: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "root required"
[ "$#" = 1 ] || die "usage: mixedvr.sh stop|disable|restore|status"
[ -x "$BIN" ] || die "companion executable missing"

running() {
    [ -f "$ROOT/pid" ] || return 1
    PID=$(cat "$ROOT/pid")
    case "$PID" in ''|*[!0-9]*) return 1 ;; esac
    [ "$(readlink "/proc/$PID/exe" 2>/dev/null)" = "$BIN" ]
}

stop_helper() {
    if running; then
        kill -TERM "$PID" || return 1
        count=0
        while running; do
            count=$((count + 1))
            [ "$count" -lt 20 ] || { echo "helper did not stop; baseline retained" >&2; return 1; }
            sleep 1
        done
    fi
    rm -f "$ROOT/pid"
    "$BIN" --restore 9>&-
}

# Keep this separate from the native worker and supervisor locks.
case "$1" in
    stop|disable|restore)
        umask 077
        mkdir -p "$ROOT" || die "cannot open recovery state"
        exec 9>>"$ROOT/manage.lock" || die "cannot open management lock"
        flock 3 3>&9 || die "cannot lock management operation"
        ;;
esac

case "$1" in
    stop) stop_helper || die "recovery failed; baseline journal retained" ;;
    disable)
        mkdir -p "$ROOT" || die "cannot save disable choice"
        chmod 0700 "$ROOT"
        umask 077
        printf '0\n' >"$ROOT/requested" || die "cannot save disable choice"
        rm -f "$ROOT/enabled"
        stop_helper || die "recovery failed; baseline journal retained"
        ;;
    restore)
        running && die "stop the companion before independent restore"
        "$BIN" --restore 9>&- || die "recovery failed; baseline journal retained"
        ;;
    status)
        if running; then
            echo "running pid=$PID"
            [ -f "$ROOT/baseline" ] && echo "recovery journal present"
            :
        else
            "$BIN" --status || die "status read failed"
        fi
        ;;
    *) die "unknown operation" ;;
esac
case "$1" in stop|disable|restore) exec 9>&- ;; esac
