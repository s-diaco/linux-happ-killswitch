#include <stdio.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <program> [args...]\n", argv[0]);
        return 2;
    }

    gid_t gid = getegid();
    if (setregid(gid, gid) != 0) {
        perror("setregid");
        return 1;
    }

    execvp(argv[1], &argv[1]);
    perror("execvp");
    return 127;
}
