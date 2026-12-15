#define _GNU_SOURCE 1

#include <stdio.h>
#include <curl/curl.h>
#include <stdlib.h>
#include <errno.h>
#include <sys/statvfs.h>
#include <sys/xattr.h>
#include <linux/loop.h>
#include <linux/openat2.h>