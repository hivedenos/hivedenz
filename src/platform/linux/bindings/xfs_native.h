#define _GNU_SOURCE 1

#include <sys/vfs.h>
#include <linux/magic.h>
#include <xfs/xfs.h> /* Provides the prerequisites and includes <xfs/xfs_fs.h>. */

enum { HV_XFS_IOC_FSGEOMETRY = XFS_IOC_FSGEOMETRY };
