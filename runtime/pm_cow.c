/* SPDX-License-Identifier: MIT */
/*
 * libpm_cow.so: Lazy on-demand copy-up for unprivileged Gizlet OS user-namespace
 * OverlayFS containers (/pm/ports/...).
 *
 * Inside an unprivileged user namespace (uid_map "0 <uid> 1"), OverlayFS
 * delegates lower directory operations cleanly via a userns-owned directory
 * skeleton layer (lower-dirs), while lower package regular files remain owned
 * by unmapped host root:root. Linux's ovl_inode_permission / setattr checks
 * reject in-place writes and metadata changes on those unmapped lower inodes
 * with EACCES / EPERM.
 *
 * When injected via LD_PRELOAD, libpm_cow intercepts write/metadata libc calls
 * on the slow error path (only when the real call fails with EACCES/EPERM, or
 * before freopen to avoid closing stream on failure), atomically copies the
 * target regular file under /pm/ports/ using raw Linux syscalls into a sibling
 * hidden temp file, cleans up the temp file on any error (e.g. ENOSPC) so no
 * truncated file can ever shadow the original asset, atomically renames it into
 * place in OverlayFS upperdir, and retries the operation.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _LARGEFILE64_SOURCE
#define _LARGEFILE64_SOURCE
#endif

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <unistd.h>
#include <utime.h>

#define PM_PORTS_PREFIX "/pm/ports/"
#define PM_PORTS_PREFIX_LEN 10U
#define PM_LOCAL_ASSETS_PREFIX "/run/pm/local-assets/"
#define PM_LOCAL_ASSETS_PREFIX_LEN 21U
#define PM_COW_MAX_SYMLINKS 40
#define PM_COW_COPY_CHUNK (64U * 1024U)
#define PM_COW_STACK_CHUNK 8192U

static uint32_t g_cow_lock = 0;
static uint64_t g_cow_seq = 0;
static int g_active_lock_fd = -1;
static __thread int g_in_cow = 0;

/* Cached real libc function addresses resolved via dlsym(RTLD_NEXT, ...). */
static void *g_real_open = NULL;
static void *g_real_open64 = NULL;
static void *g_real_openat = NULL;
static void *g_real_openat64 = NULL;
static void *g_real_open_2 = NULL;
static void *g_real_open64_2 = NULL;
static void *g_real_openat_2 = NULL;
static void *g_real_openat64_2 = NULL;
static void *g_real_creat = NULL;
static void *g_real_creat64 = NULL;
static void *g_real_fopen = NULL;
static void *g_real_fopen64 = NULL;
static void *g_real_freopen = NULL;
static void *g_real_freopen64 = NULL;
static void *g_real_chmod = NULL;
static void *g_real_fchmodat = NULL;
static void *g_real_truncate = NULL;
static void *g_real_truncate64 = NULL;
static void *g_real_utimensat = NULL;
static void *g_real_utimes = NULL;
static void *g_real_utime = NULL;

static void *resolve_sym(void **slot, const char *name) {
    void *fn = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
    if (fn != NULL) {
        return fn;
    }
    int saved = errno;
    fn = dlsym(RTLD_NEXT, name);
    if (fn != NULL) {
        __atomic_store_n(slot, fn, __ATOMIC_RELEASE);
    }
    errno = saved;
    return fn;
}

#define RESOLVE_FN(fn_var, slot, name)                  \
    do {                                                \
        void *sym_ptr_ = resolve_sym(&(slot), (name));  \
        if (sym_ptr_ == NULL) {                         \
            errno = ENOSYS;                             \
            abort();                                    \
        }                                               \
        memcpy(&(fn_var), &sym_ptr_, sizeof(fn_var));   \
    } while (0)

static void cow_after_fork(void) {
    int saved = errno;
    int fd = __atomic_load_n(&g_active_lock_fd, __ATOMIC_RELAXED);
    if (fd >= 0) {
        (void)syscall(SYS_close, fd);
        __atomic_store_n(&g_active_lock_fd, -1, __ATOMIC_RELAXED);
    }
    __atomic_store_n(&g_cow_lock, 0, __ATOMIC_RELAXED);
    g_in_cow = 0;
    errno = saved;
}

__attribute__((constructor))
static void pm_cow_init(void) {
    int saved = errno;
    if (pthread_atfork(NULL, NULL, cow_after_fork) != 0) {
        abort();
    }
    (void)resolve_sym(&g_real_open, "open");
    (void)resolve_sym(&g_real_open64, "open64");
    (void)resolve_sym(&g_real_openat, "openat");
    (void)resolve_sym(&g_real_openat64, "openat64");
    (void)resolve_sym(&g_real_open_2, "__open_2");
    (void)resolve_sym(&g_real_open64_2, "__open64_2");
    (void)resolve_sym(&g_real_openat_2, "__openat_2");
    (void)resolve_sym(&g_real_openat64_2, "__openat64_2");
    (void)resolve_sym(&g_real_creat, "creat");
    (void)resolve_sym(&g_real_creat64, "creat64");
    (void)resolve_sym(&g_real_fopen, "fopen");
    (void)resolve_sym(&g_real_fopen64, "fopen64");
    (void)resolve_sym(&g_real_freopen, "freopen");
    (void)resolve_sym(&g_real_freopen64, "freopen64");
    (void)resolve_sym(&g_real_chmod, "chmod");
    (void)resolve_sym(&g_real_fchmodat, "fchmodat");
    (void)resolve_sym(&g_real_truncate, "truncate");
    (void)resolve_sym(&g_real_truncate64, "truncate64");
    (void)resolve_sym(&g_real_utimensat, "utimensat");
    (void)resolve_sym(&g_real_utimes, "utimes");
    (void)resolve_sym(&g_real_utime, "utime");
    errno = saved;
}

static void cow_lock(void) {
    for (;;) {
        uint32_t expected = 0;
        if (__atomic_compare_exchange_n(&g_cow_lock, &expected, 1, 0,
                                        __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            return;
        }
        (void)syscall(SYS_futex, &g_cow_lock, FUTEX_WAIT_PRIVATE, 1, NULL, NULL, 0);
    }
}

static void cow_unlock(void) {
    __atomic_store_n(&g_cow_lock, 0, __ATOMIC_RELEASE);
    (void)syscall(SYS_futex, &g_cow_lock, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
}

/* Raw Linux syscall wrappers (never invoke intercepted libc functions). */
static int raw_openat(int dfd, const char *path, int flags, mode_t mode) {
    return (int)syscall(SYS_openat, dfd, path, flags, (unsigned int)mode);
}

static int raw_close(int fd) {
    return (int)syscall(SYS_close, fd);
}

static ssize_t raw_read(int fd, void *buf, size_t n) {
    return (ssize_t)syscall(SYS_read, fd, buf, n);
}

static ssize_t raw_write(int fd, const void *buf, size_t n) {
    return (ssize_t)syscall(SYS_write, fd, buf, n);
}

static int raw_newfstatat(int dfd, const char *path, struct stat *st, int flags) {
    return (int)syscall(SYS_newfstatat, dfd, path, st, flags);
}

static int raw_statfs(const char *path, struct statfs *stfs) {
    return (int)syscall(SYS_statfs, path, stfs);
}

static ssize_t raw_readlinkat(int dfd, const char *path, char *buf, size_t sz) {
    return (ssize_t)syscall(SYS_readlinkat, dfd, path, buf, sz);
}

static long raw_getcwd(char *buf, size_t sz) {
    return syscall(SYS_getcwd, buf, sz);
}

static int raw_fchmod(int fd, mode_t mode) {
    return (int)syscall(SYS_fchmod, fd, (unsigned int)mode);
}

static int raw_utimensat(int dfd, const char *path, const struct timespec ts[2], int flags) {
    return (int)syscall(SYS_utimensat, dfd, path, ts, flags);
}

static int raw_renameat(int odfd, const char *op, int ndfd, const char *np) {
    return (int)syscall(SYS_renameat, odfd, op, ndfd, np);
}

static int raw_unlinkat(int dfd, const char *path, int flags) {
    return (int)syscall(SYS_unlinkat, dfd, path, flags);
}

static int raw_flock(int fd, int op) {
    for (;;) {
        int rc = (int)syscall(SYS_flock, fd, op);
        if (rc == 0) {
            return 0;
        }
        if (errno == EINTR) {
            continue;
        }
        return -1;
    }
}

static int cow_lock_enter(int *lock_fd_out) {
    cow_lock();
    int fd = raw_openat(AT_FDCWD, "/tmp/.pm-cow.lock",
                        O_CREAT | O_RDWR | O_CLOEXEC, 0666U);
    if (fd < 0) {
        int saved = errno;
        cow_unlock();
        errno = saved;
        return -1;
    }
    __atomic_store_n(&g_active_lock_fd, fd, __ATOMIC_RELEASE);
    if (raw_flock(fd, LOCK_EX) != 0) {
        int saved = errno;
        __atomic_store_n(&g_active_lock_fd, -1, __ATOMIC_RELEASE);
        (void)raw_close(fd);
        cow_unlock();
        errno = saved;
        return -1;
    }
    *lock_fd_out = fd;
    return 0;
}

static void cow_lock_exit(int lock_fd) {
    int saved = errno;
    __atomic_store_n(&g_active_lock_fd, -1, __ATOMIC_RELEASE);
    if (lock_fd >= 0) {
        (void)raw_flock(lock_fd, LOCK_UN);
        (void)raw_close(lock_fd);
    }
    cow_unlock();
    errno = saved;
}

static uid_t raw_geteuid(void) {
    return (uid_t)syscall(SYS_geteuid);
}

static gid_t raw_getegid(void) {
    return (gid_t)syscall(SYS_getegid);
}

static pid_t raw_getpid(void) {
    return (pid_t)syscall(SYS_getpid);
}

static void path_pop_component(char *buf, size_t *len) {
    size_t n = *len;
    while (n > 0 && buf[n - 1] != '/') {
        n--;
    }
    if (n > 0 && buf[n - 1] == '/') {
        n--;
    }
    buf[n] = '\0';
    *len = n;
}

static int resolve_base_dir(int dirfd, char *out, size_t out_sz) {
    if (dirfd == AT_FDCWD) {
        long rc = raw_getcwd(out, out_sz);
        if (rc <= 0 || out[0] != '/') {
            return -1;
        }
        size_t len = strlen(out);
        while (len > 1 && out[len - 1] == '/') {
            out[--len] = '\0';
        }
        return 0;
    }
    if (dirfd < 0) {
        errno = EBADF;
        return -1;
    }
    char proc_path[64];
    int n = snprintf(proc_path, sizeof(proc_path), "/proc/self/fd/%d", dirfd);
    if (n <= 0 || (size_t)n >= sizeof(proc_path)) {
        return -1;
    }
    ssize_t r = raw_readlinkat(AT_FDCWD, proc_path, out, out_sz - 1);
    if (r <= 0 || (size_t)r >= out_sz - 1 || out[0] != '/') {
        return -1;
    }
    out[r] = '\0';
    size_t len = (size_t)r;
    while (len > 1 && out[len - 1] == '/') {
        out[--len] = '\0';
    }
    return 0;
}

static int is_under_pm_ports(const char *resolved) {
    return strncmp(resolved, PM_PORTS_PREFIX, PM_PORTS_PREFIX_LEN) == 0 &&
           resolved[PM_PORTS_PREFIX_LEN] != '\0';
}

static int is_under_local_assets(const char *target) {
    if (strncmp(target, PM_LOCAL_ASSETS_PREFIX, PM_LOCAL_ASSETS_PREFIX_LEN) != 0 ||
        target[PM_LOCAL_ASSETS_PREFIX_LEN] == '\0') {
        return 0;
    }
    const char *p = target + PM_LOCAL_ASSETS_PREFIX_LEN;
    while (*p != '\0') {
        while (*p == '/') {
            p++;
        }
        if (*p == '\0') {
            break;
        }
        const char *seg = p;
        while (*p != '\0' && *p != '/') {
            p++;
        }
        if ((p - seg) == 2 && seg[0] == '.' && seg[1] == '.') {
            return 0;
        }
    }
    return 1;
}

/*
 * Resolves (dirfd, pathname) canonically without touching intercepted libc
 * wrappers, tracking symlink hops safely and keeping final-component symlink
 * semantics intact when follow_final == 0.
 *
 * When a final symlink under /pm/ports/ points into /run/pm/local-assets/
 * (the synthetic symlink view used for overlay-incompatible filesystems like
 * vfat/exfat), resolution stops at the logical /pm/ports/ path and sets
 * *is_local_fallback_out = 1 so cow_copy_up replaces the synthetic symlink
 * with a real writable upper file without touching the read-only backing mount.
 */
static int resolve_pm_target(int dirfd, const char *pathname, int follow_final,
                             char *out, size_t out_sz, int *is_local_fallback_out) {
    *is_local_fallback_out = 0;
    if (pathname == NULL || pathname[0] == '\0' || out_sz < PATH_MAX) {
        return -1;
    }
    size_t plen = strlen(pathname);
    if (plen >= PATH_MAX) {
        errno = ENAMETOOLONG;
        return -1;
    }

    char cur[PATH_MAX];
    char rem[PATH_MAX];
    size_t cur_len = 0;
    int has_trailing_slash = (plen > 1 && pathname[plen - 1] == '/');

    if (pathname[0] == '/') {
        cur[0] = '\0';
        cur_len = 0;
        memcpy(rem, pathname, plen + 1);
    } else {
        if (resolve_base_dir(dirfd, cur, sizeof(cur)) != 0) {
            return -1;
        }
        cur_len = strlen(cur);
        if (cur_len == 1 && cur[0] == '/') {
            cur[0] = '\0';
            cur_len = 0;
        }
        memcpy(rem, pathname, plen + 1);
    }

    int hops = 0;
    while (rem[0] != '\0') {
        size_t i = 0;
        while (rem[i] == '/') {
            i++;
        }
        if (rem[i] == '\0') {
            break;
        }
        size_t seg_start = i;
        while (rem[i] != '\0' && rem[i] != '/') {
            i++;
        }
        size_t seg_len = i - seg_start;
        char seg[NAME_MAX + 1];
        if (seg_len > NAME_MAX) {
            errno = ENAMETOOLONG;
            return -1;
        }
        memcpy(seg, rem + seg_start, seg_len);
        seg[seg_len] = '\0';

        size_t rest_idx = i;
        while (rem[rest_idx] == '/') {
            rest_idx++;
        }
        int is_last = (rem[rest_idx] == '\0');
        char rest[PATH_MAX];
        size_t rest_len = strlen(rem + rest_idx);
        if (rest_len >= sizeof(rest)) {
            errno = ENAMETOOLONG;
            return -1;
        }
        memcpy(rest, rem + rest_idx, rest_len + 1);
        memcpy(rem, rest, rest_len + 1);

        if (seg_len == 1 && seg[0] == '.') {
            continue;
        }
        if (seg_len == 2 && seg[0] == '.' && seg[1] == '.') {
            path_pop_component(cur, &cur_len);
            continue;
        }

        if (cur_len + 1 + seg_len >= sizeof(cur)) {
            errno = ENAMETOOLONG;
            return -1;
        }
        cur[cur_len++] = '/';
        memcpy(cur + cur_len, seg, seg_len);
        cur_len += seg_len;
        cur[cur_len] = '\0';

        if (!is_last || follow_final || has_trailing_slash) {
            struct stat st;
            if (raw_newfstatat(AT_FDCWD, cur, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
                S_ISLNK(st.st_mode)) {
                if (++hops > PM_COW_MAX_SYMLINKS) {
                    errno = ELOOP;
                    return -1;
                }
                char link_target[PATH_MAX];
                ssize_t tlen_signed = raw_readlinkat(AT_FDCWD, cur, link_target, sizeof(link_target) - 1);
                if (tlen_signed <= 0 || (size_t)tlen_signed >= sizeof(link_target) - 1) {
                    return -1;
                }
                size_t tlen = (size_t)tlen_signed;
                link_target[tlen] = '\0';

                if (is_last && follow_final && !has_trailing_slash &&
                    is_under_pm_ports(cur) && is_under_local_assets(link_target)) {
                    *is_local_fallback_out = 1;
                    break;
                }

                if (rest_len > 0) {
                    if (tlen + 1 + rest_len >= sizeof(rem)) {
                        errno = ENAMETOOLONG;
                        return -1;
                    }
                    memcpy(rem, link_target, tlen);
                    rem[tlen] = '/';
                    memcpy(rem + tlen + 1, rest, rest_len + 1);
                } else {
                    if (tlen >= sizeof(rem)) {
                        errno = ENAMETOOLONG;
                        return -1;
                    }
                    memcpy(rem, link_target, tlen + 1);
                }

                if (link_target[0] == '/') {
                    cur[0] = '\0';
                    cur_len = 0;
                } else {
                    path_pop_component(cur, &cur_len);
                }
            }
        }
    }

    if (cur_len == 0) {
        if (has_trailing_slash || pathname[0] == '/') {
            cur[0] = '/';
            cur[1] = '\0';
            cur_len = 1;
        } else {
            return -1;
        }
    }

    if (cur_len >= out_sz) {
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(out, cur, cur_len + 1);
    return 0;
}

static int format_temp_path(const char *parent_dir, size_t parent_len,
                            pid_t pid, uint64_t seq, char *out, size_t out_sz) {
    char suffix[64];
    int slen = snprintf(suffix, sizeof(suffix), "/.pm-cow.%d.%llu",
                        (int)pid, (unsigned long long)seq);
    if (slen <= 0 || (size_t)slen >= sizeof(suffix)) {
        return -1;
    }
    if (parent_len + (size_t)slen >= out_sz) {
        return -1;
    }
    memcpy(out, parent_dir, parent_len);
    memcpy(out + parent_len, suffix, (size_t)slen + 1);
    return 0;
}

static int copy_fd_contents(int src_fd, int dst_fd, uint64_t limit_bytes) {
    if (limit_bytes == 0) {
        return 0;
    }

    char stack_buf[PM_COW_STACK_CHUNK];
    void *buf = mmap(NULL, PM_COW_COPY_CHUNK, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    size_t buf_sz = PM_COW_COPY_CHUNK;
    int mapped = 1;
    if (buf == MAP_FAILED) {
        buf = stack_buf;
        buf_sz = sizeof(stack_buf);
        mapped = 0;
    }

    uint64_t remaining = limit_bytes;
    int rc = 0;
    while (remaining > 0) {
        size_t to_read = buf_sz;
        if ((uint64_t)to_read > remaining) {
            to_read = (size_t)remaining;
        }
        ssize_t nread = raw_read(src_fd, buf, to_read);
        if (nread < 0) {
            if (errno == EINTR) {
                continue;
            }
            rc = -1;
            break;
        }
        if (nread == 0) {
            break;
        }

        size_t off = 0;
        while (off < (size_t)nread) {
            ssize_t nwritten = raw_write(dst_fd, (const char *)buf + off, (size_t)nread - off);
            if (nwritten < 0) {
                if (errno == EINTR) {
                    continue;
                }
                rc = -1;
                break;
            }
            if (nwritten == 0) {
                errno = EIO;
                rc = -1;
                break;
            }
            off += (size_t)nwritten;
        }
        if (rc != 0) {
            break;
        }
        remaining -= (uint64_t)nread;
    }

    if (mapped) {
        int saved = errno;
        (void)munmap(buf, PM_COW_COPY_CHUNK);
        errno = saved;
    }
    return rc;
}

/*
 * Performs atomic copy-up for a lower regular file inside /pm/ports/.
 *
 * Returns:
 *   0  -> copied up (or already owned by current uid/gid); caller should retry
 *   1  -> not applicable (non-/pm/ports/, missing, non-regular, already mapped);
 *         caller should restore original errno and fail
 *  -1  -> copy-up attempted and failed (e.g. ENOSPC, EIO); errno holds error
 */
static int cow_copy_up(int dirfd, const char *pathname, int follow_final,
                       uint64_t max_copy_bytes) {
    if (g_in_cow) {
        return 1;
    }
    g_in_cow = 1;

    char resolved[PATH_MAX];
    int is_local_fallback = 0;
    if (resolve_pm_target(dirfd, pathname, follow_final, resolved, sizeof(resolved),
                          &is_local_fallback) != 0) {
        g_in_cow = 0;
        return 1;
    }
    if (!is_under_pm_ports(resolved)) {
        g_in_cow = 0;
        return 1;
    }

    const char *slash = strrchr(resolved, '/');
    if (slash == NULL || slash == resolved || slash[1] == '\0') {
        g_in_cow = 0;
        return 1;
    }
    size_t parent_len = (size_t)(slash - resolved);
    if (parent_len >= PATH_MAX) {
        errno = ENAMETOOLONG;
        g_in_cow = 0;
        return -1;
    }
    char parent_dir[PATH_MAX];
    memcpy(parent_dir, resolved, parent_len);
    parent_dir[parent_len] = '\0';

    uid_t my_uid = raw_geteuid();
    gid_t my_gid = raw_getegid();

    struct stat quick_st;
    if (raw_newfstatat(AT_FDCWD, resolved, &quick_st, AT_SYMLINK_NOFOLLOW) != 0) {
        g_in_cow = 0;
        return 1;
    }
    if (is_local_fallback) {
        if (!S_ISLNK(quick_st.st_mode)) {
            g_in_cow = 0;
            return 1;
        }
        struct stat target_st;
        if (raw_newfstatat(AT_FDCWD, resolved, &target_st, 0) != 0 ||
            !S_ISREG(target_st.st_mode)) {
            g_in_cow = 0;
            return 1;
        }
        struct statfs parent_stfs;
        if (raw_statfs(parent_dir, &parent_stfs) == 0 &&
            (parent_stfs.f_flags & ST_RDONLY) != 0) {
            errno = EROFS;
            g_in_cow = 0;
            return -1;
        }
    } else {
        if (!S_ISREG(quick_st.st_mode)) {
            g_in_cow = 0;
            return 1;
        }
        struct statfs quick_stfs;
        if (raw_statfs(resolved, &quick_stfs) == 0 && (quick_stfs.f_flags & ST_RDONLY) != 0) {
            errno = EROFS;
            g_in_cow = 0;
            return -1;
        }
        if (quick_st.st_uid == my_uid && quick_st.st_gid == my_gid) {
            g_in_cow = 0;
            return 1;
        }
    }

    int lock_fd = -1;
    if (cow_lock_enter(&lock_fd) != 0) {
        int saved = errno;
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    struct stat lstat_st;
    if (raw_newfstatat(AT_FDCWD, resolved, &lstat_st, AT_SYMLINK_NOFOLLOW) != 0) {
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        return 1;
    }
    struct stat st;
    char fallback_src[PATH_MAX];
    const char *copy_src_path = resolved;
    int src_open_flags = O_RDONLY | O_CLOEXEC;
    if (is_local_fallback) {
        if (S_ISREG(lstat_st.st_mode) && lstat_st.st_uid == my_uid && lstat_st.st_gid == my_gid) {
            /* Another thread/process already replaced the synthetic symlink while we waited. */
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 0;
        }
        if (!S_ISLNK(lstat_st.st_mode)) {
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 1;
        }
        ssize_t tlen = raw_readlinkat(AT_FDCWD, resolved, fallback_src, sizeof(fallback_src) - 1);
        if (tlen <= 0 || (size_t)tlen >= sizeof(fallback_src) - 1) {
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 1;
        }
        fallback_src[tlen] = '\0';
        if (!is_under_local_assets(fallback_src)) {
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 1;
        }
        if (raw_newfstatat(AT_FDCWD, fallback_src, &st, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(st.st_mode)) {
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 1;
        }
        copy_src_path = fallback_src;
        src_open_flags |= O_NOFOLLOW;
    } else {
        st = lstat_st;
        if (!S_ISREG(st.st_mode)) {
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 1;
        }
        if (st.st_uid == my_uid && st.st_gid == my_gid) {
            /* Another thread/process completed copy-up while we waited on the lock. */
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            return 0;
        }
    }

    uint64_t to_copy = (uint64_t)st.st_size;
    if (st.st_size < 0) {
        to_copy = 0;
    }
    if (max_copy_bytes < to_copy) {
        to_copy = max_copy_bytes;
    }

    int src_fd = -1;
    if (to_copy > 0) {
        src_fd = raw_openat(AT_FDCWD, copy_src_path, src_open_flags, 0);
        if (src_fd < 0) {
            int saved = errno;
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            errno = saved;
            return -1;
        }
    }

    char tmp_path[PATH_MAX + 64];
    int tmp_fd = -1;
    pid_t pid = raw_getpid();
    for (int attempt = 0; attempt < 32; attempt++) {
        uint64_t seq = __atomic_fetch_add(&g_cow_seq, 1, __ATOMIC_RELAXED) + 1;
        if (format_temp_path(parent_dir, parent_len, pid, seq, tmp_path, sizeof(tmp_path)) != 0) {
            if (src_fd >= 0) {
                (void)raw_close(src_fd);
            }
            cow_lock_exit(lock_fd);
            g_in_cow = 0;
            errno = ENAMETOOLONG;
            return -1;
        }
        tmp_fd = raw_openat(AT_FDCWD, tmp_path,
                            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC,
                            (st.st_mode & 0777U) | 0600U);
        if (tmp_fd >= 0 || errno != EEXIST) {
            break;
        }
    }
    if (tmp_fd < 0) {
        int saved = errno;
        if (src_fd >= 0) {
            (void)raw_close(src_fd);
        }
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    if (to_copy > 0 && copy_fd_contents(src_fd, tmp_fd, to_copy) != 0) {
        int saved = errno;
        (void)raw_close(src_fd);
        (void)raw_close(tmp_fd);
        (void)raw_unlinkat(AT_FDCWD, tmp_path, 0);
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    if (src_fd >= 0) {
        (void)raw_close(src_fd);
        src_fd = -1;
    }

    if (raw_fchmod(tmp_fd, st.st_mode & 0777U) != 0) {
        int saved = errno;
        (void)raw_close(tmp_fd);
        (void)raw_unlinkat(AT_FDCWD, tmp_path, 0);
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    if (to_copy > 0) {
        struct timespec times[2] = {st.st_atim, st.st_mtim};
        (void)raw_utimensat(tmp_fd, NULL, times, 0);
    }

    if (raw_close(tmp_fd) != 0 && errno != EINTR) {
        int saved = errno;
        (void)raw_unlinkat(AT_FDCWD, tmp_path, 0);
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    if (raw_renameat(AT_FDCWD, tmp_path, AT_FDCWD, resolved) != 0) {
        int saved = errno;
        (void)raw_unlinkat(AT_FDCWD, tmp_path, 0);
        cow_lock_exit(lock_fd);
        g_in_cow = 0;
        errno = saved;
        return -1;
    }

    cow_lock_exit(lock_fd);
    g_in_cow = 0;
    return 0;
}

static int open_flags_take_mode(int flags) {
    if ((flags & O_CREAT) != 0) {
        return 1;
    }
#ifdef O_TMPFILE
    if ((flags & O_TMPFILE) == O_TMPFILE) {
        return 1;
    }
#endif
    return 0;
}

static int is_open_write_attempt(int flags) {
#ifdef O_PATH
    if ((flags & O_PATH) != 0) {
        return 0;
    }
#endif
#ifdef O_TMPFILE
    if ((flags & O_TMPFILE) == O_TMPFILE) {
        return 0;
    }
#endif
    if ((flags & O_CREAT) != 0 && (flags & O_EXCL) != 0) {
        return 0;
    }
    return ((flags & O_ACCMODE) != O_RDONLY) || ((flags & O_TRUNC) != 0);
}

static uint64_t open_copy_limit(int flags) {
    if ((flags & O_TRUNC) != 0 && (flags & O_APPEND) == 0) {
        return 0;
    }
    return UINT64_MAX;
}

static int parse_fopen_write_mode(const char *mode, uint64_t *copy_limit_out) {
    if (mode == NULL || mode[0] == '\0') {
        return 0;
    }
    if (strchr(mode, 'x') != NULL) {
        return 0;
    }
    int has_w = strchr(mode, 'w') != NULL;
    int has_a = strchr(mode, 'a') != NULL;
    int has_plus = strchr(mode, '+') != NULL;
    if (!has_w && !has_a && !has_plus) {
        return 0;
    }
    *copy_limit_out = (has_w && !has_a) ? 0 : UINT64_MAX;
    return 1;
}

static int is_cow_write_errno(int err) {
    return err == EACCES || err == EROFS;
}

static int is_cow_meta_errno(int err) {
    return err == EACCES || err == EPERM || err == EROFS;
}

/* ---------- Intercepted libc open / fopen / metadata wrappers ---------- */

int open(const char *pathname, int flags, ...) {
    int (*real_fn)(const char *, int, ...);
    RESOLVE_FN(real_fn, g_real_open, "open");
    int has_mode = open_flags_take_mode(flags);
    mode_t mode = 0;
    if (has_mode) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
    }

    int fd = has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(flags)) {
        int saved = errno;
        int follow = (flags & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(AT_FDCWD, pathname, follow, open_copy_limit(flags));
        if (cow == 0) {
            return has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int open64(const char *pathname, int flags, ...) {
    int (*real_fn)(const char *, int, ...);
    RESOLVE_FN(real_fn, g_real_open64, "open64");
    int has_mode = open_flags_take_mode(flags);
    mode_t mode = 0;
    if (has_mode) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
    }

    int fd = has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(flags)) {
        int saved = errno;
        int follow = (flags & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(AT_FDCWD, pathname, follow, open_copy_limit(flags));
        if (cow == 0) {
            return has_mode ? real_fn(pathname, flags, mode) : real_fn(pathname, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int openat(int dirfd, const char *pathname, int flags, ...) {
    int (*real_fn)(int, const char *, int, ...);
    RESOLVE_FN(real_fn, g_real_openat, "openat");
    int has_mode = open_flags_take_mode(flags);
    mode_t mode = 0;
    if (has_mode) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
    }

    int fd = has_mode ? real_fn(dirfd, pathname, flags, mode) : real_fn(dirfd, pathname, flags);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(flags)) {
        int saved = errno;
        int follow = (flags & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, open_copy_limit(flags));
        if (cow == 0) {
            return has_mode ? real_fn(dirfd, pathname, flags, mode) : real_fn(dirfd, pathname, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int openat64(int dirfd, const char *pathname, int flags, ...) {
    int (*real_fn)(int, const char *, int, ...);
    RESOLVE_FN(real_fn, g_real_openat64, "openat64");
    int has_mode = open_flags_take_mode(flags);
    mode_t mode = 0;
    if (has_mode) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, unsigned int);
        va_end(ap);
    }

    int fd = has_mode ? real_fn(dirfd, pathname, flags, mode) : real_fn(dirfd, pathname, flags);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(flags)) {
        int saved = errno;
        int follow = (flags & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, open_copy_limit(flags));
        if (cow == 0) {
            return has_mode ? real_fn(dirfd, pathname, flags, mode) : real_fn(dirfd, pathname, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int __open_2(const char *pathname, int oflag) {
    int (*real_fn)(const char *, int);
    RESOLVE_FN(real_fn, g_real_open_2, "__open_2");
    int fd = real_fn(pathname, oflag);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(oflag)) {
        int saved = errno;
        int follow = (oflag & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(AT_FDCWD, pathname, follow, open_copy_limit(oflag));
        if (cow == 0) {
            return real_fn(pathname, oflag);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int __open64_2(const char *pathname, int oflag) {
    int (*real_fn)(const char *, int);
    RESOLVE_FN(real_fn, g_real_open64_2, "__open64_2");
    int fd = real_fn(pathname, oflag);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(oflag)) {
        int saved = errno;
        int follow = (oflag & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(AT_FDCWD, pathname, follow, open_copy_limit(oflag));
        if (cow == 0) {
            return real_fn(pathname, oflag);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int __openat_2(int dirfd, const char *pathname, int oflag) {
    int (*real_fn)(int, const char *, int);
    RESOLVE_FN(real_fn, g_real_openat_2, "__openat_2");
    int fd = real_fn(dirfd, pathname, oflag);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(oflag)) {
        int saved = errno;
        int follow = (oflag & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, open_copy_limit(oflag));
        if (cow == 0) {
            return real_fn(dirfd, pathname, oflag);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int __openat64_2(int dirfd, const char *pathname, int oflag) {
    int (*real_fn)(int, const char *, int);
    RESOLVE_FN(real_fn, g_real_openat64_2, "__openat64_2");
    int fd = real_fn(dirfd, pathname, oflag);
    if (fd < 0 && is_cow_write_errno(errno) && is_open_write_attempt(oflag)) {
        int saved = errno;
        int follow = (oflag & O_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, open_copy_limit(oflag));
        if (cow == 0) {
            return real_fn(dirfd, pathname, oflag);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int creat(const char *pathname, mode_t mode) {
    int (*real_fn)(const char *, mode_t);
    RESOLVE_FN(real_fn, g_real_creat, "creat");
    int fd = real_fn(pathname, mode);
    if (fd < 0 && is_cow_write_errno(errno)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, 0);
        if (cow == 0) {
            return real_fn(pathname, mode);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

int creat64(const char *pathname, mode_t mode) {
    int (*real_fn)(const char *, mode_t);
    RESOLVE_FN(real_fn, g_real_creat64, "creat64");
    int fd = real_fn(pathname, mode);
    if (fd < 0 && is_cow_write_errno(errno)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, 0);
        if (cow == 0) {
            return real_fn(pathname, mode);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fd;
}

FILE *fopen(const char *pathname, const char *mode) {
    FILE *(*real_fn)(const char *, const char *);
    RESOLVE_FN(real_fn, g_real_fopen, "fopen");
    FILE *fp = real_fn(pathname, mode);
    uint64_t limit = UINT64_MAX;
    if (fp == NULL && is_cow_write_errno(errno) && parse_fopen_write_mode(mode, &limit)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, limit);
        if (cow == 0) {
            return real_fn(pathname, mode);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fp;
}

FILE *fopen64(const char *pathname, const char *mode) {
    FILE *(*real_fn)(const char *, const char *);
    RESOLVE_FN(real_fn, g_real_fopen64, "fopen64");
    FILE *fp = real_fn(pathname, mode);
    uint64_t limit = UINT64_MAX;
    if (fp == NULL && is_cow_write_errno(errno) && parse_fopen_write_mode(mode, &limit)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, limit);
        if (cow == 0) {
            return real_fn(pathname, mode);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return fp;
}

/*
 * freopen() closes `stream` even on failure, so copy-up MUST happen before
 * calling real freopen() when `pathname` is a lower /pm/ports/ file.
 */
FILE *freopen(const char *pathname, const char *mode, FILE *stream) {
    FILE *(*real_fn)(const char *, const char *, FILE *);
    RESOLVE_FN(real_fn, g_real_freopen, "freopen");
    uint64_t limit = UINT64_MAX;
    if (pathname != NULL && parse_fopen_write_mode(mode, &limit)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, limit);
        if (cow < 0) {
            return NULL;
        }
        errno = saved;
    }
    return real_fn(pathname, mode, stream);
}

FILE *freopen64(const char *pathname, const char *mode, FILE *stream) {
    FILE *(*real_fn)(const char *, const char *, FILE *);
    RESOLVE_FN(real_fn, g_real_freopen64, "freopen64");
    uint64_t limit = UINT64_MAX;
    if (pathname != NULL && parse_fopen_write_mode(mode, &limit)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, limit);
        if (cow < 0) {
            return NULL;
        }
        errno = saved;
    }
    return real_fn(pathname, mode, stream);
}

int chmod(const char *pathname, mode_t mode) {
    int (*real_fn)(const char *, mode_t);
    RESOLVE_FN(real_fn, g_real_chmod, "chmod");
    int rc = real_fn(pathname, mode);
    if (rc < 0 && is_cow_meta_errno(errno)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, UINT64_MAX);
        if (cow == 0) {
            return real_fn(pathname, mode);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int fchmodat(int dirfd, const char *pathname, mode_t mode, int flags) {
    int (*real_fn)(int, const char *, mode_t, int);
    RESOLVE_FN(real_fn, g_real_fchmodat, "fchmodat");
    int rc = real_fn(dirfd, pathname, mode, flags);
    if (rc < 0 && is_cow_meta_errno(errno)) {
        int saved = errno;
        int follow = (flags & AT_SYMLINK_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, UINT64_MAX);
        if (cow == 0) {
            return real_fn(dirfd, pathname, mode, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int truncate(const char *pathname, off_t length) {
    int (*real_fn)(const char *, off_t);
    RESOLVE_FN(real_fn, g_real_truncate, "truncate");
    int rc = real_fn(pathname, length);
    if (rc < 0 && is_cow_write_errno(errno) && length >= 0) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, (uint64_t)length);
        if (cow == 0) {
            return real_fn(pathname, length);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int truncate64(const char *pathname, off64_t length) {
    int (*real_fn)(const char *, off64_t);
    RESOLVE_FN(real_fn, g_real_truncate64, "truncate64");
    int rc = real_fn(pathname, length);
    if (rc < 0 && is_cow_write_errno(errno) && length >= 0) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, pathname, 1, (uint64_t)length);
        if (cow == 0) {
            return real_fn(pathname, length);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int utimensat(int dirfd, const char *pathname, const struct timespec times[2], int flags) {
    int (*real_fn)(int, const char *, const struct timespec[2], int);
    RESOLVE_FN(real_fn, g_real_utimensat, "utimensat");
    int rc = real_fn(dirfd, pathname, times, flags);
    if (rc < 0 && is_cow_meta_errno(errno)) {
        int saved = errno;
        int follow = (flags & AT_SYMLINK_NOFOLLOW) ? 0 : 1;
        int cow = cow_copy_up(dirfd, pathname, follow, UINT64_MAX);
        if (cow == 0) {
            return real_fn(dirfd, pathname, times, flags);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int utimes(const char *filename, const struct timeval times[2]) {
    int (*real_fn)(const char *, const struct timeval[2]);
    RESOLVE_FN(real_fn, g_real_utimes, "utimes");
    int rc = real_fn(filename, times);
    if (rc < 0 && is_cow_meta_errno(errno)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, filename, 1, UINT64_MAX);
        if (cow == 0) {
            return real_fn(filename, times);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}

int utime(const char *filename, const struct utimbuf *times) {
    int (*real_fn)(const char *, const struct utimbuf *);
    RESOLVE_FN(real_fn, g_real_utime, "utime");
    int rc = real_fn(filename, times);
    if (rc < 0 && is_cow_meta_errno(errno)) {
        int saved = errno;
        int cow = cow_copy_up(AT_FDCWD, filename, 1, UINT64_MAX);
        if (cow == 0) {
            return real_fn(filename, times);
        }
        if (cow > 0) {
            errno = saved;
        }
    }
    return rc;
}
