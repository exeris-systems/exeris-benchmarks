# Column order of `cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq`: loads host CPU 1 for 30 s. Reads only, changes no setting.
echo "host $(uname -n) at $(date -u +%FT%TZ) LANG=${LANG:-} LC_ALL=${LC_ALL:-}"
echo "names $(for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do f=${f#/sys/devices/system/cpu/cpu}; echo -n "${f%%/*} "; done)"
echo "siblings of cpu1: $(cat /sys/devices/system/cpu/cpu1/topology/thread_siblings_list)"
row() { cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq | tr "\n" " "; echo; }
for i in $(seq 10); do row; sleep 1; done
echo "load start cpu=1"
timeout 30 taskset -c 1 sh -c 'while :; do :; done' &
for i in $(seq 28); do row; sleep 1; done
echo "load end"; wait
