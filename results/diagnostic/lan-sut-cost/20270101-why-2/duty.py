# duty.py <busy fraction> <seconds>: CPU-only load, one process per CPU, 10 ms period; ends by itself.
import os, sys, time
f, end = float(sys.argv[1]), time.monotonic() + float(sys.argv[2])
for cpu in range(1, os.cpu_count()):
    if os.fork() == 0: break
else: cpu = 0
os.sched_setaffinity(0, {cpu})
t = time.monotonic()
while t < end:
    while time.monotonic() < t + 0.01 * f: pass
    t += 0.01
    d = t - time.monotonic()
    if d > 0: time.sleep(d)
    else: t = time.monotonic()
