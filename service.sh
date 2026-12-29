#!/system/bin/sh
# Magisk only runs this stage. KernelSU and APatch also run boot-completed.sh.
# Both enter the same boot gate, even if the manager starts us from /.
moddir=${0%/*}
[ "$moddir" != "$0" ] || moddir=.
# shellcheck disable=SC1090
. "$moddir/boot-completed.sh"
