#include <sys/types.h>
#include <ext2fs/ext2fs.h>
#include <blkid/blkid.h>

/* Zig 0.17 mistranslates the macro argument named blk. This adapter does not use it. */
#undef EXT2FS_B2C
