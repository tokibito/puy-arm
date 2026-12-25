#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    char *copy = strdup(argv[argc - 1]);
    printf("Hello from C, %d arguments, last: %s\n", argc, copy);
    free(copy);
    return 7;
}
