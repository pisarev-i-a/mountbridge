// SPDX-License-Identifier: GPL-3.0-or-later
/* MountBridge mb-foreground: starts the NTFS driver at normal priority.
 *
 * The NTFS service is a launchd Background job, and every process it starts
 * inherits PRIO_DARWIN_BG (priority 4, throttled disk I/O). On a busy Mac the
 * driver and its local NFS server then got almost no CPU time, stopped
 * answering, and every program reading the disk hung (the mounts are hard).
 * This launcher leaves the background band, restores normal disk I/O and
 * ignores SIGPIPE before it runs the driver.
 *
 * Usage: mb-foreground [--env NAME=VALUE]... PROGRAM [ARGS...]
 * --env is set after this program has started, so variables such as
 * DYLD_INSERT_LIBRARIES apply to PROGRAM only. */

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int i = 1;
    for (; i + 1 < argc && !strcmp(argv[i], "--env"); i += 2) {
        char *eq = strchr(argv[i + 1], '=');
        if (!eq || eq == argv[i + 1]) {
            fprintf(stderr, "mb-foreground: invalid --env %s\n", argv[i + 1]);
            return 2;
        }
        *eq = 0;
        if (setenv(argv[i + 1], eq + 1, 1) != 0) {
            perror("mb-foreground: setenv");
            return 2;
        }
    }
    if (i >= argc || argv[i][0] != '/') {
        fprintf(stderr, "Usage: mb-foreground [--env NAME=VALUE]... /PATH/TO/PROGRAM [ARGS...]\n");
        return 2;
    }
    /* Failures are reported but not fatal: the driver still works, only slower. */
    if (setpriority(PRIO_DARWIN_PROCESS, 0, 0) != 0)
        fprintf(stderr, "mb-foreground: setpriority: %s\n", strerror(errno));
    if (setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT) != 0)
        fprintf(stderr, "mb-foreground: setiopolicy_np: %s\n", strerror(errno));
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_DFL);
    execv(argv[i], argv + i);
    fprintf(stderr, "mb-foreground: %s: %s\n", argv[i], strerror(errno));
    return 127;
}
