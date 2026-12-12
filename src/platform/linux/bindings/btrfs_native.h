#define _GNU_SOURCE 1
#include <stddef.h>
#include <errno.h>
#include <sys/vfs.h>
#include <linux/magic.h>
#include <linux/btrfs.h>
#include <linux/btrfs_tree.h>
#include <btrfsutil.h>

enum {
    HV_BTRFS_IOC_FS_INFO = BTRFS_IOC_FS_INFO,
    HV_BTRFS_GET_SIZE = BLKGETSIZE64,
    HV_BTRFS_SB_FSID = offsetof(struct btrfs_super_block, fsid),
    HV_BTRFS_SB_BYTENR = offsetof(struct btrfs_super_block, bytenr),
    HV_BTRFS_SB_FLAGS = offsetof(struct btrfs_super_block, flags),
    HV_BTRFS_SB_MAGIC = offsetof(struct btrfs_super_block, magic),
    HV_BTRFS_SB_GENERATION = offsetof(struct btrfs_super_block, generation),
    HV_BTRFS_SB_NUM_DEVICES = offsetof(struct btrfs_super_block, num_devices),
    HV_BTRFS_SB_INCOMPAT = offsetof(struct btrfs_super_block, incompat_flags),
    HV_BTRFS_SB_CSUM_TYPE = offsetof(struct btrfs_super_block, csum_type),
    HV_BTRFS_SB_DEVID = offsetof(struct btrfs_super_block, dev_item.devid),
    HV_BTRFS_SB_DEV_UUID = offsetof(struct btrfs_super_block, dev_item.uuid),
    HV_BTRFS_SB_DEV_FSID = offsetof(struct btrfs_super_block, dev_item.fsid),
};
_Static_assert(sizeof(struct btrfs_super_block) == 4096, "Btrfs superblock layout");
