#!/system/bin/sh
# Magisk install-time script. Runs in the installer's context.
# No module.prop "zygisk" flag exists: Magisk auto-discovers zygisk/<abi>.so.
SKIPUNZIP=0
TARGET_PACKAGE=VirtualDesktop.Android
TARGET_LABEL="untouched official APK"

if [ "$ARCH" != "arm64" ]; then
  abort "! VD-PicoEnhance only supports arm64."
fi

ui_print "- VD-PicoEnhance $MODVER"
ui_print "- target process: $TARGET_PACKAGE ($TARGET_LABEL)"
ui_print "- VD enhancements are enabled by default; existing hand_gesture.txt overrides are kept."
ui_print "- VD-only hand-mode startup support is enabled on the supported PICO firmware; APKs and global tracking stay unchanged."
ui_print "- System gesture suppression is controlled only by VD's Input-tab switch (default: off)."
ui_print "- Hand mesh is bundled and installed on first launch if missing."
ui_print "- SteamVR hand passthrough follows VD's own VR hand-passthrough setting."
ui_print "- PICO battery forwarding is enabled; install the PC battery patch with the unified installer."

zygisk_detected=0
if command -v magisk >/dev/null 2>&1; then
    if [ "$(magisk --sqlite "SELECT value FROM settings WHERE key='zygisk'" 2>/dev/null || true)" = "value=1" ]; then
        zygisk_detected=1
    fi
fi
if [ "$zygisk_detected" -eq 0 ]; then
    for zdir in /data/adb/modules /data/adb/modules_update; do
        for zmod in rezygisk zygisksu neozygisk zygisk_next; do
            if [ -d "$zdir/$zmod" ] && [ ! -e "$zdir/$zmod/disable" ] && [ ! -e "$zdir/$zmod/remove" ]; then
                zygisk_detected=1
                break 2
            fi
        done
    done
fi
if [ "$zygisk_detected" -eq 0 ]; then
    ui_print "- Note: Zygisk was not detected as enabled. Enable Zygisk in Magisk (or install ReZygisk / ZygiskNext) or this module will not load."
fi

# Restore legacy tracking state before Magisk replaces the old executable.
OLD_MODULE=/data/adb/modules/vdhs_zygisk
if [ -f "$OLD_MODULE/mixedvr.sh" ] && [ -d /data/adb/vdhs_mixedvr ]; then
    sh "$OLD_MODULE/mixedvr.sh" disable || abort "! Old tracking owner restore failed; recovery files retained."
fi

# Keep an explicitly saved VD-only capability choice on upgrade.
OLD=/data/adb/modules/vdhs_zygisk/vd-capability.txt
if [ -f "$OLD" ] && [ ! -L "$OLD" ] && [ "$MODPATH/vd-capability.txt" != "$OLD" ]; then
    cp "$OLD" "$MODPATH/vd-capability.txt" || abort "! Cannot preserve VD capability configuration."
fi

# Payload files must be readable when the module dir is opened before
# specialization; keep the standard Magisk ownership/mode.
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm_recursive "$MODPATH/payload" 0 0 0755 0644
set_perm "$MODPATH/zygisk/arm64-v8a.so" 0 0 0644
set_perm "$MODPATH/coldstart.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/mixedvr.sh" 0 0 0755
set_perm "$MODPATH/bin/vdhs-mixedvrd" 0 0 0755
