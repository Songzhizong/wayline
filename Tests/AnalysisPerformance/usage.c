// Loaded only in the external sampler. No command lines or network endpoints are logged.
#include <libproc.h>
#include <sys/resource.h>
#include <stdint.h>
#include <string.h>

int child(int pid) {
    pid_t ids[16];
    int n = proc_listchildpids(pid, ids, sizeof(ids));
    for (int i = 0; i < n && i < 16; i++) {
        char name[128];
        if (proc_name(ids[i], name, sizeof(name)) > 0 && !strcmp(name, "WaylineCore")) return ids[i];
    }
    return -1;
}

int sample(int pid, uint64_t *out) {
    struct rusage_info_v6 info = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&info)) return -1;
    out[0] = info.ri_user_time + info.ri_system_time;
    out[1] = info.ri_resident_size;
    out[2] = info.ri_phys_footprint;
    out[3] = info.ri_diskio_byteswritten;
    out[4] = info.ri_interrupt_wkups;
    out[5] = info.ri_energy_nj;
    return 0;
}
