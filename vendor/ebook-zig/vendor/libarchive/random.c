/* ebook-zig: archive_random.c opens /dev/urandom without including what
 * declares `open`. */
#include "config.h"
#include <fcntl.h>
#include "src/archive_random.c"
