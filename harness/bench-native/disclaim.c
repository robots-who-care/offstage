// disclaim: runs a command as its own "responsible process".
//
// A binary started from a terminal inherits the terminal as its responsible
// process, so the WebKit XPC services it starts are credited to the terminal
// and cannot be told apart from everything else the terminal runs. An app
// launched by LaunchServices is responsible for itself. This launcher gives
// the benchmark the same footing, using the private libsystem call
// responsibility_spawnattrs_setdisclaim (the one LaunchServices relies on).
//
// Usage: disclaim <command> [args...]   Exit status is the command's.

#include <dlfcn.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>

extern char **environ;

typedef int (*set_disclaim_fn)(posix_spawnattr_t *attributes, int disclaim);

int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "usage: disclaim <command> [args...]\n");
        return 2;
    }
    set_disclaim_fn set_disclaim =
        (set_disclaim_fn)dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    if (set_disclaim == NULL) {
        fprintf(stderr, "disclaim: responsibility_spawnattrs_setdisclaim is missing on this macOS\n");
        return 3;
    }

    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    set_disclaim(&attributes, 1);

    pid_t child;
    int spawn_error = posix_spawnp(&child, argv[1], NULL, &attributes, &argv[1], environ);
    posix_spawnattr_destroy(&attributes);
    if (spawn_error != 0) {
        fprintf(stderr, "disclaim: cannot start %s (error %d)\n", argv[1], spawn_error);
        return 4;
    }

    int status = 0;
    if (waitpid(child, &status, 0) < 0) {
        perror("disclaim: waitpid");
        return 5;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
