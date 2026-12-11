// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

#include <stdint.h>

struct volume_info {
    uint64_t block_size, blocks, free_blocks, available, files, free_files;
};

#ifdef _WIN32
#include <windows.h>
#include <stdlib.h>

int guest_volume_info(HANDLE handle, struct volume_info *out) {
    DWORD length = GetFinalPathNameByHandleW(handle, NULL, 0, 0);
    if (!length) return -1;
    wchar_t *path = calloc(length + 1, sizeof(*path));
    wchar_t *root = calloc(length + 2, sizeof(*root));
    DWORD written = path ? GetFinalPathNameByHandleW(handle, path, length + 1, 0) : 0;
    DWORD sectors, sector_size, free_clusters, total_clusters;
    ULARGE_INTEGER available, total, free_bytes;
    int success = written && written <= length && root &&
        GetVolumePathNameW(path, root, length + 2) &&
        GetDiskFreeSpaceW(root, &sectors, &sector_size, &free_clusters, &total_clusters) &&
        GetDiskFreeSpaceExW(root, &available, &total, &free_bytes);
    free(root);
    free(path);
    if (!success || !sectors || !sector_size) return -1;
    uint64_t unit = (uint64_t)sectors * sector_size;
    *out = (struct volume_info){unit, total.QuadPart / unit, free_bytes.QuadPart / unit, available.QuadPart / unit, 0, 0};
    return 0;
}
#else
#include <sys/statvfs.h>

int guest_volume_info(int fd, struct volume_info *out) {
    struct statvfs stats;
    if (fstatvfs(fd, &stats)) return -1;
    *out = (struct volume_info){stats.f_frsize, stats.f_blocks, stats.f_bfree, stats.f_bavail, stats.f_files, stats.f_ffree};
    return 0;
}
#endif
