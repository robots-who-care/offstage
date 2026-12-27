"""Sums phys_footprint (MB) of the given pids from proc_pid_rusage, printing one number.

    python3 -I rusage_footprint.py <pid> [<pid> ...]

A fallback for when /usr/bin/footprint hangs (it needs a task port and wedged for a whole
session on 2026-12-17). Same ledger value footprint reports per process, but summed without
footprint's de-duplication of shared pages, so it is not interchangeable with footprint
numbers. Pids that have exited are skipped. Exits 1 if none could be read.
"""
import ctypes
import ctypes.util
import sys

RUSAGE_INFO_V2 = 2
FIELDS = ("ri_user_time ri_system_time ri_pkg_idle_wkups ri_interrupt_wkups ri_pageins ri_wired_size "
          "ri_resident_size ri_phys_footprint ri_proc_start_abstime ri_proc_exit_abstime "
          "ri_child_user_time ri_child_system_time ri_child_pkg_idle_wkups ri_child_interrupt_wkups "
          "ri_child_pageins ri_child_elapsed_abstime ri_diskio_bytesread ri_diskio_byteswritten").split()


class RusageInfoV2(ctypes.Structure):
    _fields_ = [("ri_uuid", ctypes.c_ubyte * 16)] + [(name, ctypes.c_uint64) for name in FIELDS]


def main(pids):
    libproc = ctypes.CDLL(ctypes.util.find_library("proc"))
    total = 0
    readable = 0
    for pid in pids:
        info = RusageInfoV2()
        if libproc.proc_pid_rusage(int(pid), RUSAGE_INFO_V2, ctypes.byref(info)) == 0:
            total += info.ri_phys_footprint
            readable += 1
    if not readable:
        sys.exit(1)
    print(total / 1048576)


if __name__ == "__main__":
    main(sys.argv[1:])
