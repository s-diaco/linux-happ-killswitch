#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>

#define CGROUP_PROCS_PATH "/sys/fs/cgroup/happonly.slice/happ-only-slice.service/cgroup.procs"

int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <program> [args...]\n", argv[0]);
        return 2;
    }

    uid_t ruid = getuid();
    gid_t rgid = getgid();

    /* Fail closed: join the delegated cgroup v2 slice before exec */
    int fd = open(CGROUP_PROCS_PATH, O_WRONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) {
        fprintf(stderr, "happ-only-exec: failed to open %s: %s (is happ-only-slice.service running?)\n",
                CGROUP_PROCS_PATH, strerror(errno));
        return 1;
    }
    const char pid_self[] = "0\n";
    ssize_t written = write(fd, pid_self, sizeof(pid_self) - 1);
    int write_err = errno;
    close(fd);
    if (written != (ssize_t)(sizeof(pid_self) - 1)) {
        fprintf(stderr, "happ-only-exec: failed to join cgroup %s: %s\n",
                CGROUP_PROCS_PATH, strerror(write_err));
        return 1;
    }

    /* Permanently drop back to the caller's exact UID and GID */
    if (setresgid(rgid, rgid, rgid) != 0) {
        perror("setresgid");
        return 1;
    }
    if (setresuid(ruid, ruid, ruid) != 0) {
        perror("setresuid");
        return 1;
    }

    /* Restore dumpable so xdg-document-portal can inspect /proc/<pid>/root */
    if (prctl(PR_SET_DUMPABLE, 1, 0, 0, 0) != 0) {
        perror("prctl(PR_SET_DUMPABLE)");
        return 1;
    }

    execvp(argv[1], &argv[1]);
    perror("execvp");
    return 127;
}
