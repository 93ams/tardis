//! Virtual filesystem with a crash-consistency model (plan §6).
//!
//! Storage is a fixed pool of 4 KiB pages shared copy-on-write between each
//! inode's `cur` view (page cache, what reads observe) and `dur` view (media,
//! what survives power loss). Namespace operations are applied to the
//! `cur_dentries` table immediately and appended to an ordered metadata
//! journal; they reach `dur_dentries` when the journal commits.
//!
//! The VFS is independent of `std.Io`: it has its own error set and is unit
//! tested on its own. `Sim.zig` maps it onto the `std.Io` VTable.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");

pub const page_bytes = 4096;
pub const sector_bytes = 512;
const sectors_per_page = page_bytes / sector_bytes;
pub const name_bytes_max = 96;
pub const path_bytes_max = 1024;
/// Symlinks followed per path resolution before `error.SymLinkLoop` (Linux: 40).
pub const symlink_hops_max = 40;

pub const Persona = enum {
    linux_ext4,
    linux_xfs,
    windows_ntfs,
    posix_strict,
    /// Case-insensitive, case-preserving; no `auto_da_alloc`. Assumes `fsync`
    /// is durable (see plan section 6.4 on `F_FULLFSYNC`).
    macos_apfs,
    /// Copy-on-write: no torn sectors; a rename is ordered after the data
    /// written before it (transaction groups commit in order).
    freebsd_zfs,

    /// Names compare without case: ASCII and Latin-1 letters (`É` is `é`).
    pub fn caseInsensitive(p: Persona) bool {
        return p == .windows_ntfs or p == .macos_apfs;
    }
    /// Win32 name rules: a component's trailing dots and spaces, and a
    /// `::$DATA` suffix (the default stream), are dropped (`win32Name`), and
    /// a long name also answers to its 8.3 short name (`shortName`).
    pub fn win32Names(p: Persona) bool {
        return p == .windows_ntfs;
    }
    /// Composed and decomposed spellings name the same file (`é` as U+00E9
    /// or as `e` U+0301), for the Latin-1 letters (`NameIterator`).
    pub fn normalizationInsensitive(p: Persona) bool {
        return p == .macos_apfs;
    }
    /// `rename` of something that is not a directory onto a directory:
    /// the BSD kernels (XNU, FreeBSD) compare the two kinds first and
    /// answer `IsDir`; Linux first finds that the destination holds the
    /// source and answers `DirNotEmpty`.
    pub fn renameComparesKindsFirst(p: Persona) bool {
        return p == .macos_apfs or p == .freebsd_zfs;
    }
    /// Whether an open that asks for a lock (`OpenFileOptions.lock`) has it
    /// before it truncates: the BSD kernels take it inside the open
    /// (`O_EXLOCK`). On Linux and Windows the lock is a call after the
    /// open, and a create that is then refused the lock, or waits for it,
    /// has emptied the file already.
    pub fn locksInOpen(p: Persona) bool {
        return p == .macos_apfs or p == .freebsd_zfs;
    }
    pub fn backslashSeparator(p: Persona) bool {
        return p == .windows_ntfs;
    }
    /// Byte-range locks are mandatory (`LockFileEx`): I/O through another
    /// handle fails while one holds an exclusive lock. An open handle by
    /// itself refuses little: Zig's std opens every file and directory
    /// sharing read, write and delete, and deletes and renames with POSIX
    /// semantics where NTFS has them (Windows 10 1809 and later; std asks
    /// for a flag that needs 1809 and falls back to the old calls before
    /// it, and on FAT), so a file or directory that is open can be deleted,
    /// renamed and renamed over, as on POSIX. What NTFS still refuses: a
    /// directory with something open below it is not renamed
    /// (`renameRefusedOpenBelow`), and nothing is made in a directory
    /// deleted while open (`FileBusy`, where POSIX says `FileNotFound`).
    /// Checked on Windows 11, and by the differential test, which holds
    /// handles.
    pub fn mandatoryLocks(p: Persona) bool {
        return p == .windows_ntfs;
    }
    /// `fsync` of a file can commit the whole metadata journal: always, or
    /// under the condition of `syncNeedsOwnChange`.
    pub fn fileSyncCommitsJournal(p: Persona) bool {
        return p != .posix_strict;
    }
    /// `fsync` of a file commits the journal only when the file has
    /// changed since the last commit of the whole journal: a write, a
    /// change of length, a change to one of its names. An `fsync` of any
    /// other file commits nothing but that file's data, even data written
    /// before that commit and still unsynced. Seen on ext4 and XFS
    /// (`docs/power-cut.md`).
    pub fn syncNeedsOwnChange(p: Persona) bool {
        return p == .linux_ext4 or p == .linux_xfs;
    }
    /// The same condition for the `fsync` of a directory, where the change
    /// is to one of its entries. Not ext4, where a directory's `fsync`
    /// commits the journal whatever the directory is. Both seen.
    pub fn dirSyncNeedsOwnChange(p: Persona) bool {
        return p == .linux_xfs;
    }
    /// Where `syncNeedsOwnChange` holds: how long after the first change
    /// since the last commit the filesystem commits by itself. A change
    /// older than that is no longer the file's own waiting change, so the
    /// file's `fsync` commits nothing else. Five seconds seen on ext4
    /// (`docs/power-cut.md`, the default `commit=5`). XFS's thirty is its
    /// periodic log work: seen not to have come after 7 seconds, and to
    /// have come after 35. The model takes this
    /// commit to end the file's claim only: what it wrote out stays lost
    /// to a power cut in the model until an `fsync` of something those
    /// changes name commits them (`Vfs.timed_len`).
    pub fn commitIntervalNs(p: Persona) ?u64 {
        return switch (p) {
            .linux_ext4 => 5 * std.time.ns_per_s,
            .linux_xfs => 30 * std.time.ns_per_s,
            else => null,
        };
    }
    /// Where `syncNeedsOwnChange` holds: the tick of the clock a file's
    /// time of modification is taken from. A write inside a file's length
    /// changes nothing in its inode but that time, so one made in the tick
    /// of the file's last change is no change of the file's own, and its
    /// `fsync` commits nothing else. Not seen: on the ext4 that was run a
    /// commit took five ticks, so no write could follow one within a tick
    /// (`docs/power-cut.md`, row 4o). Inferred from rows 4j and 4k, and
    /// taken because it loses more. Ten milliseconds is the longest tick
    /// of a common kernel (`HZ=100`).
    pub fn clockTickNs(p: Persona) ?u64 {
        return if (p.syncNeedsOwnChange()) 10 * std.time.ns_per_ms else null;
    }
    /// An `fdatasync` of a file whose names have changed commits the
    /// journal, as its `fsync` does; on ext4 it does not. Both seen
    /// (`docs/power-cut.md`, row 4l). The model takes it for a commit that
    /// may have been: nobody can rely on it, nor on the file's change
    /// waiting still for the next `fsync` to carry others along.
    pub fn dataSyncMayCommit(p: Persona) bool {
        return p == .linux_xfs;
    }
    /// A rename over an existing file that a crash keeps has kept the
    /// source's data: ZFS, whose changes reach the disk in their order.
    pub fn renameFlushesData(p: Persona) bool {
        return p == .freebsd_zfs;
    }
    /// ext4 `auto_da_alloc`: a rename over an existing file starts to write
    /// the source's data and does not wait for it. The journal can commit
    /// the file's new length with the rename before the data is there, so
    /// the file is not found empty, and can be found full of zeros. Seen on
    /// ext4 (`docs/power-cut.md`).
    pub fn renameFlushesLength(p: Persona) bool {
        return p == .linux_ext4;
    }
    /// XFS writes a file's unsynced data out at every change of its length,
    /// and when a file that was cut short is closed. A crash can then find
    /// that version though the file was written again since. A file set to
    /// the length it has counts as cut short, a new one that is still
    /// empty does not. ext4 does so only at the close of a file that was
    /// emptied, and at a rename over another. Seen on both
    /// (`docs/power-cut.md`).
    pub fn resizeStartsWrite(p: Persona) bool {
        return p == .linux_xfs;
    }
    /// A file can share its blocks with another (`Vfs.clone`: Linux's
    /// `FICLONE`, macOS's `clonefile`). XFS (made with `reflink=1`, the
    /// default since xfsprogs 5.1) and APFS can; ext4 and NTFS cannot, and
    /// ZFS on FreeBSD has no such call (it clones blocks inside
    /// `copy_file_range`). A device can say otherwise (`DeviceOptions`).
    pub fn reflinks(p: Persona) bool {
        return p == .linux_xfs or p == .macos_apfs;
    }
    /// Unsynced data survives a power loss all-or-nothing per file.
    pub fn atomicWrites(p: Persona) bool {
        return p == .freebsd_zfs;
    }
    pub fn journalPrefixOnCrash(p: Persona) bool {
        return p != .posix_strict;
    }
};

/// Pages per chunk of the page pool (256 KiB).
const chunk_pages = 64;
const chunk_bytes = chunk_pages * page_bytes;

pub const Limits = struct {
    pages_max: u32 = 2048,
    file_pages_max: u32 = 256,
    inodes_max: u32 = 256,
    dentries_max: u32 = 1024,
    journal_max: u32 = 256,
    handles_max: u32 = 128,
};

/// Resource limits of the system the code runs on, set by a test
/// (`Env.setResourceLimits`, revision 189): a disk that is full, a table of
/// inodes that is, a process at its limit of open files, a path through
/// too many links. They are below `Limits`, which bound the simulation
/// itself: an operation refused by one of these fails as it does on the
/// real system and is not reported as a limit of the simulation. Null: no
/// limit but the simulation's own.
pub const ResourceLimits = struct {
    /// Pages of 4 KiB the filesystem's files may hold (`NoSpaceLeft`,
    /// `ENOSPC`): the pages of every file that has a name or is open, as
    /// they are now, a page two clones share counted once and a hole not
    /// at all. A symbolic link's target takes one.
    disk_pages: ?u32 = null,
    /// Files, directories and links the filesystem may hold, the root
    /// counted, and a deleted file until its last handle is closed
    /// (`NoSpaceLeft`: a filesystem out of inodes answers `ENOSPC` too).
    files: ?u32 = null,
    /// Files and directories open at once (`ProcessFdQuotaExceeded`,
    /// `EMFILE`), and with them whatever else the node holds a descriptor
    /// for (`ResourceHook.others`: its sockets and pipe ends).
    open_files: ?u32 = null,
    /// Symbolic links followed in one path (`SymLinkLoop`, `ELOOP`); the
    /// model's own bound is `symlink_hops_max`, Linux's 40. 0 refuses any
    /// path through a link.
    symlink_hops: ?u8 = null,
    /// System-call mode: `inotify` watches on the node (`ENOSPC`), as
    /// `fs.inotify.max_user_watches` limits them.
    watches: ?u32 = null,
    /// System-call mode: events an `inotify` instance holds unread, as
    /// `fs.inotify.max_queued_events` (16,384, and no more here): those
    /// past them are lost, and one `IN_Q_OVERFLOW` says so.
    watch_events: ?u32 = null,
};

/// Which of `ResourceLimits` an operation failed on.
pub const ResourceKind = enum { disk_pages, files, open_files, symlink_hops, watches, watch_events };

/// A change of names, told as it happens (`Vfs.notify`).
pub const NameChange = struct {
    /// `linked`: another name for a file. `gone`: its last name and its
    /// last handle are (told by `removed` alone when the name was the last
    /// of the two).
    what: enum { made, linked, removed, moved, gone },
    ino: InodeId,
    parent: InodeId = root_inode,
    name: []const u8 = "",
    new_parent: InodeId = root_inode,
    new_name: []const u8 = "",
    /// What a rename replaces.
    victim: ?InodeId = null,
    /// The slot of the name that goes: the one removed, or the victim's.
    entry: u32 = no_entry,
};

pub const NotifyHook = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, v: *Vfs, change: NameChange) void };

/// No slot of a name (`Handle.entry`).
pub const no_entry = std.math.maxInt(u32);

/// Told when an operation fails on a resource limit the test set.
pub const ResourceHook = struct {
    ctx: *anyopaque,
    /// `max`: the limit that refused. `device`: the device whose own
    /// limit it is (`DeviceOptions`), 0 for the node's.
    f: *const fn (ctx: *anyopaque, v: *const Vfs, kind: ResourceKind, max: u64, device: u8) void,
    /// What the node has open that is not a file or a directory, counted
    /// with them against `ResourceLimits.open_files`.
    /// Below zero when handles of this filesystem are nobody's open
    /// file (one that is only in a message on its way).
    others: ?*const fn (ctx: *anyopaque, v: *const Vfs) i64 = null,
};

pub const Error = error{
    FileNotFound,
    PathAlreadyExists,
    NotDir,
    IsDir,
    DirNotEmpty,
    NoSpaceLeft,
    FileTooBig,
    NameTooLong,
    BadPathName,
    FileBusy,
    AccessDenied,
    SystemResources,
    ProcessFdQuotaExceeded,
    InvalidHandle,
    NotOpenForReading,
    NotOpenForWriting,
    SymLinkLoop,
    NotLink,
    PermissionDenied,
    /// A rename, a hard link or a clone from one device to another
    /// (`EXDEV`, revision 187).
    CrossDevice,
    /// A hard link or a clone on a device that has none (`EOPNOTSUPP`).
    OperationUnsupported,
};

/// A file's lock of a program that is not in the test.
pub const OuterLock = struct { ino: InodeId, exclusive: bool, until_ns: u64 };
pub const outer_max = 8;

/// The most devices one filesystem tree is made of: the root's, and those
/// mounted in it (`Vfs.mountDevice`).
pub const devices_max = 4;

/// What a mounted device can do (`Vfs.mountDevice`).
pub const DeviceOptions = struct {
    /// False: a hard link made on the device is refused with
    /// `PermissionDenied` (`EPERM`), as Linux answers on a filesystem
    /// with no hard links (FAT, exFAT).
    hard_links: bool = true,
    /// Whether files can be cloned on the device. Null: as the persona
    /// says (`Persona.reflinks`).
    reflinks: ?bool = null,
    /// Pages of 4 KiB the device's files may hold, counted as
    /// `ResourceLimits.disk_pages` counts and apart from it: a device
    /// with a size fills by itself. Null: its files are counted with the
    /// root's, against the node's limit.
    disk_pages: ?u32 = null,
    /// Files, directories and symbolic links the device may hold, its
    /// root not among them, counted as `ResourceLimits.files` counts and
    /// apart from it. Null: counted with the root's, against the node's
    /// limit.
    files: ?u32 = null,
};

const Device = struct {
    /// The directory the device is mounted on, or `none` once a crash
    /// has taken the directory away.
    root: InodeId,
    options: DeviceOptions,
};

pub const InodeId = u32;
pub const root_inode: InodeId = 0;
const none: u32 = std.math.maxInt(u32);
/// `Vfs.txn_start_ns` when nothing has changed since the last commit.
const no_txn: u64 = std.math.maxInt(u64);

pub const Kind = enum(u8) { free, file, dir, symlink };

/// Whose program makes the calls (`Options.permissions`, revision 212):
/// what Linux keeps for a process and looks at when it opens a file.
pub const User = struct {
    /// 0 is root, whom the permission bits do not stop.
    uid: u32 = default_id,
    gid: u32 = default_id,
    /// The other groups the user is in. The first null ends the list.
    groups: [4]?u32 = @splat(null),
    /// The permission bits a file or directory it makes does not get.
    umask: u12 = 0o022,

    pub fn inGroup(u: *const User, gid: u32) bool {
        if (u.gid == gid) return true;
        for (u.groups) |g| if ((g orelse return false) == gid) return true;
        return false;
    }
};

/// The user and the group programs run as, and files belong to, unless
/// the test says otherwise.
pub const default_id: u32 = 1000;

/// A file's owner and its permission bits: nine for read, write and
/// execute, and the sticky (0o1000), set-group (0o2000) and set-user
/// (0o4000) bits.
pub const Attrs = struct {
    mode: u12 = 0,
    uid: u32 = default_id,
    gid: u32 = default_id,

    /// What is made with `kind` when nothing says otherwise.
    fn initial(kind: Kind) Attrs {
        return .{ .mode = switch (kind) {
            .dir => 0o755,
            .symlink => 0o777,
            .file, .free => 0o644,
        } };
    }
};

/// What a program wants of a file: the bits of one digit of a mode.
pub const Want = packed struct(u3) {
    execute: bool = false,
    write: bool = false,
    read: bool = false,

    fn bits(w: Want) u12 {
        return @as(u3, @bitCast(w));
    }
};

pub const Inode = struct {
    kind: Kind,
    cur_len_bytes: u64,
    dur_len_bytes: u64,
    /// For directories: parent in the `cur` namespace.
    parent: InodeId,
    cur_links: u32,
    dur_links: u32,
    journal_refs: u32,
    open_count: u32,
    mtime_ns: u64,
    /// `Vfs.commit_seq` when the inode last changed (`Vfs.touch`).
    touch_seq: u64 = 0,
    /// The same for the changes an `fdatasync` must keep: the file's
    /// creation and a change of its length (`Vfs.touchData`).
    data_seq: u64 = 0,
    /// The device the inode is on (0: the root's), and for a directory the
    /// device of what is made in it. Nothing moves between devices, so it
    /// is set once: when the inode is made, or for a mount point when the
    /// device is mounted.
    device: u8 = 0,
    /// What `Vfs.dataDiffers` last found, until the file's data changes in
    /// either view (`Vfs.dataChanged`, `Vfs.dataSame`).
    differs: enum(u8) { unknown, no, yes } = .unknown,
    /// While the two lengths are the same, the pages that may differ: every
    /// page not among these holds the same bytes in both views.
    check_from: u32 = 0,
    check_to: u32 = std.math.maxInt(u32),
    /// The page `dataDiffers` last found to differ, looked at first.
    differs_at: u32 = 0,
    /// Lengths the file had since its last sync and has no more, the least
    /// first: a crash can leave one of them (`Vfs.lengthPassed`).
    passed: [8]u64 = @splat(0),
    passed_len: u8 = 0,
    /// Counts the changes of the file's bytes and length.
    changes: u32 = 0,
    /// How many states of the file the filesystem began to write out on its
    /// own since the last sync (`Vfs.startWrite`).
    started: u8 = 0,
    /// Emptied (on XFS: cut short, or set to the length it had), and no writer has closed it since: the
    /// close begins to write it out (`Vfs.startWrite`).
    emptied: bool = false,
    /// The owner and the permission bits, now and after a power loss: a
    /// change of them is a change of names' kind, in the journal.
    attrs: Attrs = .{},
    dur_attrs: Attrs = .{},
};

const Dentry = struct {
    used: bool,
    parent: InodeId,
    inode: InodeId,
    name_len: u8,
    name: [name_bytes_max]u8,
    /// The `~N` of its 8.3 short name (`win32Names` personas), 0 for none.
    short: u8 = 0,

    fn nameSlice(d: *const Dentry) []const u8 {
        return d.name[0..d.name_len];
    }
};

const OpKind = enum(u8) { link, unlink, rename, attrs };

const JournalOp = struct {
    kind: OpKind,
    inode: InodeId,
    replaced_existing: bool,
    /// `Inode.changes` when this was done.
    changes: u32,
    parent: InodeId,
    name_len: u8,
    name: [name_bytes_max]u8,
    parent2: InodeId,
    name2_len: u8,
    name2: [name_bytes_max]u8,
    /// `.attrs`: what the inode's become.
    attrs: Attrs = .{},
};

pub const Handle = struct {
    used: bool,
    inode: InodeId,
    epoch: u16,
    pos: u64,
    readable: bool,
    writable: bool,
    lock: LockKind = .none,
    /// System-call mode (`sysemu.zig`): opened with `O_APPEND`, so every
    /// write goes to the end of the file.
    append: bool = false,
    /// System-call mode: opened with `O_DSYNC` (`data`) or `O_SYNC`
    /// (`all`), so every write is followed by a sync of that kind.
    sync_writes: enum(u2) { none, data, all } = .none,
    /// System-call mode: `O_DIRECT`, so a transfer must be aligned.
    direct: bool = false,
    /// System-call mode: `O_PATH`, a descriptor only to name the file.
    path_only: bool = false,
    /// The process (`Sim.spawnProcess`) whose exit closes it: the one that
    /// opened it through `std.Io`. 0: no process's of its own, or system-call
    /// mode's, whose descriptor tables say who has it open.
    proc: u8 = 0,
    /// Holders of it: a file given to a child as a standard stream is a
    /// duplicate, and closes with its last holder.
    refs: u8 = 1,
    /// The rules (`rules.zig`) of handle kinds whose path matched the one
    /// this handle was opened by, one bit per rule (revision 177).
    rules: u32 = 0,
    /// While a check's operations are recorded (`rules.Recorder`,
    /// revision 184): the recorded group that holds the path this handle
    /// was opened by.
    rec: u16 = 0xffff,
    /// While operations are left out (`omit.zig`): the place's path.
    omit: u16 = 0xffff,
    /// System-call mode: where a `getdents64` listing has got to (entries
    /// passed, first slot, stride).
    list: [3]u32 = @splat(0),
    /// The slot of the name it was opened by (it holds another file's name
    /// once this one is removed), and whether a program opened it, not the
    /// simulator for itself: for `inotify`.
    entry: u32 = no_entry,
    opened: bool = false,
    /// Its open is not over: a change of length is told with it.
    opening: bool = false,
};

pub const LockKind = enum(u8) { none, shared, exclusive };

pub const CrashMode = enum { power_loss, process_crash };

pub const CrashReport = struct {
    journal_ops_pending: u32 = 0,
    journal_ops_kept: u32 = 0,
    inodes_dirty: u32 = 0,
    inodes_torn: u32 = 0,
    inodes_orphaned: u32 = 0,
    /// Name changes the crash could have lost (0 when it may lose none).
    names_at_risk: u32 = 0,
    /// Choices that mattered about unsynced data (a length that had
    /// changed, a sector whose bytes had, of a file that still has a name
    /// after the crash), and how many lost the new.
    data_choices: u32 = 0,
    data_lost: u32 = 0,

    pub fn survival(r: CrashReport, mode: CrashMode) Survival {
        if (mode == .process_crash) return .process;
        const names: ?bool = if (r.names_at_risk == 0) null else if (r.journal_ops_kept == r.names_at_risk) true else if (r.journal_ops_kept == 0) false else return .part;
        const data: ?bool = if (r.data_choices == 0) null else if (r.data_lost == 0) true else if (r.data_lost == r.data_choices) false else return .part;
        const n = names orelse return if (data) |d| (if (d) .kept else .lost) else .clean;
        const d = data orelse return if (n) .kept else .lost;
        if (n == d) return if (n) .kept else .lost;
        return if (n) .names_only else .data_only;
    }
};

/// What of the unsynced names and data a crash left: the outcomes directed
/// exploration tells apart (plan4.md P0.4). Experimental (docs/stability.md).
pub const Survival = enum(u8) {
    /// A process died: what it had written stays.
    process,
    /// A power loss with nothing unsynced.
    clean,
    /// A power loss that lost nothing.
    kept,
    /// ... that lost all that was unsynced.
    lost,
    /// ... that kept every name change (a create, a rename) and lost all
    /// the unsynced data.
    names_only,
    /// ... that kept all the data and lost every name change.
    data_only,
    /// ... that lost some.
    part,
};

pub const keep_count = @typeInfo(Keep).@"enum".field_names.len;

/// What a power loss keeps when it is told (`Vfs.crashKeeping`); each is
/// among what it can draw.
pub const Keep = enum(u8) {
    drawn,
    all,
    nothing,
    names,
    data,

    pub fn losesNames(k: Keep) ?bool {
        return switch (k) {
            .drawn => null,
            .all, .names => false,
            .nothing, .data => true,
        };
    }

    pub fn losesData(k: Keep) ?bool {
        return switch (k) {
            .drawn => null,
            .all, .data => false,
            .nothing, .names => true,
        };
    }
};

/// Special handle value for the root directory; valid across crashes.
pub const root_handle_value: u32 = 0x3FFF_FFFF;

/// Which of `Limits` an operation failed on.
pub const LimitKind = enum { pages_max, file_pages_max, inodes_max, dentries_max, handles_max };

/// A sync that may have committed the first `len` changes of the journal,
/// for what was last touched at `seq` to `last`: one, or several that are
/// told of as one.
const Bump = struct { seq: u64, last: u64, len: u32 };

const started_max = 12;
const Started = struct { ino: InodeId, pages: u32 };

/// Told when an operation fails because a limit is reached, not because
/// of anything the model of the file system decides (`Sim.limitHit`).
pub const LimitHook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, v: *const Vfs, kind: LimitKind) void,
};

pub const Vfs = struct {
    gpa: Allocator,
    limits: Limits,
    limit_hook: ?LimitHook,
    resource_hook: ?ResourceHook = null,
    /// The limits the test set (`ResourceLimits`); none after `reset`. A
    /// crash keeps them: the disk is the same disk.
    resources: ResourceLimits = .{},
    /// `Env.fillDisk`: no disk of the node has a page left to give.
    full: bool = false,
    persona: Persona,
    now_ns: u64,
    epoch: u16,
    /// Counts commits of the whole journal (see `Inode.touch_seq`).
    commit_seq: u64,
    /// When the first change since the last such commit was made, or
    /// `no_txn` (see `Persona.commitIntervalNs`).
    txn_start_ns: u64,
    /// How many of the journal's first changes the periodic commit has
    /// passed over. The filesystem has them on disk; the model keeps them
    /// waiting, and commits them at the `fsync` of any inode they name.
    timed_len: u32,
    /// The syncs that may have committed everything, or nothing
    /// (`syncAs`): the sequence each ended, and the journal's length then.
    bumps: [8]Bump = undefined,
    bumps_len: u8 = 0,
    /// The devices of the tree: 0 is the root's, the others are mounted
    /// (`mountDevice`). An index is never used twice in a run.
    devices: [devices_max]Device,
    devices_len: u8,
    /// Pages written to media by fsync, rename flushes and crashes (cost ledger).
    flushed_pages: u64 = 0,

    /// The page pool, in chunks of `chunk_pages` allocated when a page of
    /// theirs is first taken, and kept until `deinit`: a filesystem costs
    /// the memory of the pages its fullest run used, not of `pages_max`
    /// (plan3.md E3). Chunk 0 (the zero page) is always there.
    chunks: []?[*]align(page_bytes) u8,
    page_refs: []u16,
    free_pages: []u32,
    free_pages_len: u32,
    /// One bit per page: scratch for counting the pages in use
    /// (`diskPagesUsed`).
    page_marks: []u64,
    /// One past the highest page handed out since the last `reset`. Pages
    /// at or above it were never taken, so their entries at the bottom of
    /// the free list are as `reset` wrote them, and their references are
    /// zero: `reset` rewrites only what lies below.
    page_hwm: u32,

    inodes: []Inode,
    cur_slots: []u32,
    dur_slots: []u32,
    /// States of files that began to be written out, the oldest first
    /// (`startWrite`), and their pages one after the other.
    started: [started_max]Started = undefined,
    started_len: u8 = 0,
    started_slots: []u32,

    cur_dentries: []Dentry,
    dur_dentries: []Dentry,
    /// Slots at or beyond these are unused (bounds reset and lookups).
    cur_hwm: usize,
    dur_hwm: usize,
    /// Inodes at or beyond this were never allocated this run (bounds reset).
    inode_hwm: usize,

    journal: []JournalOp,
    journal_len: u32,

    handles: []Handle,

    /// Locks held by programs outside the simulation
    /// (`Env.lockedByAnother`).
    outer: [outer_max]OuterLock = undefined,
    outer_len: u8 = 0,

    /// Who makes the calls from here on, or null: nobody is refused
    /// anything, and what is made has the default owner and bits (no
    /// permissions modelled, or the test itself).
    who: ?*const User,

    scratch_page: [page_bytes]u8 align(16),
    /// Alternating buffers for paths rewritten by symlink expansion.
    path_bufs: [2][path_bytes_max]u8,
    /// The directory in which `lookupEx` found the last name it followed.
    last_dir: InodeId = root_inode,
    /// The slot of the name found or made last.
    last_entry: u32 = no_entry,
    /// Whether the last `createFile` cut short a file that was there.
    truncated: bool = false,
    /// Told of changes of names, once somebody listens.
    notify: ?NotifyHook = null,

    pub fn init(gpa: Allocator, limits: Limits, persona: Persona) !Vfs {
        assert(limits.pages_max >= 2);
        assert(limits.inodes_max >= 1);
        var v: Vfs = undefined;
        v.gpa = gpa;
        v.limits = limits;
        v.limit_hook = null;
        v.resource_hook = null;
        v.resources = .{};
        v.full = false;
        v.persona = persona;
        v.now_ns = 0;
        v.epoch = 0;
        v.commit_seq = 1;
        v.bumps_len = 0;
        v.started_len = 0;
        v.txn_start_ns = no_txn;
        v.timed_len = 0;
        v.chunks = try gpa.alloc(?[*]align(page_bytes) u8, (limits.pages_max + chunk_pages - 1) / chunk_pages);
        errdefer gpa.free(v.chunks);
        @memset(v.chunks, null);
        v.chunks[0] = (try gpa.alignedAlloc(u8, .fromByteUnits(page_bytes), chunk_bytes)).ptr;
        errdefer gpa.free(v.chunks[0].?[0..chunk_bytes]);
        v.page_refs = try gpa.alloc(u16, limits.pages_max);
        errdefer gpa.free(v.page_refs);
        v.free_pages = try gpa.alloc(u32, limits.pages_max);
        errdefer gpa.free(v.free_pages);
        v.page_marks = try gpa.alloc(u64, limits.pages_max / 64 + 1);
        errdefer gpa.free(v.page_marks);
        v.inodes = try gpa.alloc(Inode, limits.inodes_max);
        errdefer gpa.free(v.inodes);
        const slots = @as(usize, limits.inodes_max) * limits.file_pages_max;
        v.cur_slots = try gpa.alloc(u32, slots);
        errdefer gpa.free(v.cur_slots);
        v.dur_slots = try gpa.alloc(u32, slots);
        errdefer gpa.free(v.dur_slots);
        v.started_slots = try gpa.alloc(u32, @as(usize, limits.file_pages_max) * 2);
        errdefer gpa.free(v.started_slots);
        v.cur_dentries = try gpa.alloc(Dentry, limits.dentries_max);
        errdefer gpa.free(v.cur_dentries);
        v.dur_dentries = try gpa.alloc(Dentry, @as(usize, limits.dentries_max) + limits.journal_max);
        errdefer gpa.free(v.dur_dentries);
        // Make the first reset clear every slot.
        v.page_hwm = limits.pages_max;
        v.cur_hwm = v.cur_dentries.len;
        v.dur_hwm = v.dur_dentries.len;
        v.inode_hwm = limits.inodes_max;
        v.journal = try gpa.alloc(JournalOp, limits.journal_max);
        errdefer gpa.free(v.journal);
        v.handles = try gpa.alloc(Handle, limits.handles_max);
        errdefer gpa.free(v.handles);
        v.reset(persona);
        return v;
    }

    pub fn deinit(v: *Vfs) void {
        v.gpa.free(v.handles);
        v.gpa.free(v.journal);
        v.gpa.free(v.dur_dentries);
        v.gpa.free(v.cur_dentries);
        v.gpa.free(v.started_slots);
        v.gpa.free(v.dur_slots);
        v.gpa.free(v.cur_slots);
        v.gpa.free(v.inodes);
        v.gpa.free(v.page_marks);
        v.gpa.free(v.free_pages);
        v.gpa.free(v.page_refs);
        for (v.chunks) |c| if (c) |ptr| v.gpa.free(ptr[0..chunk_bytes]);
        v.gpa.free(v.chunks);
    }

    /// Formats a fresh, empty filesystem.
    pub fn reset(v: *Vfs, persona: Persona) void {
        v.persona = persona;
        v.who = null;
        v.now_ns = 0;
        v.epoch = 1; // handle values must be identical across runs of a seed
        v.commit_seq = 1;
        v.bumps_len = 0;
        v.started_len = 0;
        v.txn_start_ns = no_txn;
        v.timed_len = 0;
        v.flushed_pages = 0;
        v.devices[0] = .{ .root = root_inode, .options = .{} };
        v.devices_len = 1;
        v.resources = .{};
        v.full = false;
        @memset(v.page_refs[0..v.page_hwm], 0);
        @memset(v.pageData(0), 0); // page 0: the shared zero page
        // The free list is pages `pages_max - 1` down to 1, so that pages
        // are handed out from 1 up. Only the top of it, the pages below
        // the high-water mark, can have changed.
        v.free_pages_len = v.limits.pages_max - v.page_hwm;
        var p: u32 = v.page_hwm;
        while (p > 1) {
            p -= 1;
            v.free_pages[v.free_pages_len] = p;
            v.free_pages_len += 1;
        }
        v.page_hwm = 1;
        v.outer_len = 0;
        v.notify = null;
        // Only inodes below the high-water mark can have state or pages.
        const n_slots = v.inode_hwm * v.limits.file_pages_max;
        for (v.inodes[0..v.inode_hwm]) |*i| i.* = std.mem.zeroes(Inode);
        @memset(v.cur_slots[0..n_slots], 0);
        @memset(v.dur_slots[0..n_slots], 0);
        v.inode_hwm = 1; // the root
        for (v.cur_dentries[0..v.cur_hwm]) |*d| d.used = false;
        for (v.dur_dentries[0..v.dur_hwm]) |*d| d.used = false;
        v.cur_hwm = 0;
        v.dur_hwm = 0;
        v.journal_len = 0;
        for (v.handles) |*h| h.used = false;
        v.inodes[root_inode] = .{
            .kind = .dir,
            .cur_len_bytes = 0,
            .dur_len_bytes = 0,
            .parent = root_inode,
            .cur_links = 1,
            .dur_links = 1,
            .journal_refs = 0,
            .open_count = 0,
            .mtime_ns = 0,
            .attrs = .initial(.dir),
            .dur_attrs = .initial(.dir),
        };
    }

    // ------------------------------------------------------------------
    // Pages

    /// A limit is reached: whoever set the hook hears of it.
    fn hit(v: *const Vfs, kind: LimitKind) void {
        if (v.limit_hook) |h| h.f(h.ctx, v, kind);
    }

    /// An operation is refused by a limit the test set.
    pub fn refused(v: *const Vfs, kind: ResourceKind, max: u64, device: u8) void {
        if (v.resource_hook) |h| h.f(h.ctx, v, kind, max, device);
    }

    /// Where a device's files are counted (`DeviceOptions.files`): on
    /// itself when it has a number of its own, otherwise 0, the node.
    fn filesOf(v: *const Vfs, device: u8) u8 {
        return if (device != 0 and v.devices[device].options.files != null) device else 0;
    }

    /// The disk a device's files are counted on: its own when it has a
    /// size (`DeviceOptions.disk_pages`), otherwise 0, the node's.
    fn diskOf(v: *const Vfs, device: u8) u8 {
        return if (device != 0 and v.devices[device].options.disk_pages != null) device else 0;
    }

    fn diskMax(v: *const Vfs, disk: u8) ?u32 {
        if (v.full) return 0;
        return if (disk != 0) v.devices[disk].options.disk_pages else v.resources.disk_pages;
    }

    /// Whether an inode counts against the test's limits: it has a name
    /// or is open. One deleted and closed is gone for the program, though
    /// the model keeps it until the deletion is on disk.
    fn inUse(v: *const Vfs, ino: usize) bool {
        const i = &v.inodes[ino];
        return i.kind != .free and (ino == root_inode or i.cur_links != 0 or i.open_count != 0);
    }

    /// The pages the files in use on `disk` hold now
    /// (`ResourceLimits.disk_pages`), leaving out slot `skip_idx` of
    /// inode `skip` (the one about to be replaced), if any. No page is on
    /// two disks: nothing is cloned or linked from one device to another.
    fn diskPagesUsed(v: *Vfs, disk: u8, skip: ?InodeId, skip_idx: usize) u32 {
        @memset(v.page_marks, 0);
        var used: u32 = 0;
        for (0..v.inode_hwm) |ino| {
            if (!v.inUse(ino) or v.diskOf(v.inodes[ino].device) != disk) continue;
            const slots = v.curSlots(@intCast(ino));
            for (slots[0..@min(slots.len, pagesFor(v.inodes[ino].cur_len_bytes))], 0..) |p, idx| {
                if (p == 0) continue;
                if (skip != null and skip.? == ino and skip_idx == idx) continue;
                const word = &v.page_marks[p / 64];
                const bit = @as(u64, 1) << @intCast(p % 64);
                if (word.* & bit != 0) continue;
                word.* |= bit;
                used += 1;
            }
        }
        return used;
    }

    /// Whether the test's disk has no room for the page that slot `idx`
    /// of `ino` is about to get (`ino` null: a page for a new file on
    /// `device`). A
    /// page that replaces the file's own takes no room and is never
    /// refused, on a disk over its limit too (the limit was lowered, or a
    /// power loss brought a deleted file back); one that fills a hole, or
    /// replaces a page another file shares, takes one.
    fn diskFull(v: *Vfs, ino: ?InodeId, idx: usize, device: u8) bool {
        const disk = v.diskOf(if (ino) |i| v.inodes[i].device else device);
        const max = v.diskMax(disk) orelse return false;
        const used = v.diskPagesUsed(disk, null, 0);
        if (ino) |i| {
            if (v.curSlots(i)[idx] != 0 and v.diskPagesUsed(disk, i, idx) < used) return false;
        }
        if (used < max) return false;
        v.refused(.disk_pages, max, disk);
        return true;
    }

    fn pageAlloc(v: *Vfs) Error!u32 {
        if (v.free_pages_len == 0) {
            v.hit(.pages_max);
            return error.NoSpaceLeft;
        }
        v.free_pages_len -= 1;
        const p = v.free_pages[v.free_pages_len];
        assert(v.page_refs[p] == 0);
        const chunk = &v.chunks[p / chunk_pages];
        if (chunk.* == null) {
            // Not a full disk: that would be a finding the program under
            // test did not earn.
            const mem = v.gpa.alignedAlloc(u8, .fromByteUnits(page_bytes), chunk_bytes) catch @panic("tardis: out of memory growing a simulated disk");
            chunk.* = mem.ptr;
        }
        v.page_refs[p] = 1;
        v.page_hwm = @max(v.page_hwm, p + 1);
        return p;
    }

    fn pageRef(v: *Vfs, p: u32) void {
        if (p == 0) return;
        assert(v.page_refs[p] > 0);
        v.page_refs[p] += 1;
    }

    fn pageUnref(v: *Vfs, p: u32) void {
        if (p == 0) return;
        assert(v.page_refs[p] > 0);
        v.page_refs[p] -= 1;
        if (v.page_refs[p] == 0) {
            v.free_pages[v.free_pages_len] = p;
            v.free_pages_len += 1;
        }
    }

    fn pageData(v: *Vfs, p: u32) *[page_bytes]u8 {
        return v.chunks[p / chunk_pages].?[@as(usize, p % chunk_pages) * page_bytes ..][0..page_bytes];
    }

    fn curSlots(v: *Vfs, ino: InodeId) []u32 {
        const n = v.limits.file_pages_max;
        return v.cur_slots[@as(usize, ino) * n ..][0..n];
    }

    fn durSlots(v: *Vfs, ino: InodeId) []u32 {
        const n = v.limits.file_pages_max;
        return v.dur_slots[@as(usize, ino) * n ..][0..n];
    }

    fn startedEnd(v: *const Vfs) usize {
        var n: usize = 0;
        for (v.started[0..v.started_len]) |x| n += x.pages;
        return n;
    }

    /// The pages of `ino`'s `k`th state that began to be written out.
    fn startedSlots(v: *Vfs, ino: InodeId, k: usize) ?[]u32 {
        if (k >= v.inodes[ino].started) return null;
        var at: usize = 0;
        var left = k;
        for (v.started[0..v.started_len]) |x| {
            if (x.ino == ino) {
                if (left == 0) return v.started_slots[at..][0..x.pages];
                left -= 1;
            }
            at += x.pages;
        }
        unreachable;
    }

    /// The filesystem begins to write the file's data out and nobody waits
    /// for it: ext4 does so when a file is renamed over another, and when
    /// one that was emptied is closed; for XFS see
    /// `Persona.resizeStartsWrite`. A crash finds the old data, or this,
    /// also after the file was written again. Seen on both
    /// (`docs/power-cut.md`). Only so many states are kept, the last.
    fn startWrite(v: *Vfs, ino: InodeId) void {
        if (!v.persona.renameFlushesLength() and !v.persona.resizeStartsWrite()) return;
        const i = &v.inodes[ino];
        if (i.kind != .file or !v.isDirty(ino)) return;
        const mine = v.curSlots(ino)[0..pagesFor(i.cur_len_bytes)];
        // An empty file has no data to write.
        if (mine.len == 0) return;
        if (i.started > 0 and std.mem.eql(u32, mine, v.startedSlots(ino, i.started - 1).?)) return;
        while (v.started_len == started_max or v.startedEnd() + mine.len > v.started_slots.len) v.dropStartedAt(0);
        for (v.started_slots[v.startedEnd()..][0..mine.len], mine) |*slot, c| {
            v.pageRef(c);
            slot.* = c;
        }
        v.started[v.started_len] = .{ .ino = ino, .pages = @intCast(mine.len) };
        v.started_len += 1;
        i.started += 1;
    }

    fn dropStartedAt(v: *Vfs, k: usize) void {
        const x = v.started[k];
        const end = v.startedEnd();
        var at: usize = 0;
        for (v.started[0..k]) |y| at += y.pages;
        for (v.started_slots[at..][0..x.pages]) |p| v.pageUnref(p);
        std.mem.copyForwards(u32, v.started_slots[at .. end - x.pages], v.started_slots[at + x.pages .. end]);
        std.mem.copyForwards(Started, v.started[k .. v.started_len - 1], v.started[k + 1 .. v.started_len]);
        v.started_len -= 1;
        v.inodes[x.ino].started -= 1;
    }

    fn dropStarted(v: *Vfs, ino: InodeId) void {
        if (v.inodes[ino].started == 0) return;
        var k: usize = v.started_len;
        while (k > 0) {
            k -= 1;
            if (v.started[k].ino == ino) v.dropStartedAt(k);
        }
    }

    /// The first state that began to be written out in which the file held
    /// other bytes than now, within its length.
    fn startedDiffers(v: *Vfs, ino: InodeId) ?usize {
        const i = &v.inodes[ino];
        var k: usize = 0;
        while (v.startedSlots(ino, k)) |started| : (k += 1) {
            for (v.curSlots(ino)[0..pagesFor(i.cur_len_bytes)], 0..) |c, p| {
                const s = if (p < started.len) started[p] else 0;
                if (c == s) continue;
                const len: usize = @intCast(@min(page_bytes, i.cur_len_bytes - @as(u64, p) * page_bytes));
                if (!std.mem.eql(u8, v.pageData(c)[0..len], v.pageData(s)[0..len])) return k;
            }
        }
        return null;
    }

    /// Whether a crash can leave the file otherwise than it is, though the
    /// last sync left it so: it was cut short since, or other data went
    /// out.
    fn passedOver(v: *Vfs, ino: InodeId) bool {
        return v.cutAt(ino) != null or v.startedDiffers(ino) != null;
    }

    /// The `k`th state that began to be written out, into `buf`; false if
    /// there are no more.
    pub fn readStarted(v: *Vfs, ino: InodeId, k: usize, buf: []u8) bool {
        const started = v.startedSlots(ino, k) orelse return false;
        @memset(buf, 0);
        for (started, 0..) |s, p| {
            const at = p * page_bytes;
            const n = @min(page_bytes, buf.len - at);
            @memcpy(buf[at..][0..n], v.pageData(s)[0..n]);
        }
        return true;
    }

    fn pagesFor(len_bytes: u64) usize {
        return @intCast((len_bytes + page_bytes - 1) / page_bytes);
    }

    /// Returns a page for slot `idx` of `ino`'s cur view that is safe to write.
    fn writableCurPage(v: *Vfs, ino: InodeId, idx: usize) Error!u32 {
        return v.writablePage(ino, idx, true);
    }

    /// `limited` false: the test's disk limit is not asked (a truncation
    /// that clears the end of its last page, which has no `NoSpaceLeft`
    /// to answer with, and frees more than it takes or takes one page).
    fn writablePage(v: *Vfs, ino: InodeId, idx: usize, limited: bool) Error!u32 {
        const slots = v.curSlots(ino);
        const p = slots[idx];
        if (p != 0 and v.page_refs[p] == 1) return p;
        if (limited and v.diskFull(ino, idx, 0)) return error.NoSpaceLeft;
        if (v.free_pages_len == 0) {
            // What is only there for a crash makes room.
            while (v.started_len > 0) v.dropStartedAt(0);
            if (p != 0 and v.page_refs[p] == 1) return p;
        }
        const fresh = try v.pageAlloc();
        @memcpy(v.pageData(fresh), v.pageData(p));
        v.pageUnref(p);
        slots[idx] = fresh;
        return fresh;
    }

    /// The bytes of `ino`'s current pages from `from` up to `to` may have
    /// changed, and not its length: `dataDiffers` looks at them again.
    /// Everything that writes a current page or length says so, or says
    /// `dataReplaced` or `dataSame`.
    fn dataChanged(v: *Vfs, ino: InodeId, from: usize, to: usize) void {
        const i = &v.inodes[ino];
        i.differs = .unknown;
        i.changes +%= 1;
        if (from >= to) return;
        const none_yet = i.check_from >= i.check_to;
        i.check_from = if (none_yet) @intCast(from) else @min(i.check_from, @as(u32, @intCast(from)));
        i.check_to = if (none_yet) @intCast(to) else @max(i.check_to, @as(u32, @intCast(to)));
    }

    /// `ino`'s length may have changed, or any of its bytes.
    fn dataReplaced(v: *Vfs, ino: InodeId) void {
        v.dataChanged(ino, 0, std.math.maxInt(u32));
    }

    /// `ino` gets another length now. The one it has may be what a crash
    /// leaves: a file emptied and written again is found empty, one that
    /// `ftruncate` made longer and a write longer still is found as the
    /// `ftruncate` left it. Seen on ext4 (`docs/power-cut.md`), where a
    /// change of length by itself is in the journal at once, and a write's
    /// comes when its data goes out.
    fn lengthPassed(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        const len = i.cur_len_bytes;
        if (len == i.dur_len_bytes) return;
        const held = i.passed[0..i.passed_len];
        if (std.mem.indexOfScalar(u64, held, len) != null) return;
        if (i.passed_len == i.passed.len) {
            // The least stays, and the oldest of the others goes.
            std.mem.copyForwards(u64, i.passed[1 .. i.passed.len - 1], i.passed[2..]);
            i.passed_len -= 1;
        }
        i.passed[i.passed_len] = len;
        i.passed_len += 1;
        if (len < i.passed[0]) std.mem.swap(u64, &i.passed[0], &i.passed[i.passed_len - 1]);
    }

    /// The current and the durable view of `ino` were made one.
    fn dataSame(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        i.differs = .no;
        i.check_from = 0;
        i.check_to = 0;
    }

    /// Number of pages currently referenced (for conservation checks).
    pub fn livePageCount(v: *const Vfs) u32 {
        return v.limits.pages_max - 1 - v.free_pages_len;
    }

    /// A filesystem's state at one moment, sharing its pages: the tables
    /// are copied, and every page in use gets one more reference in the
    /// live filesystem, so later writes copy the page instead of changing
    /// it (pages are copy-on-write above one reference).
    pub const Snapshot = struct {
        persona: Persona,
        now_ns: u64,
        epoch: u16,
        commit_seq: u64,
        txn_start_ns: u64,
        timed_len: u32,
        bumps: [8]Bump = undefined,
        bumps_len: u8 = 0,
        devices: [devices_max]Device,
        devices_len: u8,
        resources: ResourceLimits,
        full: bool,
        flushed_pages: u64,
        free_pages_len: u32,
        page_hwm: u32,
        cur_hwm: usize,
        dur_hwm: usize,
        inode_hwm: usize,
        journal_len: u32,
        /// References of the pages below `page_hwm`, and the free list
        /// above its untouched bottom.
        page_refs: []u16,
        free_pages: []u32,
        inodes: []Inode,
        cur_slots: []u32,
        dur_slots: []u32,
        started: [started_max]Started,
        started_len: u8,
        started_slots: []u32,
        /// Per inode, how many of its page slots are in use (the rest are
        /// zero, as `reset` leaves them): `restore` copies only those.
        slot_counts: []u32,
        cur_dentries: []Dentry,
        dur_dentries: []Dentry,
        journal: []JournalOp,
        /// The contents of pages 1 up to `page_hwm`, once `savePages` has
        /// copied them out; empty before that.
        data: []u8 = &.{},

        pub fn deinit(sn: *Snapshot, gpa: Allocator) void {
            gpa.free(sn.data);
            gpa.free(sn.slot_counts);
            gpa.free(sn.journal);
            gpa.free(sn.dur_dentries);
            gpa.free(sn.cur_dentries);
            gpa.free(sn.started_slots);
            gpa.free(sn.dur_slots);
            gpa.free(sn.cur_slots);
            gpa.free(sn.inodes);
            gpa.free(sn.free_pages);
            gpa.free(sn.page_refs);
            sn.* = undefined;
        }
    };

    /// True if no file or directory handle is open.
    pub fn noHandles(v: *const Vfs) bool {
        for (v.handles) |h| if (h.used) return false;
        return true;
    }

    /// Gives every page in use one more reference (see `Snapshot`).
    fn pin(v: *Vfs) void {
        for (v.page_refs[1..v.page_hwm]) |*r| {
            if (r.* == 0) continue;
            assert(r.* < std.math.maxInt(u16));
            r.* += 1;
        }
    }

    /// Takes back the reference of a snapshot that is given up at once,
    /// before anything else has touched the filesystem.
    pub fn unpin(v: *Vfs) void {
        for (v.page_refs[1..v.page_hwm]) |*r| {
            if (r.* == 0) continue;
            assert(r.* > 1);
            r.* -= 1;
        }
    }

    /// Takes a snapshot and pins the pages it shares. No handle may be
    /// open (handles are not part of it).
    pub fn snapshot(v: *Vfs, gpa: Allocator) Allocator.Error!Snapshot {
        assert(v.noHandles());
        const n_slots = v.inode_hwm * v.limits.file_pages_max;
        const page_refs = try gpa.dupe(u16, v.page_refs[0..v.page_hwm]);
        errdefer gpa.free(page_refs);
        const free_pages = try gpa.dupe(u32, v.free_pages[v.limits.pages_max - v.page_hwm .. v.free_pages_len]);
        errdefer gpa.free(free_pages);
        const inodes = try gpa.dupe(Inode, v.inodes[0..v.inode_hwm]);
        errdefer gpa.free(inodes);
        const cur_slots = try gpa.dupe(u32, v.cur_slots[0..n_slots]);
        errdefer gpa.free(cur_slots);
        const dur_slots = try gpa.dupe(u32, v.dur_slots[0..n_slots]);
        errdefer gpa.free(dur_slots);
        const started_slots = try gpa.dupe(u32, v.started_slots[0..v.startedEnd()]);
        errdefer gpa.free(started_slots);
        const cur_dentries = try gpa.dupe(Dentry, v.cur_dentries[0..v.cur_hwm]);
        errdefer gpa.free(cur_dentries);
        const dur_dentries = try gpa.dupe(Dentry, v.dur_dentries[0..v.dur_hwm]);
        errdefer gpa.free(dur_dentries);
        const journal = try gpa.dupe(JournalOp, v.journal[0..v.journal_len]);
        errdefer gpa.free(journal);
        const slot_counts = try gpa.alloc(u32, v.inode_hwm);
        const per = v.limits.file_pages_max;
        for (slot_counts, 0..) |*count, ino| {
            var used: u32 = per;
            while (used > 0 and cur_slots[ino * per + used - 1] == 0 and dur_slots[ino * per + used - 1] == 0) used -= 1;
            count.* = used;
        }
        v.pin();
        return .{
            .persona = v.persona,
            .now_ns = v.now_ns,
            .epoch = v.epoch,
            .commit_seq = v.commit_seq,
            .txn_start_ns = v.txn_start_ns,
            .timed_len = v.timed_len,
            .bumps = v.bumps,
            .bumps_len = v.bumps_len,
            .devices = v.devices,
            .devices_len = v.devices_len,
            .resources = v.resources,
            .full = v.full,
            .flushed_pages = v.flushed_pages,
            .free_pages_len = v.free_pages_len,
            .page_hwm = v.page_hwm,
            .cur_hwm = v.cur_hwm,
            .dur_hwm = v.dur_hwm,
            .inode_hwm = v.inode_hwm,
            .journal_len = v.journal_len,
            .page_refs = page_refs,
            .free_pages = free_pages,
            .inodes = inodes,
            .cur_slots = cur_slots,
            .dur_slots = dur_slots,
            .started = v.started,
            .started_len = v.started_len,
            .started_slots = started_slots,
            .slot_counts = slot_counts,
            .cur_dentries = cur_dentries,
            .dur_dentries = dur_dentries,
            .journal = journal,
        };
    }

    /// Copies the contents of the pages `sn` shares out of the filesystem,
    /// so that the filesystem can hold another state and `loadPages` can
    /// bring this one back. The pages must still hold what they held when
    /// `sn` was taken: call it before anything writes a `reset` filesystem.
    pub fn savePages(v: *Vfs, sn: *Snapshot, gpa: Allocator) Allocator.Error!void {
        assert(sn.data.len == 0);
        const data = try gpa.alloc(u8, @as(usize, sn.page_hwm - 1) * page_bytes);
        var p: u32 = 1;
        while (p < sn.page_hwm) : (p += 1) @memcpy(data[@as(usize, p - 1) * page_bytes ..][0..page_bytes], v.pageData(p));
        sn.data = data;
    }

    /// Writes the contents `savePages` kept back into the pages of a
    /// freshly `reset` filesystem, for `restore`.
    pub fn loadPages(v: *Vfs, sn: *const Snapshot) void {
        assert(v.page_hwm == 1 and sn.data.len == @as(usize, sn.page_hwm - 1) * page_bytes);
        var p: u32 = 1;
        while (p < sn.page_hwm) : (p += 1) @memcpy(v.pageData(p), sn.data[@as(usize, p - 1) * page_bytes ..][0..page_bytes]);
    }

    /// True if the filesystem's pages in use hold what `savePages` kept.
    pub fn pagesMatch(v: *Vfs, sn: *const Snapshot) bool {
        var p: u32 = 1;
        while (p < sn.page_hwm) : (p += 1) {
            if (sn.page_refs[p] == 0) continue;
            if (!std.mem.eql(u8, v.pageData(p), sn.data[@as(usize, p - 1) * page_bytes ..][0..page_bytes])) return false;
        }
        return true;
    }

    /// True if the filesystem's tables are those of `sn` (before pinning):
    /// what a re-run of the same deterministic setup must give.
    pub fn matches(v: *const Vfs, sn: *const Snapshot) bool {
        return v.persona == sn.persona and v.now_ns == sn.now_ns and v.epoch == sn.epoch and v.commit_seq == sn.commit_seq and v.txn_start_ns == sn.txn_start_ns and v.timed_len == sn.timed_len and
            v.flushed_pages == sn.flushed_pages and v.free_pages_len == sn.free_pages_len and
            v.cur_hwm == sn.cur_hwm and v.dur_hwm == sn.dur_hwm and v.inode_hwm == sn.inode_hwm and
            v.journal_len == sn.journal_len and
            v.devicesEql(sn) and
            std.meta.eql(v.resources, sn.resources) and v.full == sn.full and
            v.page_hwm == sn.page_hwm and
            std.mem.eql(u16, v.page_refs[0..v.page_hwm], sn.page_refs) and
            std.mem.eql(u32, v.free_pages[v.limits.pages_max - v.page_hwm .. v.free_pages_len], sn.free_pages) and
            std.mem.eql(u32, v.cur_slots[0..sn.cur_slots.len], sn.cur_slots) and
            std.mem.eql(u32, v.dur_slots[0..sn.dur_slots.len], sn.dur_slots);
    }

    fn devicesEql(v: *const Vfs, sn: *const Snapshot) bool {
        if (v.devices_len != sn.devices_len) return false;
        for (v.devices[0..v.devices_len], sn.devices[0..sn.devices_len]) |a, b| {
            if (a.root != b.root or a.options.hard_links != b.options.hard_links or a.options.reflinks != b.options.reflinks or a.options.disk_pages != b.options.disk_pages or a.options.files != b.options.files) return false;
        }
        return true;
    }

    /// Makes a freshly `reset` filesystem the one `sn` was taken from. The
    /// pages `sn` shares still hold their contents, since they stayed
    /// pinned; they are pinned again.
    pub fn restore(v: *Vfs, sn: *const Snapshot) void {
        v.persona = sn.persona;
        v.now_ns = sn.now_ns;
        v.epoch = sn.epoch;
        v.commit_seq = sn.commit_seq;
        v.txn_start_ns = sn.txn_start_ns;
        v.timed_len = sn.timed_len;
        v.started = sn.started;
        v.started_len = sn.started_len;
        @memcpy(v.started_slots[0..sn.started_slots.len], sn.started_slots);
        v.bumps = sn.bumps;
        v.bumps_len = sn.bumps_len;
        v.devices = sn.devices;
        v.devices_len = sn.devices_len;
        v.resources = sn.resources;
        v.full = sn.full;
        v.outer_len = 0;
        v.flushed_pages = sn.flushed_pages;
        // A reset filesystem has taken no page, and one compared with the
        // snapshot has taken the same ones: nothing above the snapshot's
        // high-water mark needs writing.
        assert(v.page_hwm <= sn.page_hwm);
        v.page_hwm = sn.page_hwm;
        @memcpy(v.page_refs[0..sn.page_refs.len], sn.page_refs);
        v.free_pages_len = sn.free_pages_len;
        @memcpy(v.free_pages[v.limits.pages_max - sn.page_hwm ..][0..sn.free_pages.len], sn.free_pages);
        @memcpy(v.inodes[0..sn.inodes.len], sn.inodes);
        // The slots in use; the others are zero in a reset filesystem, and
        // equal to the snapshot's after a setup that was compared with it.
        const per = v.limits.file_pages_max;
        for (sn.slot_counts, 0..) |used, ino| {
            const at = ino * per;
            @memcpy(v.cur_slots[at..][0..used], sn.cur_slots[at..][0..used]);
            @memcpy(v.dur_slots[at..][0..used], sn.dur_slots[at..][0..used]);
        }
        @memcpy(v.cur_dentries[0..sn.cur_dentries.len], sn.cur_dentries);
        @memcpy(v.dur_dentries[0..sn.dur_dentries.len], sn.dur_dentries);
        @memcpy(v.journal[0..sn.journal.len], sn.journal);
        v.cur_hwm = sn.cur_hwm;
        v.dur_hwm = sn.dur_hwm;
        v.inode_hwm = sn.inode_hwm;
        v.journal_len = sn.journal_len;
        v.pin();
    }

    /// Verifies that page refcounts equal the number of slot references.
    pub fn checkPageConservation(v: *Vfs) !void {
        const counts = try v.gpa.alloc(u32, v.limits.pages_max);
        defer v.gpa.free(counts);
        @memset(counts, 0);
        for (v.cur_slots) |p| counts[p] += 1;
        for (v.dur_slots) |p| counts[p] += 1;
        for (v.started_slots[0..v.startedEnd()]) |p| counts[p] += 1;
        var p: usize = 1;
        while (p < counts.len) : (p += 1) {
            if (counts[p] != v.page_refs[p]) return error.PageRefcountMismatch;
        }
    }

    // ------------------------------------------------------------------
    // Inodes

    /// `device`: the one the new inode will be on.
    fn inodeAlloc(v: *Vfs, kind: Kind, device: u8) Error!InodeId {
        const on = v.filesOf(device);
        if (if (on != 0) v.devices[on].options.files else v.resources.files) |max| {
            var live: u32 = 0;
            for (0..v.inode_hwm) |ino| {
                if (!v.inUse(ino) or v.filesOf(v.inodes[ino].device) != on) continue;
                // A device's root is not one of its files.
                if (on != 0 and v.devices[on].root == ino) continue;
                live += 1;
            }
            if (live >= max) {
                v.refused(.files, max, on);
                return error.NoSpaceLeft;
            }
        }
        for (v.inodes, 0..) |*i, idx| {
            if (idx == root_inode) continue;
            if (i.kind != .free) continue;
            v.inode_hwm = @max(v.inode_hwm, idx + 1);
            i.* = .{
                .kind = kind,
                .cur_len_bytes = 0,
                .dur_len_bytes = 0,
                .parent = root_inode,
                .cur_links = 0,
                .dur_links = 0,
                .journal_refs = 0,
                .open_count = 0,
                .mtime_ns = v.now_ns,
                .attrs = .initial(kind),
                .dur_attrs = .initial(kind),
            };
            return @intCast(idx);
        }
        v.hit(.inodes_max);
        return error.NoSpaceLeft;
    }

    fn inodeRelease(v: *Vfs, ino: InodeId) void {
        assert(ino != root_inode);
        for (v.curSlots(ino)) |*p| {
            v.pageUnref(p.*);
            p.* = 0;
        }
        for (v.durSlots(ino)) |*p| {
            v.pageUnref(p.*);
            p.* = 0;
        }
        v.dropStarted(ino);
        v.inodes[ino] = std.mem.zeroes(Inode);
        // Nobody can reach the file any more; the next with its number is
        // another.
        v.outerForget(ino, 0);
    }

    fn maybeFree(v: *Vfs, ino: InodeId) void {
        if (ino == root_inode) return;
        const i = &v.inodes[ino];
        if (i.kind == .free) return;
        if (i.cur_links != 0) return;
        if (i.dur_links != 0) return;
        if (i.journal_refs != 0) return;
        if (i.open_count != 0) return;
        v.inodeRelease(ino);
    }

    pub fn inode(v: *Vfs, ino: InodeId) *Inode {
        assert(v.inodes[ino].kind != .free);
        return &v.inodes[ino];
    }

    // ------------------------------------------------------------------
    // Names and paths

    fn isSeparator(v: *const Vfs, c: u8) bool {
        return c == '/' or (c == '\\' and v.persona.backslashSeparator());
    }

    fn nameEql(v: *const Vfs, a: []const u8, b: []const u8) bool {
        if (!v.persona.caseInsensitive()) return std.mem.eql(u8, a, b);
        return namesEqual(a, b, v.persona.normalizationInsensitive());
    }

    /// The name a lookup or create uses for component `name` (not `.` or
    /// `..`): the Win32 rules on `win32Names` personas, else `name`.
    fn canonicalName(v: *const Vfs, name: []const u8) []const u8 {
        return if (v.persona.win32Names()) win32Name(name) else name;
    }

    /// The short-name ordinal for `name` under `parent`, or 0 when it needs
    /// none or all of `~1`..`~4` are taken (Windows then derives a hashed
    /// name, which is not modelled). `slot` is the entry being named.
    fn shortOrdinal(v: *const Vfs, parent: InodeId, name: []const u8, slot: usize) u8 {
        if (!v.persona.win32Names()) return 0;
        var mine: [12]u8 = undefined;
        if (shortName(name, 1, &mine) == null) return 0;
        var n: u8 = 1;
        next: while (n <= short_ordinal_max) : (n += 1) {
            for (v.cur_dentries[0..v.cur_hwm], 0..) |*d, idx| {
                if (!d.used or d.parent != parent or idx == slot or d.short != n) continue;
                var theirs: [12]u8 = undefined;
                const a = shortName(name, n, &mine).?;
                const b = shortName(d.nameSlice(), n, &theirs) orelse continue;
                if (std.mem.eql(u8, a, b)) continue :next;
            }
            return n;
        }
        return 0;
    }

    /// The entry under `parent` whose 8.3 short name is `name`.
    fn findShort(v: *Vfs, parent: InodeId, name: []const u8) ?usize {
        if (!v.persona.win32Names() or std.mem.indexOfScalar(u8, name, '~') == null) return null;
        for (v.cur_dentries[0..v.cur_hwm], 0..) |*d, idx| {
            if (!d.used or d.parent != parent or d.short == 0) continue;
            var buf: [12]u8 = undefined;
            const short = shortName(d.nameSlice(), d.short, &buf) orelse continue;
            if (std.ascii.eqlIgnoreCase(short, name)) return idx;
        }
        return null;
    }

    fn validateName(v: *const Vfs, name: []const u8) Error!void {
        if (name.len == 0) return error.BadPathName;
        if (name.len > name_bytes_max) return error.NameTooLong;
        for (name) |c| {
            if (c == 0) return error.BadPathName;
        }
        if (v.persona != .windows_ntfs) return;
        for (name) |c| {
            if (c < 0x20) return error.BadPathName;
            switch (c) {
                '<', '>', ':', '"', '|', '?', '*' => return error.BadPathName,
                else => {},
            }
        }
        if (name[name.len - 1] == ' ' or name[name.len - 1] == '.') return error.BadPathName;
        const stem_end = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
        const stem = name[0..stem_end];
        const reserved = [_][]const u8{ "CON", "PRN", "AUX", "NUL" };
        for (reserved) |r| {
            if (std.ascii.eqlIgnoreCase(stem, r)) return error.BadPathName;
        }
        if (stem.len == 4 and (std.ascii.startsWithIgnoreCase(stem, "COM") or std.ascii.startsWithIgnoreCase(stem, "LPT"))) {
            if (stem[3] >= '1' and stem[3] <= '9') return error.BadPathName;
        }
    }

    /// The path of directory `ino` from the root, `/` first, written at the
    /// end of `buf`; null if it does not fit or the directory has no name
    /// (removed). For matching rules (revision 177): a walk of the parents,
    /// each found in the dentry table.
    pub fn dirPath(v: *const Vfs, ino: InodeId, buf: []u8) ?[]const u8 {
        var end = buf.len;
        var x = ino;
        var hops: usize = 0;
        while (x != root_inode) : (hops += 1) {
            if (hops > v.inodes.len) return null;
            const parent = v.inodes[x].parent;
            const d = for (v.cur_dentries[0..v.cur_hwm]) |*d| {
                if (d.used and d.inode == x and d.parent == parent) break d;
            } else return null;
            const name = d.nameSlice();
            if (end < name.len + 1) return null;
            end -= name.len;
            @memcpy(buf[end..][0..name.len], name);
            end -= 1;
            buf[end] = '/';
            x = parent;
        }
        if (end == buf.len) {
            if (end == 0) return null;
            end -= 1;
            buf[end] = '/';
        }
        return buf[end..];
    }

    fn findCur(v: *Vfs, parent: InodeId, name: []const u8) ?usize {
        for (v.cur_dentries[0..v.cur_hwm], 0..) |*d, idx| {
            if (!d.used or d.parent != parent) continue;
            if (v.nameEql(d.nameSlice(), name)) {
                v.last_entry = @intCast(idx);
                return idx;
            }
        }
        const short = v.findShort(parent, name) orelse return null;
        v.last_entry = @intCast(short);
        return short;
    }

    /// The name `ino` was reached by, in slot `entry`; if that is not its
    /// name (any more), the first it has.
    pub fn nameOf(v: *const Vfs, ino: InodeId, entry: u32) ?struct { parent: InodeId, name: []const u8 } {
        const all = v.cur_dentries[0..v.cur_hwm];
        if (entry < all.len and all[entry].used and all[entry].inode == ino) return .{ .parent = all[entry].parent, .name = all[entry].nameSlice() };
        for (all) |*d| if (d.used and d.inode == ino) return .{ .parent = d.parent, .name = d.nameSlice() };
        return null;
    }

    fn told(v: *Vfs, change: NameChange) void {
        if (v.notify) |n| n.f(n.ctx, v, change);
    }

    fn toldIfGone(v: *Vfs, ino: InodeId) void {
        if (v.inodes[ino].cur_links == 0 and v.inodes[ino].open_count == 0) v.told(.{ .what = .gone, .ino = ino });
    }

    fn findDur(v: *Vfs, parent: InodeId, name: []const u8) ?usize {
        for (v.dur_dentries[0..v.dur_hwm], 0..) |*d, idx| {
            if (!d.used or d.parent != parent) continue;
            if (v.nameEql(d.nameSlice(), name)) return idx;
        }
        return null;
    }

    pub fn hasChildren(v: *Vfs, dir: InodeId) bool {
        for (v.cur_dentries[0..v.cur_hwm]) |*d| {
            if (d.used and d.parent == dir) return true;
        }
        return false;
    }

    const Component = struct { name: []const u8, rest: []const u8 };

    fn nextComponent(v: *const Vfs, path: []const u8) ?Component {
        var i: usize = 0;
        while (i < path.len and v.isSeparator(path[i])) i += 1;
        if (i == path.len) return null;
        var j = i;
        while (j < path.len and !v.isSeparator(path[j])) j += 1;
        return .{ .name = path[i..j], .rest = path[j..] };
    }

    fn startDir(v: *const Vfs, dir: InodeId, path: []const u8) InodeId {
        if (path.len > 0 and v.isSeparator(path[0])) return root_inode;
        return dir;
    }

    /// A path that goes through something that is not a directory. NTFS
    /// reports the path as not found; POSIX systems say which component
    /// was wrong. Found by the differential test (`diff_fs_test.zig`).
    fn throughNonDir(v: *const Vfs) Error {
        return if (v.persona.win32Names()) error.FileNotFound else error.NotDir;
    }

    fn step(v: *Vfs, cur: InodeId, name: []const u8) Error!InodeId {
        if (v.inodes[cur].kind != .dir) return v.throughNonDir();
        try v.need(cur, .{ .execute = true });
        if (std.mem.eql(u8, name, ".")) return cur;
        if (std.mem.eql(u8, name, "..")) return v.inodes[cur].parent;
        const canonical = v.canonicalName(name);
        try v.validateName(canonical);
        const idx = v.findCur(cur, canonical) orelse return error.FileNotFound;
        return v.cur_dentries[idx].inode;
    }

    /// Resolves a full path relative to `dir`, following symlinks.
    pub fn lookup(v: *Vfs, dir: InodeId, path: []const u8) Error!InodeId {
        return v.lookupEx(dir, path, true);
    }

    /// Resolves a full path relative to `dir`. Symlinks in intermediate
    /// components are always followed; the last one only if `follow_last`.
    pub fn lookupEx(v: *Vfs, dir: InodeId, path: []const u8, follow_last: bool) Error!InodeId {
        return v.walk(dir, path, follow_last, false);
    }

    /// `more`: `path` is the front of a longer one, so that no link in it
    /// is at the end.
    fn walk(v: *Vfs, dir: InodeId, path: []const u8, follow_last: bool, more: bool) Error!InodeId {
        var cur = v.startDir(dir, path);
        var rest = path;
        var hops: u32 = 0;
        var which: usize = 0;
        while (v.nextComponent(rest)) |c| {
            const next = try v.step(cur, c.name);
            const is_last = v.nextComponent(c.rest) == null;
            if (v.inodes[next].kind != .symlink or (is_last and !follow_last)) {
                v.last_dir = cur;
                cur = next;
                rest = c.rest;
                continue;
            }
            if (is_last and !more) try v.sharedDir(cur, next, false);
            hops += 1;
            if (v.resources.symlink_hops) |max| if (hops > max) {
                v.refused(.symlink_hops, max, 0);
                return error.SymLinkLoop;
            };
            if (hops > symlink_hops_max) return error.SymLinkLoop;
            // rest := target ++ "/" ++ c.rest, resolved from the link's directory
            // (or the root for an absolute target). `c.rest` may point into the
            // other buffer, never into this one.
            const buf = &v.path_bufs[which];
            which ^= 1;
            const target_len: usize = @intCast(v.inodes[next].cur_len_bytes);
            if (target_len + 1 + c.rest.len > buf.len) return error.NameTooLong;
            _ = v.read(next, 0, buf[0..target_len]);
            buf[target_len] = '/';
            @memcpy(buf[target_len + 1 ..][0..c.rest.len], c.rest);
            rest = buf[0 .. target_len + 1 + c.rest.len];
            if (target_len > 0 and v.isSeparator(buf[0])) cur = root_inode;
        }
        return cur;
    }

    const ParentAndName = struct { parent: InodeId, name: []const u8 };

    /// Resolves all but the last component (following symlinks). The last
    /// component must be a plain name.
    fn resolveParent(v: *Vfs, dir: InodeId, path: []const u8) Error!ParentAndName {
        var rest = path;
        var last: ?[]const u8 = null;
        while (v.nextComponent(rest)) |c| {
            last = c.name;
            rest = c.rest;
        }
        const last_name = last orelse return error.BadPathName;
        if (std.mem.eql(u8, last_name, ".") or std.mem.eql(u8, last_name, "..")) return error.BadPathName;
        const name = v.canonicalName(last_name);
        try v.validateName(name);
        const prefix = path[0 .. @intFromPtr(last_name.ptr) - @intFromPtr(path.ptr)];
        const parent = try v.walk(dir, prefix, true, true);
        if (v.inodes[parent].kind != .dir) return v.throughNonDir();
        try v.need(parent, .{ .execute = true });
        // A directory deleted while a handle held it: nothing is made in
        // it. Windows answers DELETE_PENDING, which std retries and then
        // calls busy; POSIX answers ENOENT. Without this a file made in it
        // would outlive it and turn up under the next directory given its
        // inode.
        if (parent != root_inode and v.inodes[parent].cur_links == 0)
            return if (v.persona.mandatoryLocks()) error.FileBusy else error.FileNotFound;
        return .{ .parent = parent, .name = name };
    }

    // ------------------------------------------------------------------
    // Owners and permission bits (revision 212)
    //
    // Checked as Linux checks them (`fs/namei.c`, `fs/attr.c`), each at
    // the place in its operation where Linux does, since that decides
    // which of two errors a program sees.

    /// Whether whoever makes the calls may use `ino` for `want`: the
    /// owner's bits count for the owner, else the group's for a member,
    /// else the others'. Root may do all but execute a file nobody may.
    pub fn may(v: *const Vfs, ino: InodeId, want: Want) bool {
        const u = v.who orelse return true;
        const i = &v.inodes[ino];
        const m = i.attrs.mode;
        if (u.uid == 0) return i.kind == .dir or !want.execute or m & 0o111 != 0;
        const shift: u4 = if (u.uid == i.attrs.uid) 6 else if (u.inGroup(i.attrs.gid)) 3 else 0;
        return m >> shift & want.bits() == want.bits();
    }

    /// `EACCES` unless `may`.
    pub fn need(v: *const Vfs, ino: InodeId, want: Want) Error!void {
        if (!v.may(ino, want)) return error.AccessDenied;
    }

    /// A name may be added to directory `dir`.
    fn mayCreateIn(v: *const Vfs, dir: InodeId) Error!void {
        return v.need(dir, .{ .write = true, .execute = true });
    }

    /// The name of `ino` may be taken out of `dir` (Linux's `may_delete`):
    /// where the directory's sticky bit is set, only by the owner of the
    /// one or the other (`EPERM`).
    fn mayRemoveFrom(v: *const Vfs, dir: InodeId, ino: InodeId) Error!void {
        try v.mayCreateIn(dir);
        const u = v.who orelse return;
        const d = v.inodes[dir].attrs;
        if (d.mode & 0o1000 == 0 or u.uid == 0 or u.uid == d.uid or u.uid == v.inodes[ino].attrs.uid) return;
        return error.PermissionDenied;
    }

    /// Whoever makes the calls owns `ino`, or is root.
    pub fn owns(v: *const Vfs, ino: InodeId) bool {
        const u = v.who orelse return true;
        return u.uid == 0 or u.uid == v.inodes[ino].attrs.uid;
    }

    /// A hard link to a file of someone else's, which Linux refuses
    /// (`EPERM`) unless it is an ordinary file the caller may read and
    /// write (`/proc/sys/fs/protected_hardlinks`, which distributions
    /// set).
    fn mayLink(v: *const Vfs, ino: InodeId) Error!void {
        if (v.persona != .linux_ext4 and v.persona != .linux_xfs) return;
        if (v.owns(ino)) return;
        const i = &v.inodes[ino];
        const m = i.attrs.mode;
        if (i.kind == .file and m & 0o4000 == 0 and m & 0o2010 != 0o2010 and v.may(ino, .{ .read = true, .write = true })) return;
        return error.PermissionDenied;
    }

    /// What distributions set for directories like `/tmp`, sticky and
    /// open to others (`/proc/sys/fs/protected_symlinks` 1 and
    /// `protected_regular` 2): a link at the end of a path is followed
    /// only if it is the caller's or the directory's owner's, and a create
    /// opens a file that is there already only if the same holds of it.
    /// Root is refused too.
    fn sharedDir(v: *const Vfs, dir: InodeId, ino: InodeId, group_too: bool) Error!void {
        const u = v.who orelse return;
        if (v.persona != .linux_ext4 and v.persona != .linux_xfs) return;
        const d = v.inodes[dir].attrs;
        const uid = v.inodes[ino].attrs.uid;
        if (d.mode & 0o1000 == 0 or uid == d.uid or uid == u.uid) return;
        if (d.mode & 0o002 != 0 or (group_too and d.mode & 0o020 != 0)) return error.AccessDenied;
    }

    /// The owner and bits of what the caller makes in `parent` asking for
    /// `mode`: a directory with the set-group bit gives its group, and to
    /// a directory the bit too; on the BSDs and macOS every directory
    /// gives its group.
    fn attrsFor(v: *const Vfs, parent: InodeId, kind: Kind, mode: u12) Attrs {
        const u = v.who orelse return .initial(kind);
        const from = v.inodes[parent].attrs;
        const gives = from.mode & 0o2000 != 0;
        const bsd = v.persona == .macos_apfs or v.persona == .freebsd_zfs;
        var a: Attrs = .{ .uid = u.uid, .gid = if (gives or bsd) from.gid else u.gid };
        a.mode = switch (kind) {
            .symlink => 0o777,
            // `mkdir` keeps the sticky bit and neither of the others.
            .dir => mode & 0o1777 & ~u.umask,
            .file, .free => mode & ~u.umask,
        };
        if (kind == .dir and gives) a.mode |= 0o2000;
        // A program that is not in the group makes no set-group file for it
        // (asked before the umask: `vfs_prepare_mode`).
        if (kind == .file and mode & 0o2010 == 0o2010 and u.uid != 0 and !u.inGroup(a.gid)) a.mode &= ~@as(u12, 0o2000);
        return a;
    }

    /// Changes the owner and bits of `ino` for whoever asks: nothing is
    /// checked. In the journal like a change of names: a power loss may
    /// lose it, `fsync` of the file keeps it and `fdatasync` need not.
    pub fn setAttrs(v: *Vfs, ino: InodeId, attrs: Attrs) void {
        var op = v.makeOp(.attrs, ino, ino, "", ino, "", false);
        op.attrs = attrs;
        v.journalAppend(op);
        v.inodes[ino].attrs = attrs;
    }

    /// `chmod`: for the owner or root (`EPERM`). The set-group bit is
    /// dropped for one who is not in the file's group.
    pub fn changeMode(v: *Vfs, ino: InodeId, mode: u12) Error!void {
        if (!v.owns(ino)) return error.PermissionDenied;
        var a = v.inodes[ino].attrs;
        a.mode = mode;
        if (v.who) |u| if (u.uid != 0 and !u.inGroup(a.gid)) {
            a.mode &= ~@as(u12, 0o2000);
        };
        v.setAttrs(ino, a);
    }

    /// `chown`: only root gives a file away; its owner may give it to
    /// another group of theirs (`EPERM`). What it is run as goes with it:
    /// the set-user and set-group bits of a file are dropped, for root too.
    pub fn changeOwner(v: *Vfs, ino: InodeId, uid: ?u32, gid: ?u32) Error!void {
        const i = &v.inodes[ino];
        var a = i.attrs;
        if (v.who) |u| if (u.uid != 0) {
            if (uid) |to| if (u.uid != a.uid or to != a.uid) return error.PermissionDenied;
            if (gid) |to| if (u.uid != a.uid or !(to == a.gid or u.inGroup(to))) return error.PermissionDenied;
        };
        if (i.kind != .dir) a.mode = v.withoutSetId(ino);
        // Naming neither is anyone's to ask, but not to take those bits.
        if (a.mode != i.attrs.mode and !v.owns(ino)) return error.PermissionDenied;
        if (uid) |to| a.uid = to;
        if (gid) |to| a.gid = to;
        v.setAttrs(ino, a);
    }

    /// The bits of `ino` without those a change of what it holds or of
    /// whose it is takes away: set-user always, set-group where the group
    /// may execute it (or for one who is not in the group).
    fn withoutSetId(v: *const Vfs, ino: InodeId) u12 {
        const a = v.inodes[ino].attrs;
        const outsider = if (v.who) |u| u.uid != 0 and !u.inGroup(a.gid) else false;
        var m = a.mode & ~@as(u12, 0o4000);
        if (m & 0o2000 != 0 and (m & 0o010 != 0 or outsider)) m &= ~@as(u12, 0o2000);
        return m;
    }

    /// A write by anyone but root takes the set-user and set-group bits.
    fn contentsChanged(v: *Vfs, ino: InodeId) void {
        const u = v.who orelse return;
        if (u.uid == 0) return;
        var a = v.inodes[ino].attrs;
        const mode = v.withoutSetId(ino);
        if (mode == a.mode) return;
        a.mode = mode;
        v.setAttrs(ino, a);
    }

    // ------------------------------------------------------------------
    // Journal

    fn journalAppend(v: *Vfs, op: JournalOp) void {
        // Before the change is queued: a periodic commit that is due
        // passed over what was there, not over this.
        v.timedCommit();
        if (v.journal_len == v.journal.len) v.commitJournal(v.journal_len);
        v.journal[v.journal_len] = op;
        v.journal_len += 1;
        v.inodes[op.inode].journal_refs += 1;
        v.touch(op.inode);
        v.touch(op.parent);
        v.touch(op.parent2);
    }

    /// `ino` has changed since the last commit of the whole journal.
    fn touch(v: *Vfs, ino: InodeId) void {
        v.timedCommit();
        if (v.txn_start_ns == no_txn) v.txn_start_ns = v.now_ns;
        v.inodes[ino].touch_seq = v.commit_seq;
    }

    /// Whether a change made at `seq` may still wait for its commit.
    fn mayWait(v: *const Vfs, seq: u64) bool {
        return seq == v.commit_seq or for (v.bumps[0..v.bumps_len]) |b| {
            if (seq >= b.seq and seq <= b.last) break true;
        } else false;
    }

    /// `ino` has changed in a way an `fdatasync` must keep. After `touch`.
    fn touchData(v: *Vfs, ino: InodeId) void {
        v.inodes[ino].data_seq = v.inodes[ino].touch_seq;
    }

    /// The filesystem's own periodic commit, if it is due: the changes
    /// made so far are no longer waiting with their files.
    fn timedCommit(v: *Vfs) void {
        const interval = v.persona.commitIntervalNs() orelse return;
        if (v.txn_start_ns == no_txn) return;
        if (v.now_ns -| v.txn_start_ns < interval) return;
        v.commit_seq += 1;
        v.txn_start_ns = no_txn;
        v.timed_len = v.journal_len;
    }

    /// One of the changes the periodic commit passed over names `ino`.
    fn timedNames(v: *const Vfs, ino: InodeId) bool {
        for (v.journal[0..v.timed_len]) |*op| {
            if (op.inode == ino or op.parent == ino or op.parent2 == ino) return true;
        }
        return false;
    }

    fn makeOp(v: *const Vfs, kind: OpKind, ino: InodeId, parent: InodeId, name: []const u8, parent2: InodeId, name2: []const u8, replaced: bool) JournalOp {
        var op: JournalOp = undefined;
        op.kind = kind;
        op.attrs = .{};
        op.inode = ino;
        op.replaced_existing = replaced;
        op.changes = v.inodes[ino].changes;
        op.parent = parent;
        op.name_len = @intCast(name.len);
        @memcpy(op.name[0..name.len], name);
        op.parent2 = parent2;
        op.name2_len = @intCast(name2.len);
        @memcpy(op.name2[0..name2.len], name2);
        return op;
    }

    fn durRemove(v: *Vfs, idx: usize) void {
        const d = &v.dur_dentries[idx];
        assert(d.used);
        v.inodes[d.inode].dur_links -= 1;
        d.used = false;
        v.maybeFree(d.inode);
    }

    fn durInsert(v: *Vfs, parent: InodeId, name: []const u8, ino: InodeId) void {
        for (v.dur_dentries, 0..) |*d, idx| {
            if (d.used) continue;
            v.dur_hwm = @max(v.dur_hwm, idx + 1);
            d.* = .{ .used = true, .parent = parent, .inode = ino, .name_len = @intCast(name.len), .name = undefined };
            @memcpy(d.name[0..name.len], name);
            v.inodes[ino].dur_links += 1;
            return;
        }
        unreachable; // dur table is sized dentries_max + journal_max
    }

    fn applyOp(v: *Vfs, op: *const JournalOp) void {
        const name = op.name[0..op.name_len];
        switch (op.kind) {
            .link => {
                if (v.findDur(op.parent, name)) |idx| v.durRemove(idx);
                v.durInsert(op.parent, name, op.inode);
            },
            .unlink => {
                if (v.findDur(op.parent, name)) |idx| v.durRemove(idx);
            },
            .rename => {
                const src = v.findDur(op.parent, name) orelse return;
                const name2 = op.name2[0..op.name2_len];
                // What the file held at the rename. When it was written
                // to since, none of it: which bytes are the older is not
                // known here, and losing them loses more.
                if (op.replaced_existing and v.inodes[op.inode].changes == op.changes) {
                    if (v.persona.renameFlushesData()) v.syncData(op.inode) else if (v.persona.renameFlushesLength()) v.syncLength(op.inode);
                }
                if (v.findDur(op.parent2, name2)) |dst| {
                    if (dst != src) v.durRemove(dst);
                }
                const d = &v.dur_dentries[src];
                d.parent = op.parent2;
                d.name_len = op.name2_len;
                @memcpy(d.name[0..name2.len], name2);
            },
            .attrs => v.inodes[op.inode].dur_attrs = op.attrs,
        }
    }

    fn dropOp(v: *Vfs, op: *const JournalOp) void {
        const i = &v.inodes[op.inode];
        assert(i.journal_refs > 0);
        i.journal_refs -= 1;
        v.maybeFree(op.inode);
    }

    /// Applies the first `n` journal ops to the durable namespace.
    pub fn commitJournal(v: *Vfs, n: u32) void {
        assert(n <= v.journal_len);
        // A commit of everything: no inode has a change waiting after it.
        if (n == v.journal_len) {
            v.commit_seq += 1;
            v.txn_start_ns = no_txn;
        }
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            v.applyOp(&v.journal[k]);
            v.dropOp(&v.journal[k]);
        }
        v.timed_len -|= n;
        if (n == v.journal_len) v.bumps_len = 0;
        for (v.bumps[0..v.bumps_len]) |*b| b.len -|= n;
        const remaining = v.journal_len - n;
        std.mem.copyForwards(JournalOp, v.journal[0..remaining], v.journal[n..v.journal_len]);
        v.journal_len = remaining;
    }

    /// Makes those of the waiting changes durable whose bit is set in
    /// `which`, and forgets the others: what a crash may do where the
    /// changes to names are not kept in their order (`posix_strict`).
    pub fn commitSome(v: *Vfs, which: u64) void {
        assert(v.journal_len <= 64);
        for (v.journal[0..v.journal_len], 0..) |*op, k| {
            if (which >> @intCast(k) & 1 != 0) v.applyOp(op);
            v.dropOp(op);
        }
        v.journal_len = 0;
        // Nothing waits any more.
        v.commitJournal(0);
    }

    /// Makes every change of names, owners and bits so far durable.
    pub fn commitNames(v: *Vfs) void {
        v.commitJournal(v.journal_len);
    }

    pub fn journalPending(v: *const Vfs) u32 {
        return v.journal_len;
    }

    // ------------------------------------------------------------------
    // Namespace operations

    pub const CreateOptions = struct {
        exclusive: bool = false,
        truncate: bool = true,
        /// The bits asked for, for a file it makes.
        mode: u12 = 0o666,
        /// What a file that is there already is opened for. One it makes
        /// is open for anything, whatever its bits.
        want: Want = .{ .write = true },
    };

    pub fn createFile(v: *Vfs, dir: InodeId, path: []const u8, options: CreateOptions) Error!InodeId {
        return v.createFileVia(dir, path, options, 0);
    }

    /// `links` counts the dangling symlinks followed to get here.
    fn createFileVia(v: *Vfs, dir: InodeId, path: []const u8, options: CreateOptions, links: u8) Error!InodeId {
        v.truncated = false;
        const pn = try v.resolveParent(dir, path);
        if (v.findCur(pn.parent, pn.name)) |idx| {
            // NTFS says what is in the way when it is a directory; POSIX
            // says only that something is. Found by the differential test.
            if (options.exclusive and v.persona.win32Names() and v.inodes[v.cur_dentries[idx].inode].kind == .dir) return error.IsDir;
            if (options.exclusive) return error.PathAlreadyExists;
            var ino = v.cur_dentries[idx].inode;
            if (v.inodes[ino].kind == .symlink) {
                ino = v.lookupEx(pn.parent, pn.name, true) catch |err| {
                    // A link to a file that is not there: POSIX creates
                    // the file the link names. Found by the differential
                    // test.
                    if (err != error.FileNotFound or v.persona.win32Names()) return err;
                    if (links == 8) return error.SymLinkLoop;
                    var target: [path_bytes_max]u8 = undefined;
                    const n: usize = @intCast(v.inodes[ino].cur_len_bytes);
                    _ = v.read(ino, 0, target[0..n]);
                    return v.createFileVia(pn.parent, target[0..n], options, links + 1);
                };
            }
            if (v.inodes[ino].kind == .dir) return error.IsDir;
            // Of a link's target, the directory its name is in.
            try v.sharedDir(if (ino == v.cur_dentries[idx].inode) pn.parent else v.last_dir, ino, true);
            try v.need(ino, options.want);
            if (options.truncate) try v.setLength(ino, 0);
            v.truncated = options.truncate;
            return ino;
        }
        try v.mayCreateIn(pn.parent);
        return v.link(pn.parent, pn.name, .file, options.mode);
    }

    fn freeDentrySlot(v: *Vfs) Error!usize {
        for (v.cur_dentries[0..v.cur_hwm], 0..) |*d, idx| {
            if (!d.used) return idx;
        }
        if (v.cur_hwm == v.cur_dentries.len) {
            v.hit(.dentries_max);
            return error.NoSpaceLeft;
        }
        v.cur_hwm += 1;
        return v.cur_hwm - 1;
    }

    /// Adds the name `parent/name` for existing inode `ino` (journaled).
    fn addDentry(v: *Vfs, slot: usize, parent: InodeId, name: []const u8, ino: InodeId) void {
        const d = &v.cur_dentries[slot];
        d.* = .{ .used = true, .parent = parent, .inode = ino, .name_len = @intCast(name.len), .name = undefined };
        @memcpy(d.name[0..name.len], name);
        d.short = v.shortOrdinal(parent, name, slot);
        v.inodes[ino].cur_links += 1;
        v.inodes[parent].mtime_ns = v.now_ns;
        v.journalAppend(v.makeOp(.link, ino, parent, name, parent, "", false));
        v.last_entry = @intCast(slot);
        v.told(.{ .what = if (v.inodes[ino].cur_links > 1) .linked else .made, .ino = ino, .parent = parent, .name = name });
    }

    fn link(v: *Vfs, parent: InodeId, name: []const u8, kind: Kind, mode: u12) Error!InodeId {
        const slot = try v.freeDentrySlot();
        const ino = try v.inodeAlloc(kind, v.inodes[parent].device);
        v.inodes[ino].parent = parent;
        // With the inode, so they are there whenever its name is.
        v.inodes[ino].attrs = v.attrsFor(parent, kind, mode);
        v.inodes[ino].dur_attrs = v.inodes[ino].attrs;
        v.inodes[ino].device = v.inodes[parent].device;
        v.addDentry(slot, parent, name, ino);
        v.touchData(ino);
        return ino;
    }

    // ------------------------------------------------------------------
    // Devices (revision 187)

    /// Makes the empty directory `ino` the root of another device: what
    /// is made below it from now on is on that device, and a rename, a
    /// hard link or a clone between it and the rest of the tree is
    /// refused with `CrossDevice`, as between two mounted filesystems.
    /// Returns the device's number.
    ///
    /// The devices share the one pool of pages and inodes, the persona
    /// and the journal: this models the boundary, not a second
    /// filesystem. Mounting commits the journal, so that the mount point
    /// (and every change of names before it) is durable and a power loss
    /// does not take the mount away.
    pub fn mountDevice(v: *Vfs, ino: InodeId, options: DeviceOptions) Error!u8 {
        if (v.inodes[ino].kind != .dir) return error.NotDir;
        if (ino == root_inode or v.deviceRoot(ino)) return error.FileBusy;
        if (v.hasChildren(ino)) return error.DirNotEmpty;
        if (v.devices_len == devices_max) return error.SystemResources;
        const id = v.devices_len;
        v.devices[id] = .{ .root = ino, .options = options };
        v.devices_len += 1;
        v.inodes[ino].device = id;
        v.commitJournal(v.journal_len);
        return id;
    }

    /// Makes a file with `contents` at `path` (from the root; its
    /// directories made as needed) unless something is there already,
    /// and makes it durable at once: its data synced, and every change of
    /// names so far committed (a failed seed's too), and the file's time
    /// the run's start (its directories' is now). False:
    /// something was there (a file, a directory or a link, followed or
    /// not), left as it is. A path with no name, a `.` or `..`, or a
    /// separator at its end is `BadPathName`; too large a file, where
    /// nothing is, `FileTooBig`. A seed that fails leaves no file, but may
    /// leave the directories it made.
    pub fn seed(v: *Vfs, path: []const u8, contents: []const u8) Error!bool {
        const who = v.who;
        defer v.who = who;
        v.who = null;
        var rest = path;
        var last: ?[]const u8 = null;
        while (v.nextComponent(rest)) |c| {
            if (std.mem.eql(u8, c.name, ".") or std.mem.eql(u8, c.name, "..")) return error.BadPathName;
            last = c.name;
            rest = c.rest;
        }
        const name = last orelse return error.BadPathName;
        if (v.isSeparator(path[path.len - 1])) return error.BadPathName;
        if (v.lookupEx(root_inode, path, false)) |_| return false else |err| if (err != error.FileNotFound) return err;
        // Not a limit the program reached: not `hit`.
        if (contents.len > @as(u64, v.limits.file_pages_max) * page_bytes) return error.FileTooBig;
        const prefix = path[0 .. @intFromPtr(name.ptr) - @intFromPtr(path.ptr)];
        if (prefix.len != 0) _ = try v.makePath(root_inode, prefix);
        const ino = try v.createFile(root_inode, path, .{ .exclusive = true });
        // Its pages go at once (a name's removal waits in the journal), and
        // its making and removal are committed together: a power loss that
        // loses names must not keep the one and drop the other.
        errdefer {
            v.setLength(ino, 0) catch {};
            v.deleteFile(root_inode, path) catch {};
            v.commitJournal(v.journal_len);
        }
        if (try v.write(ino, 0, contents) != contents.len) return error.NoSpaceLeft;
        v.inodes[ino].mtime_ns = 0;
        v.syncData(ino);
        v.commitJournal(v.journal_len);
        return true;
    }

    /// The device `ino` is on (0: the root's).
    pub fn deviceOf(v: *const Vfs, ino: InodeId) u8 {
        return v.inodes[ino].device;
    }

    /// True for a directory a device is mounted on.
    fn deviceRoot(v: *const Vfs, ino: InodeId) bool {
        for (v.devices[1..v.devices_len]) |d| {
            if (d.root == ino) return true;
        }
        return false;
    }

    fn deviceReflinks(v: *const Vfs, device: u8) bool {
        return v.devices[device].options.reflinks orelse v.persona.reflinks();
    }

    /// After a crash rebuilt the names: a device whose mount point is gone
    /// is gone too.
    fn dropLostDevices(v: *Vfs) void {
        for (v.devices[1..v.devices_len]) |*d| {
            if (d.root == none) continue;
            const i = &v.inodes[d.root];
            if (i.kind != .dir or i.cur_links == 0) d.root = none;
        }
    }

    /// What Linux checks of a clone before the files' access modes
    /// (`vfs_clone_file_range`): two files on different mounts (`EXDEV`),
    /// then a directory (`EISDIR`).
    pub fn cloneCheck(v: *const Vfs, src: InodeId, dst: InodeId) Error!void {
        const from = &v.inodes[src];
        const to = &v.inodes[dst];
        if (from.device != to.device) return error.CrossDevice;
        if (from.kind == .dir or to.kind == .dir) return error.IsDir;
    }

    /// Whether `ino` can be given a name in the directory `parent`: on
    /// one device, and one that has hard links.
    pub fn linkable(v: *const Vfs, ino: InodeId, parent: InodeId) bool {
        const device = v.inodes[ino].device;
        return device == v.inodes[parent].device and v.devices[device].options.hard_links;
    }

    /// Whether the device `ino` is on can share blocks between files.
    pub fn reflinksAt(v: *const Vfs, ino: InodeId) bool {
        return v.deviceReflinks(v.inodes[ino].device);
    }

    /// Shares the pages of `src` with `dst`, as `ioctl(FICLONE)` does: the
    /// blocks of `src` replace the same blocks of `dst`, copy-on-write.
    /// As on Linux, `dst` is never made shorter: one that was longer keeps
    /// its length and what it held past `src`'s last block. An empty
    /// source changes nothing. A file cloned onto itself is refused
    /// (`EINVAL` on Linux; here `OperationUnsupported`, which is what
    /// `tardis.cloneFile` makes of it outside the simulator too).
    ///
    /// After `cloneCheck`, a filesystem that cannot clone is
    /// `EOPNOTSUPP`.
    pub fn clone(v: *Vfs, src: InodeId, dst: InodeId) Error!void {
        try v.cloneCheck(src, dst);
        const from = &v.inodes[src];
        const to = &v.inodes[dst];
        if (from.kind != .file or to.kind != .file) return error.OperationUnsupported;
        if (!v.deviceReflinks(to.device)) return error.OperationUnsupported;
        const n = pagesFor(from.cur_len_bytes);
        if (n == 0) return;
        if (src == dst) return error.OperationUnsupported;
        v.contentsChanged(dst);
        v.dataReplaced(dst);
        const src_slots = v.curSlots(src);
        const dst_slots = v.curSlots(dst);
        for (dst_slots[0..n], src_slots[0..n]) |*slot, want| {
            if (slot.* == want) continue;
            v.pageRef(want);
            v.pageUnref(slot.*);
            slot.* = want;
        }
        const grew = to.cur_len_bytes < from.cur_len_bytes;
        if (grew) {
            v.lengthPassed(dst);
            to.cur_len_bytes = from.cur_len_bytes;
        }
        to.mtime_ns = v.now_ns;
        v.touch(dst);
        v.touchData(dst);
    }

    /// Creates a hard link `path` to file `ino`.
    pub fn hardLink(v: *Vfs, ino: InodeId, dir: InodeId, path: []const u8) Error!void {
        // Linux looks at the destination first: a missing parent or a name
        // already taken is reported before it objects to linking a
        // directory. macOS objects to the directory first. Both found by
        // the differential test (`diff_fs_test.zig`), the second on the
        // first run on real APFS.
        if (v.persona == .macos_apfs and v.inodes[ino].kind == .dir) return error.PermissionDenied;
        const pn = try v.resolveParent(dir, path);
        if (v.findCur(pn.parent, pn.name) != null) return error.PathAlreadyExists;
        // Linux: the name taken first, then the two mounts compared, then
        // the directory refused (`do_linkat`, `vfs_link`).
        if (v.inodes[ino].device != v.inodes[pn.parent].device) return error.CrossDevice;
        try v.mayLink(ino);
        try v.mayCreateIn(pn.parent);
        if (v.inodes[ino].kind == .dir) return error.PermissionDenied;
        // A filesystem with no hard links (FAT, exFAT): `EPERM`, as
        // `vfs_link` answers one with no link operation.
        if (!v.devices[v.inodes[ino].device].options.hard_links) return error.PermissionDenied;
        v.addDentry(try v.freeDentrySlot(), pn.parent, pn.name, ino);
    }

    /// Creates symlink `path` pointing at `target`. The target is written with
    /// the inode, so it is durable whenever the link's name is.
    pub fn symLink(v: *Vfs, dir: InodeId, target: []const u8, path: []const u8) Error!void {
        if (target.len == 0) return error.FileNotFound;
        if (target.len > path_bytes_max) return error.NameTooLong;
        const pn = try v.resolveParent(dir, path);
        if (v.findCur(pn.parent, pn.name) != null) return error.PathAlreadyExists;
        try v.mayCreateIn(pn.parent);
        if (v.diskFull(null, 0, v.inodes[pn.parent].device)) return error.NoSpaceLeft;
        if (v.free_pages_len == 0) {
            v.hit(.pages_max);
            return error.NoSpaceLeft;
        }
        const ino = try v.link(pn.parent, pn.name, .symlink, 0o777);
        const n = v.write(ino, 0, target) catch unreachable; // one page is free
        assert(n == target.len);
        v.syncData(ino);
    }

    /// Copies the target of symlink `path` into `buffer`; returns its length.
    pub fn readLink(v: *Vfs, dir: InodeId, path: []const u8, buffer: []u8) Error!usize {
        const ino = try v.lookupEx(dir, path, false);
        if (v.inodes[ino].kind != .symlink) return error.NotLink;
        return v.read(ino, 0, buffer);
    }

    pub fn makeDir(v: *Vfs, dir: InodeId, path: []const u8) Error!InodeId {
        return v.makeDirAs(dir, path, 0o777);
    }

    /// `makeDir`, asking for the permission bits `mode`.
    pub fn makeDirAs(v: *Vfs, dir: InodeId, path: []const u8, mode: u12) Error!InodeId {
        const pn = try v.resolveParent(dir, path);
        if (v.findCur(pn.parent, pn.name) != null) return error.PathAlreadyExists;
        try v.mayCreateIn(pn.parent);
        return v.link(pn.parent, pn.name, .dir, mode);
    }

    pub const MakePathStatus = enum { existed, created };

    /// Creates every missing directory along `path`.
    pub fn makePath(v: *Vfs, dir: InodeId, path: []const u8) Error!MadePath {
        return v.makePathAs(dir, path, 0o777, true);
    }

    pub const MadePath = struct { inode: InodeId, status: MakePathStatus };

    /// `makePath`, asking for the permission bits `mode` for each. A
    /// symbolic link at the end of the path, to a directory too, is
    /// `NotDir` on POSIX unless `last_may_be_link`: std's `createDirPath`
    /// asks what is there without following it (found by the differential
    /// test of permissions). A link to nothing always is.
    pub fn makePathAs(v: *Vfs, dir: InodeId, path: []const u8, mode: u12, last_may_be_link: bool) Error!MadePath {
        var cur = v.startDir(dir, path);
        var rest = path;
        var status: MakePathStatus = .existed;
        while (v.nextComponent(rest)) |c| {
            rest = c.rest;
            if (std.mem.eql(u8, c.name, ".") or std.mem.eql(u8, c.name, "..")) {
                cur = try v.step(cur, c.name);
                continue;
            }
            const name = v.canonicalName(c.name);
            try v.validateName(name);
            if (v.inodes[cur].kind != .dir) return error.NotDir;
            try v.need(cur, .{ .execute = true });
            if (v.findCur(cur, name)) |idx| {
                const found = v.cur_dentries[idx].inode;
                cur = if (v.inodes[found].kind == .symlink) blk: {
                    if (v.persona.win32Names()) break :blk try v.lookupEx(cur, name, true);
                    if (!last_may_be_link and v.nextComponent(rest) == null) return error.NotDir;
                    break :blk v.walk(cur, name, true, v.nextComponent(rest) != null) catch |err| return if (err == error.FileNotFound) error.NotDir else err;
                } else found;
                if (v.inodes[cur].kind != .dir) return error.NotDir;
                status = .existed;
            } else {
                try v.mayCreateIn(cur);
                cur = try v.link(cur, name, .dir, mode);
                status = .created;
            }
        }
        return .{ .inode = cur, .status = status };
    }

    fn unlinkAt(v: *Vfs, parent: InodeId, idx: usize) void {
        const d = &v.cur_dentries[idx];
        const ino = d.inode;
        const name = d.nameSlice();
        v.journalAppend(v.makeOp(.unlink, ino, parent, name, parent, "", false));
        v.told(.{ .what = .removed, .ino = ino, .parent = parent, .name = name, .entry = @intCast(idx) });
        d.used = false;
        v.inodes[ino].cur_links -= 1;
        v.inodes[parent].mtime_ns = v.now_ns;
        v.maybeFree(ino);
    }

    pub fn deleteFile(v: *Vfs, dir: InodeId, path: []const u8) Error!void {
        const pn = try v.resolveParent(dir, path);
        const idx = v.findCur(pn.parent, pn.name) orelse return error.FileNotFound;
        const ino = v.cur_dentries[idx].inode;
        try v.mayRemoveFrom(pn.parent, ino);
        if (v.inodes[ino].kind == .dir) return error.IsDir;
        v.unlinkAt(pn.parent, idx);
    }

    pub fn deleteDir(v: *Vfs, dir: InodeId, path: []const u8) Error!void {
        const pn = try v.resolveParent(dir, path);
        const idx = v.findCur(pn.parent, pn.name) orelse return error.FileNotFound;
        const ino = v.cur_dentries[idx].inode;
        try v.mayRemoveFrom(pn.parent, ino);
        if (v.inodes[ino].kind != .dir) return error.NotDir;
        // A mount point is busy (`EBUSY`), empty or not.
        if (v.deviceRoot(ino)) return error.FileBusy;
        if (v.hasChildren(ino)) return error.DirNotEmpty;
        v.unlinkAt(pn.parent, idx);
    }

    /// Whether a handle is open on something under directory `dir` that
    /// still has a name: NTFS will not rename such a directory (Windows 11:
    /// `AccessDenied`, an open file or directory below it, at any depth;
    /// once that is deleted, the rename goes through).
    fn openBelow(v: *Vfs, dir: InodeId) bool {
        for (v.handles) |h| {
            if (!h.used or h.inode == dir) continue;
            if (v.inodes[h.inode].cur_links == 0) continue;
            if (v.isAncestor(dir, h.inode)) return true;
        }
        return false;
    }

    fn isAncestor(v: *Vfs, ancestor: InodeId, of: InodeId) bool {
        var cur = of;
        var steps: u32 = 0;
        while (steps < v.limits.inodes_max) : (steps += 1) {
            if (cur == ancestor) return true;
            if (cur == root_inode) return false;
            cur = v.inodes[cur].parent;
        }
        return false;
    }

    pub fn rename(v: *Vfs, old_dir: InodeId, old_path: []const u8, new_dir: InodeId, new_path: []const u8) Error!void {
        const src = try v.resolveParent(old_dir, old_path);
        const dst = try v.resolveParent(new_dir, new_path);
        // Linux compares the two parents' mounts before it looks either
        // name up (`do_renameat2`): a source that does not exist is still
        // `EXDEV`.
        if (v.inodes[src.parent].device != v.inodes[dst.parent].device) return error.CrossDevice;
        const src_idx = v.findCur(src.parent, src.name) orelse return error.FileNotFound;
        const ino = v.cur_dentries[src_idx].inode;
        const kind = v.inodes[ino].kind;
        // A mount point is not renamed, nor replaced (`EBUSY`), but Linux
        // finds that last: after a rename onto itself (nothing to do) and
        // after it has compared the two kinds.
        const src_busy = kind == .dir and v.deviceRoot(ino);
        if (kind == .dir and v.isAncestor(ino, dst.parent)) return error.BadPathName;
        if (kind == .dir and v.persona.mandatoryLocks() and v.openBelow(ino)) return error.AccessDenied;

        // A directory that changes its parent is written to (its `..`).
        const moves_dir = kind == .dir and src.parent != dst.parent;
        var replaced = false;
        if (v.findCur(dst.parent, dst.name) == null) {
            try v.mayRemoveFrom(src.parent, ino);
            try v.mayCreateIn(dst.parent);
            if (moves_dir) try v.need(ino, .{ .write = true });
            if (src_busy) return error.FileBusy;
        }
        if (v.findCur(dst.parent, dst.name)) |dst_idx| {
            if (dst_idx == src_idx) return;
            const victim = v.cur_dentries[dst_idx].inode;
            // Two names of one file: POSIX `rename` does nothing and both
            // names stay. Found by the differential test.
            if (victim == ino and !v.persona.win32Names()) return;
            const vkind = v.inodes[victim].kind;
            // Onto a directory the source lives under: Linux finds that
            // before it compares kinds, and calls it not empty; the BSD
            // kernels compare kinds first. Both found by the differential
            // test (`diff_fs_test.zig`), on Linux and on APFS.
            if (!v.persona.win32Names() and !(v.persona.renameComparesKindsFirst() and kind != .dir) and vkind == .dir and v.isAncestor(victim, src.parent)) return error.DirNotEmpty;
            try v.mayRemoveFrom(src.parent, ino);
            try v.mayRemoveFrom(dst.parent, victim);
            // Anything that is not a directory, a symbolic link included.
            if (kind != .dir and vkind == .dir) return error.IsDir;
            // A directory replaces only a directory: not a file, and on
            // POSIX not a symbolic link either (differential test).
            if (kind == .dir and (vkind == .file or (vkind == .symlink and !v.persona.win32Names()))) return error.NotDir;
            if (moves_dir) try v.need(ino, .{ .write = true });
            if (src_busy or (vkind == .dir and v.deviceRoot(victim))) return error.FileBusy;
            if (vkind == .dir and v.hasChildren(victim)) return error.DirNotEmpty;
            v.told(.{ .what = .moved, .ino = ino, .parent = src.parent, .name = src.name, .new_parent = dst.parent, .new_name = dst.name, .victim = victim, .entry = @intCast(dst_idx) });
            v.cur_dentries[dst_idx].used = false;
            v.inodes[victim].cur_links -= 1;
            v.toldIfGone(victim);
            // A full journal is committed now and not by the append below,
            // which would take the victim's change for one already out.
            if (v.journal_len == v.journal.len) v.commitJournal(v.journal_len);
            v.touch(victim);
            replaced = true;
            // The victim may be freed only after the journal op is appended,
            // because the op does not reference it (it is still dur-linked).
            v.maybeFree(victim);
        }
        if (!replaced) v.told(.{ .what = .moved, .ino = ino, .parent = src.parent, .name = src.name, .new_parent = dst.parent, .new_name = dst.name });
        if (replaced and v.persona.renameFlushesLength()) v.startWrite(ino);
        v.journalAppend(v.makeOp(.rename, ino, src.parent, src.name, dst.parent, dst.name, replaced));
        const d = &v.cur_dentries[src_idx];
        d.parent = dst.parent;
        d.name_len = @intCast(dst.name.len);
        @memcpy(d.name[0..dst.name.len], dst.name);
        d.short = 0;
        d.short = v.shortOrdinal(dst.parent, dst.name, src_idx);
        if (kind == .dir) v.inodes[ino].parent = dst.parent;
        v.inodes[src.parent].mtime_ns = v.now_ns;
        v.inodes[dst.parent].mtime_ns = v.now_ns;
    }

    // ------------------------------------------------------------------
    // Data

    pub fn read(v: *Vfs, ino: InodeId, offset: u64, buffer: []u8) usize {
        const i = &v.inodes[ino];
        if (offset >= i.cur_len_bytes) return 0;
        const n: usize = @intCast(@min(buffer.len, i.cur_len_bytes - offset));
        const slots = v.curSlots(ino);
        var done: usize = 0;
        while (done < n) {
            const pos = offset + done;
            const page_idx: usize = @intCast(pos / page_bytes);
            const in_page: usize = @intCast(pos % page_bytes);
            const chunk = @min(n - done, page_bytes - in_page);
            @memcpy(buffer[done..][0..chunk], v.pageData(slots[page_idx])[in_page..][0..chunk]);
            done += chunk;
        }
        return n;
    }

    pub fn write(v: *Vfs, ino: InodeId, offset: u64, data: []const u8) Error!usize {
        const cap: u64 = @as(u64, v.limits.file_pages_max) * page_bytes;
        if (offset >= cap and data.len > 0) {
            v.hit(.file_pages_max);
            return error.FileTooBig;
        }
        const n: usize = @intCast(@min(data.len, cap - offset));
        if (offset + n > v.inodes[ino].cur_len_bytes) v.dataReplaced(ino) else v.dataChanged(ino, @intCast(offset / page_bytes), pagesFor(offset + n));
        var done: usize = 0;
        while (done < n) {
            const pos = offset + done;
            const page_idx: usize = @intCast(pos / page_bytes);
            const in_page: usize = @intCast(pos % page_bytes);
            const chunk = @min(n - done, page_bytes - in_page);
            const p = v.writableCurPage(ino, page_idx) catch |err| {
                if (done > 0) break;
                return err;
            };
            @memcpy(v.pageData(p)[in_page..][0..chunk], data[done..][0..chunk]);
            done += chunk;
        }
        const i = &v.inodes[ino];
        const grew = offset + done > i.cur_len_bytes;
        const same_tick = if (v.persona.clockTickNs()) |tick| v.now_ns / tick == i.mtime_ns / tick else false;
        if (grew) v.lengthPassed(ino);
        i.cur_len_bytes = @max(i.cur_len_bytes, offset + done);
        i.mtime_ns = v.now_ns;
        if (grew or !same_tick) v.touch(ino);
        if (grew) v.touchData(ino);
        v.contentsChanged(ino);
        return done;
    }

    pub fn setLength(v: *Vfs, ino: InodeId, len_bytes: u64) Error!void {
        const cap: u64 = @as(u64, v.limits.file_pages_max) * page_bytes;
        if (len_bytes > cap) {
            v.hit(.file_pages_max);
            return error.FileTooBig;
        }
        const i = &v.inodes[ino];
        if (len_bytes != i.cur_len_bytes) v.dataReplaced(ino);
        if (len_bytes < i.cur_len_bytes) {
            // Keep the invariant: bytes at or beyond len in cur pages are zero.
            const keep = pagesFor(len_bytes);
            const slots = v.curSlots(ino);
            const in_page: usize = @intCast(len_bytes % page_bytes);
            if (in_page != 0 and slots[keep - 1] != 0) {
                const p = try v.writablePage(ino, keep - 1, false);
                @memset(v.pageData(p)[in_page..], 0);
            }
            for (slots[keep..pagesFor(i.cur_len_bytes)]) |*p| {
                v.pageUnref(p.*);
                p.* = 0;
            }
        }
        const resized = i.cur_len_bytes != len_bytes;
        if (resized) v.lengthPassed(ino);
        if (if (v.persona.resizeStartsWrite()) len_bytes <= i.cur_len_bytes and i.cur_len_bytes > 0 else len_bytes == 0) i.emptied = true;
        i.cur_len_bytes = len_bytes;
        i.mtime_ns = v.now_ns;
        v.touch(ino);
        if (resized) v.touchData(ino);
        v.contentsChanged(ino);
        if (resized and v.persona.resizeStartsWrite()) v.startWrite(ino);
    }

    /// Makes `ino`'s data durable (no metadata).
    fn syncData(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        const cur = v.curSlots(ino);
        const dur = v.durSlots(ino);
        const n = @max(pagesFor(i.cur_len_bytes), pagesFor(i.dur_len_bytes));
        for (cur[0..n], dur[0..n]) |c, *d| {
            if (c == d.*) continue;
            v.flushed_pages += 1;
            v.pageRef(c);
            v.pageUnref(d.*);
            d.* = c;
        }
        i.dur_len_bytes = i.cur_len_bytes;
        i.passed_len = 0;
        v.dropStarted(ino);
        v.dataSame(ino);
    }

    /// Makes `ino`'s length durable, and none of its data: what is new in
    /// it is zeros, or what was there.
    fn syncLength(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        if (i.dur_len_bytes == i.cur_len_bytes and i.passed_len == 0) return;
        // What a truncation since then took is not there any more.
        v.cutSynced(ino, @min(i.cur_len_bytes, v.cutAt(ino) orelse i.dur_len_bytes));
        i.dur_len_bytes = i.cur_len_bytes;
        i.passed_len = 0;
        v.dataReplaced(ino);
        // Not a change of the file: a second rename still finds it as it was.
        i.changes -%= 1;
    }

    /// The least length a file had since its last sync, if that is less
    /// than the synced one: what the sync kept past it was given back, and
    /// a crash that keeps the truncation leaves zeros there or what was
    /// written since.
    pub fn cutAt(v: *const Vfs, ino: InodeId) ?u64 {
        const i = &v.inodes[ino];
        return if (i.passed_len > 0 and i.passed[0] < i.dur_len_bytes) i.passed[0] else null;
    }

    /// The durable bytes from `len` on become zeros; not its length.
    fn cutSynced(v: *Vfs, ino: InodeId, len: u64) void {
        const i = &v.inodes[ino];
        if (len >= i.dur_len_bytes) return;
        const dur = v.durSlots(ino);
        const in_page: usize = @intCast(len % page_bytes);
        if (in_page != 0) {
            const d = &dur[@intCast(len / page_bytes)];
            if (d.* != 0 and !std.mem.allEqual(u8, v.pageData(d.*)[in_page..], 0)) {
                const result = if (v.pageAlloc()) |fresh| blk: {
                    @memcpy(v.pageData(fresh)[0..in_page], v.pageData(d.*)[0..in_page]);
                    @memset(v.pageData(fresh)[in_page..], 0);
                    break :blk fresh;
                } else |_| blk: {
                    // No page is free: what is there now, all of it.
                    const c = v.curSlots(ino)[@intCast(len / page_bytes)];
                    // The same page, as after a crash, and nobody else's: cut
                    // where it is.
                    if (c == d.* and v.page_refs[c] == 2) @memset(v.pageData(c)[in_page..], 0);
                    v.pageRef(c);
                    break :blk c;
                };
                v.pageUnref(d.*);
                d.* = result;
            }
        }
        for (dur[pagesFor(len)..pagesFor(i.dur_len_bytes)]) |*d| {
            v.pageUnref(d.*);
            d.* = 0;
        }
    }

    /// Zeros past the durable length in its last page.
    fn cutTail(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        const len = i.dur_len_bytes;
        i.dur_len_bytes = @as(u64, pagesFor(len)) * page_bytes;
        v.cutSynced(ino, len);
        i.dur_len_bytes = len;
    }

    /// What the last sync left of the file, into `buf`; its length.
    pub fn readSynced(v: *Vfs, ino: InodeId, buf: []u8) usize {
        const len: usize = @intCast(@min(v.inodes[ino].dur_len_bytes, buf.len));
        var at: usize = 0;
        while (at < len) : (at += page_bytes) {
            const n = @min(page_bytes, len - at);
            @memcpy(buf[at..][0..n], v.pageData(v.durSlots(ino)[at / page_bytes])[0..n]);
        }
        return len;
    }

    /// `fsync`. Commits data, and metadata according to the persona.
    pub fn sync(v: *Vfs, ino: InodeId) void {
        v.syncAs(ino, false);
    }

    /// `fdatasync`. As `sync`, but where a file's `fsync` commits the
    /// journal only for a change of the file's own
    /// (`Persona.syncNeedsOwnChange`), fewer changes count: the file's
    /// creation and a change of its length. A write inside the file's
    /// length and a change to its names do not. Seen on ext4
    /// (`docs/power-cut.md`). A write into a hole commits there too (row
    /// 4q) and does not count here, which loses more. Of a directory it
    /// is `sync`.
    pub fn dataSync(v: *Vfs, ino: InodeId) void {
        v.syncAs(ino, true);
    }

    fn syncAs(v: *Vfs, ino: InodeId, data_only: bool) void {
        v.timedCommit();
        const i = &v.inodes[ino];
        // Its own change is waiting: made since the last commit of
        // everything. Data written before that commit does not count,
        // though this `fsync` is what writes it.
        const seq = if (data_only and i.kind == .file) i.data_seq else i.touch_seq;
        const changed = seq == v.commit_seq;
        const own = changed or if (i.kind == .dir) !v.persona.dirSyncNeedsOwnChange() else !v.persona.syncNeedsOwnChange();
        const may_commit = i.kind == .file and (v.needsBlocks(ino) or data_only and v.persona.dataSyncMayCommit() and v.mayWait(i.touch_seq));
        if (i.kind == .file) v.syncData(ino);
        if (v.persona.fileSyncCommitsJournal()) {
            if (own) {
                v.commitJournal(v.journal_len);
            } else {
                // Its change went out with the periodic commit, and what
                // came after did not.
                var upto = if (v.timedNames(ino)) v.timed_len else 0;
                // Its change waited when another sync may have committed
                // it (below): that one did, or this one does.
                for (v.bumps[0..v.bumps_len]) |b| {
                    if (seq >= b.seq and seq <= b.last) upto = @max(upto, b.len);
                }
                // Nothing to commit is no commit: what waits still waits.
                if (upto > 0) v.commitJournal(upto);
            }
            // Data that needs new blocks or a new length commits after all,
            // which was seen as well; so does `Persona.dataSyncMayCommit`.
            // Whether it did is not known here, so
            // nothing counts on it, and nothing on what waited before it
            // to be waiting still.
            if (!own and may_commit) {
                const seq_now = v.commit_seq;
                v.commit_seq += 1;
                // With no new change since the last, the two say the same.
                if (v.bumps_len > 0 and v.bumps[v.bumps_len - 1].len == v.journal_len) {
                    v.bumps[v.bumps_len - 1].last = seq_now;
                    return;
                }
                // None is forgotten: a directory's `fsync` would then find
                // no change of its own and keep nothing. The two oldest
                // become one, with the more of what they may have kept.
                if (v.bumps_len == v.bumps.len) {
                    v.bumps[1].seq = v.bumps[0].seq;
                    std.mem.copyForwards(Bump, v.bumps[0 .. v.bumps.len - 1], v.bumps[1..]);
                    v.bumps_len -= 1;
                }
                v.bumps[v.bumps_len] = .{ .seq = seq_now, .last = seq_now, .len = v.journal_len };
                v.bumps_len += 1;
            }
            return;
        }
        if (i.kind != .dir) {
            if (!data_only) v.commitAttrs(ino);
            return;
        }
        // posix_strict: commit through the last op that touches this directory.
        var last: u32 = 0;
        var k: u32 = 0;
        while (k < v.journal_len) : (k += 1) {
            const op = &v.journal[k];
            if (op.parent == ino or op.parent2 == ino) last = k + 1;
        }
        v.commitJournal(last);
    }

    /// Whether writing the file out needs a new block or a new length: of
    /// a write inside what it has on disk it needs neither.
    fn needsBlocks(v: *Vfs, ino: InodeId) bool {
        const i = &v.inodes[ino];
        if (i.cur_len_bytes != i.dur_len_bytes or i.passed_len > 0) return true;
        const n = pagesFor(i.cur_len_bytes);
        for (v.curSlots(ino)[0..n], v.durSlots(ino)[0..n]) |c, d| if (c != 0 and d == 0) return true;
        return false;
    }

    /// posix_strict: the changes of the file's own owner and bits go out
    /// with its `fsync`, and nothing else in the journal does.
    fn commitAttrs(v: *Vfs, ino: InodeId) void {
        const timed = v.timed_len;
        var kept: u32 = 0;
        var k: u32 = 0;
        while (k < v.journal_len) : (k += 1) {
            const op = v.journal[k];
            if (op.kind == .attrs and op.inode == ino) {
                v.applyOp(&op);
                v.dropOp(&op);
                if (k < timed) v.timed_len -= 1;
                continue;
            }
            v.journal[kept] = op;
            kept += 1;
        }
        v.journal_len = kept;
    }

    /// How many of the file's pages the next `sync` writes: those, inside
    /// its length, that are not the durable ones.
    pub fn changedPages(v: *Vfs, ino: InodeId) usize {
        const n = pagesFor(v.inodes[ino].cur_len_bytes);
        var count: usize = 0;
        for (v.curSlots(ino)[0..n], v.durSlots(ino)[0..n]) |c, d| count += @intFromBool(c != d);
        return count;
    }

    /// The `k`th of `changedPages`.
    pub fn changedPage(v: *Vfs, ino: InodeId, k: usize) usize {
        const n = pagesFor(v.inodes[ino].cur_len_bytes);
        var left = k;
        for (v.curSlots(ino)[0..n], v.durSlots(ino)[0..n], 0..) |c, d, i| {
            if (c == d) continue;
            if (left == 0) return i;
            left -= 1;
        }
        unreachable; // k < changedPages
    }

    /// The pages the file's length takes, and the bytes of it in `page`.
    pub fn filePages(v: *const Vfs, ino: InodeId) usize {
        return pagesFor(v.inodes[ino].cur_len_bytes);
    }
    pub fn bytesInPage(v: *const Vfs, ino: InodeId, page: usize) usize {
        return @intCast(@min(page_bytes, v.inodes[ino].cur_len_bytes - @as(u64, page) * page_bytes));
    }

    /// The current page `page` of `ino` put back to what the disk holds
    /// there: a write of it that never arrived. For just before a `sync`.
    /// `error.NoSpaceLeft`: no page is free to do it with, and nothing
    /// changed.
    pub fn revertPage(v: *Vfs, ino: InodeId, page: usize) Error!void {
        const p = try v.writablePage(ino, page, false);
        const n = v.bytesInPage(ino, page);
        const held = v.pageData(v.durSlots(ino)[page]);
        const data = v.pageData(p);
        @memcpy(data[0..n], held[0..n]);
        @memset(data[n..], 0);
        v.dataChanged(ino, page, page + 1);
    }

    /// The current page `from` copied over the current page `to`, inside
    /// the file's length.
    pub fn copyPage(v: *Vfs, ino: InodeId, from: usize, to: usize) Error!void {
        const p = try v.writablePage(ino, to, false);
        const n = v.bytesInPage(ino, to);
        @memcpy(v.pageData(p)[0..n], v.pageData(v.curSlots(ino)[from])[0..n]);
        v.dataChanged(ino, to, to + 1);
    }

    /// One bit of the current page `page` changed.
    pub fn flipBit(v: *Vfs, ino: InodeId, page: usize, bit: usize) Error!void {
        const p = try v.writablePage(ino, page, false);
        v.pageData(p)[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        v.dataChanged(ino, page, page + 1);
    }

    pub fn isDirty(v: *Vfs, ino: InodeId) bool {
        const i = &v.inodes[ino];
        if (i.cur_len_bytes != i.dur_len_bytes or i.passed_len > 0) return true;
        const n = pagesFor(i.cur_len_bytes);
        return !std.mem.eql(u32, v.curSlots(ino)[0..n], v.durSlots(ino)[0..n]);
    }

    // ------------------------------------------------------------------
    // Handles

    pub fn encodeHandle(v: *const Vfs, slot: u32) u32 {
        return (@as(u32, v.epoch & 0x3FFF) << 16) | (slot + 1);
    }

    pub fn decodeHandle(v: *const Vfs, value: u32) Error!u32 {
        const slot_plus = value & 0xFFFF;
        if (slot_plus == 0 or slot_plus > v.handles.len) return error.InvalidHandle;
        const slot = slot_plus - 1;
        const h = &v.handles[slot];
        if (!h.used) return error.InvalidHandle;
        if (h.epoch != @as(u16, @intCast(value >> 16))) return error.InvalidHandle;
        return slot;
    }

    /// Whether `count` more handles can be opened: asked before an
    /// operation that makes or truncates a file and then opens it, which
    /// must do neither when the open would be refused (Linux takes the
    /// descriptor number first).
    pub fn handlesFree(v: *const Vfs, count: u32) Error!void {
        try v.openFilesFree(count);
        var open: u32 = 0;
        for (v.handles) |*h| open += @intFromBool(h.used);
        if (open + count > v.handles.len) {
            v.hit(.handles_max);
            return error.ProcessFdQuotaExceeded;
        }
    }

    /// Whether the test's limit of open files lets `count` more
    /// descriptors be made, of any kind: asked for a file by
    /// `handlesFree`, and by whoever makes a socket or a pipe.
    pub fn openFilesFree(v: *const Vfs, count: u32) Error!void {
        const max = v.resources.open_files orelse return;
        var open: i64 = 0;
        for (v.handles) |*h| open += @intFromBool(h.used);
        if (v.resource_hook) |h| if (h.others) |f| {
            open += f(h.ctx, v);
        };
        if (open + count > max) {
            v.refused(.open_files, max, 0);
            return error.ProcessFdQuotaExceeded;
        }
    }

    pub fn openHandle(v: *Vfs, ino: InodeId, readable: bool, writable: bool) Error!u32 {
        try v.openFilesFree(1);
        for (v.handles, 0..) |*h, idx| {
            if (h.used) continue;
            h.* = .{
                .used = true,
                .inode = ino,
                .epoch = v.epoch & 0x3FFF,
                .pos = 0,
                .readable = readable,
                .writable = writable,
                .entry = v.last_entry,
            };
            v.inodes[ino].open_count += 1;
            return v.encodeHandle(@intCast(idx));
        }
        v.hit(.handles_max);
        return error.ProcessFdQuotaExceeded;
    }

    pub fn handle(v: *Vfs, value: u32) Error!*Handle {
        const slot = try v.decodeHandle(value);
        return &v.handles[slot];
    }

    /// One holder lets go of the handle; it closes with the last.
    pub fn closeHandle(v: *Vfs, value: u32) void {
        const slot = v.decodeHandle(value) catch return;
        const h = &v.handles[slot];
        if (h.refs > 1) {
            h.refs -= 1;
            return;
        }
        const ino = h.inode;
        h.used = false;
        v.inodes[ino].open_count -= 1;
        if (h.writable and v.inodes[ino].emptied) {
            v.inodes[ino].emptied = false;
            v.startWrite(ino);
        }
        v.toldIfGone(ino);
        v.maybeFree(ino);
    }

    // ------------------------------------------------------------------
    // Directory listing and locks

    pub const Child = struct { name: []const u8, inode: InodeId, kind: Kind };

    /// The entry in dentry slot `slot` if it is a child of `dir`.
    pub fn childAt(v: *const Vfs, dir: InodeId, slot: usize) ?Child {
        const d = &v.cur_dentries[slot];
        if (!d.used or d.parent != dir) return null;
        return .{ .name = d.nameSlice(), .inode = d.inode, .kind = v.inodes[d.inode].kind };
    }

    pub fn dentrySlots(v: *const Vfs) usize {
        return v.cur_dentries.len;
    }

    /// Forgets the outer locks on `ino`, and those that ended by `now_ns`.
    fn outerForget(v: *Vfs, ino: ?InodeId, now_ns: u64) void {
        var kept: u8 = 0;
        for (v.outer[0..v.outer_len]) |l| {
            if (l.ino == ino or l.until_ns <= now_ns) continue;
            v.outer[kept] = l;
            kept += 1;
        }
        v.outer_len = kept;
    }

    /// Another program has a lock on `ino` until then. Null: there is no
    /// room for one more.
    pub fn outerAdd(v: *Vfs, lock: OuterLock, now_ns: u64) ?void {
        v.outerForget(null, now_ns);
        if (v.outer_len == outer_max) return null;
        v.outer[v.outer_len] = lock;
        v.outer_len += 1;
    }

    /// Until when an outer lock on `ino` is in the way of one of this kind
    /// (`maxInt`: for ever); null: none is.
    pub fn outerBlocks(v: *const Vfs, ino: InodeId, exclusive: bool, now_ns: u64) ?u64 {
        var until: ?u64 = null;
        for (v.outer[0..v.outer_len]) |*l| {
            if (l.ino != ino or l.until_ns <= now_ns or !(exclusive or l.exclusive)) continue;
            until = @max(until orelse 0, l.until_ns);
        }
        return until;
    }

    /// True if a handle other than `value` holds a lock on the same inode
    /// that is incompatible with `want`.
    pub fn lockConflicts(v: *const Vfs, value: u32, want: LockKind) bool {
        const self = v.decodeHandle(value) catch return false;
        const ino = v.handles[self].inode;
        for (v.handles, 0..) |*h, i| {
            if (!h.used or i == self or h.inode != ino) continue;
            if (h.lock == .exclusive) return true;
            if (h.lock == .shared and want == .exclusive) return true;
        }
        return false;
    }

    /// True if a handle other than `value` holds an exclusive lock on its
    /// inode (Windows mandatory locking blocks I/O through other handles).
    pub fn lockedByOther(v: *const Vfs, value: u32) bool {
        const self = v.decodeHandle(value) catch return false;
        const ino = v.handles[self].inode;
        for (v.handles, 0..) |*h, i| {
            if (h.used and i != self and h.inode == ino and h.lock == .exclusive) return true;
        }
        return false;
    }
    pub fn openHandleCount(v: *const Vfs) u32 {
        var n: u32 = 0;
        for (v.handles) |h| {
            if (h.used) n += 1;
        }
        return n;
    }

    // ------------------------------------------------------------------
    // Crash

    pub const Leaves = struct { survival: Survival, keep: Keep };

    /// What a power loss now would put at risk: name changes not
    /// committed, and files' unsynced data. The names decide whose data
    /// that is: a file without a name after the crash has none, and a name
    /// change that replaced a file may take the data with it.
    pub const Risk = struct {
        names: bool = false,
        /// Data that could be lost if every name change is kept, ...
        data_names_kept: bool = false,
        /// ... and if every one is lost.
        data_names_lost: bool = false,

        /// What a power loss can leave, but a part, and what to keep for
        /// it, the worst first.
        pub fn leaves(r: Risk, buf: *[4]Leaves) []const Leaves {
            var l: std.ArrayList(Leaves) = .initBuffer(buf);
            if (r.names or r.data_names_kept) {
                l.appendAssumeCapacity(.{ .survival = .lost, .keep = .nothing });
                if (r.names and r.data_names_kept) l.appendAssumeCapacity(.{ .survival = .names_only, .keep = .names });
                if (r.names and r.data_names_lost) l.appendAssumeCapacity(.{ .survival = .data_only, .keep = .data });
                l.appendAssumeCapacity(.{ .survival = .kept, .keep = .all });
            } else l.appendAssumeCapacity(.{ .survival = .clean, .keep = .drawn });
            return l.items;
        }
    };

    pub fn atRisk(v: *Vfs, metadata_loss: bool) Risk {
        var r: Risk = .{ .names = metadata_loss and v.journal_len > 0 };
        for (v.inodes, 0..) |*i, idx| {
            if (i.kind != .file or (i.cur_links == 0 and i.dur_links == 0)) continue;
            // One file is enough for each answer, so a file is looked at
            // only for one not known yet.
            const lost = i.dur_links > 0 and !r.data_names_lost;
            const kept = i.cur_links > 0 and !r.data_names_kept;
            if (!lost and !kept) continue;
            const ino: InodeId = @intCast(idx);
            if (!v.dataDiffers(ino) and !v.passedOver(ino)) continue;
            if (lost) r.data_names_lost = true;
            if (kept and !v.flushedByRename(ino) and !(v.lengthFlushedByRename(ino) and !v.bytesDiffer(ino) and v.startedDiffers(ino) == null)) r.data_names_kept = true;
        }
        return r;
    }

    /// Whether committing the journal writes this file's data out.
    fn flushedByRename(v: *const Vfs, ino: InodeId) bool {
        return v.persona.renameFlushesData() and v.replacesUnchanged(ino);
    }

    /// Whether it writes this file's length out.
    fn lengthFlushedByRename(v: *const Vfs, ino: InodeId) bool {
        return v.persona.renameFlushesLength() and v.replacesUnchanged(ino);
    }

    /// Whether the file, with only its length written out, holds other
    /// bytes than it does now.
    fn bytesDiffer(v: *Vfs, ino: InodeId) bool {
        const i = &v.inodes[ino];
        const cut = @min(i.cur_len_bytes, v.cutAt(ino) orelse i.dur_len_bytes);
        for (0..pagesFor(i.cur_len_bytes)) |p| {
            const from = @as(u64, p) * page_bytes;
            const len: usize = @intCast(@min(page_bytes, i.cur_len_bytes - from));
            const kept: usize = @intCast(std.math.clamp(cut -| from, 0, len));
            const c = v.pageData(v.curSlots(ino)[p]);
            const o = v.pageData(v.durSlots(ino)[p]);
            if (!std.mem.eql(u8, c[0..kept], o[0..kept]) or !std.mem.allEqual(u8, c[kept..len], 0)) return true;
        }
        return false;
    }

    /// A rename of the file over another waits, and it has not changed
    /// since.
    fn replacesUnchanged(v: *const Vfs, ino: InodeId) bool {
        for (v.journal[0..v.journal_len]) |*op| {
            if (op.kind == .rename and op.replaced_existing and op.inode == ino and op.changes == v.inodes[ino].changes) return true;
        }
        return false;
    }

    /// Whether a file's unsynced contents are other bytes than the synced
    /// ones (`isDirty`: other pages, perhaps with the same bytes). Asked at
    /// each operation a directed run could crash at, so the answer is kept
    /// until the file's data changes, and then only the pages written since
    /// are compared.
    fn dataDiffers(v: *Vfs, ino: InodeId) bool {
        const i = &v.inodes[ino];
        if (i.differs == .unknown) i.differs = if (v.compareData(ino)) .yes else .no;
        return i.differs == .yes;
    }

    fn compareData(v: *Vfs, ino: InodeId) bool {
        const i = &v.inodes[ino];
        if (i.cur_len_bytes != i.dur_len_bytes) return true;
        const n = pagesFor(i.cur_len_bytes);
        if (i.differs_at < n and v.pageDiffers(ino, i.differs_at)) return true;
        while (i.check_from < @min(i.check_to, n)) : (i.check_from += 1) {
            if (!v.pageDiffers(ino, i.check_from)) continue;
            i.differs_at = i.check_from;
            return true;
        }
        v.dataSame(ino);
        return false;
    }

    /// Whether page `p` holds other bytes in the two views of `ino`, of one
    /// length.
    fn pageDiffers(v: *Vfs, ino: InodeId, p: usize) bool {
        const c = v.curSlots(ino)[p];
        const o = v.durSlots(ino)[p];
        if (c == o) return false;
        const len: usize = @intCast(@min(page_bytes, v.inodes[ino].cur_len_bytes - @as(u64, p) * page_bytes));
        return !std.mem.eql(u8, v.pageData(c)[0..len], v.pageData(o)[0..len]);
    }

    pub fn crash(v: *Vfs, mode: CrashMode, d: *decide.Decider, torn_writes: bool, metadata_loss: bool) CrashReport {
        return v.crashKeeping(mode, d, torn_writes, metadata_loss, .drawn);
    }

    /// `crash`, where a power loss keeps what `keep` says instead of what
    /// it draws.
    pub fn crashKeeping(v: *Vfs, mode: CrashMode, d: *decide.Decider, torn_writes: bool, metadata_loss: bool, keep: Keep) CrashReport {
        var report: CrashReport = .{ .journal_ops_pending = v.journal_len };

        // Close every handle: open counts drop to zero.
        for (v.handles) |*h| {
            if (!h.used) continue;
            h.used = false;
            v.inodes[h.inode].open_count -= 1;
        }

        switch (mode) {
            .process_crash => {
                report.journal_ops_kept = v.journal_len;
                v.commitJournal(v.journal_len);
                for (v.inodes, 0..) |*i, idx| {
                    if (i.kind == .file) v.syncData(@intCast(idx));
                }
            },
            .power_loss => {
                // The other programs are gone too.
                v.outer_len = 0;
                // 1. Metadata.
                if (metadata_loss) report.names_at_risk = v.journal_len;
                if (!metadata_loss) {
                    report.journal_ops_kept = v.journal_len;
                    v.commitJournal(v.journal_len);
                } else if (keep.losesNames()) |lose| {
                    report.journal_ops_kept = if (lose) 0 else v.journal_len;
                    v.commitJournal(report.journal_ops_kept);
                } else if (v.persona.journalPrefixOnCrash()) {
                    // Decisions are phrased so that 0 means "survives" (M3 shrinking).
                    const kept: u32 = v.journal_len - @as(u32, @intCast(d.uniform(.crash, @as(u64, v.journal_len) + 1)));
                    report.journal_ops_kept = kept;
                    v.commitJournal(kept);
                } else {
                    var k: u32 = 0;
                    while (k < v.journal_len) : (k += 1) {
                        if (!d.boolean(.crash)) {
                            v.applyOp(&v.journal[k]);
                            report.journal_ops_kept += 1;
                        }
                    }
                }
                var k: u32 = 0;
                while (k < v.journal_len) : (k += 1) v.dropOp(&v.journal[k]);
                v.journal_len = 0;

                // 2. Data.
                for (v.inodes, 0..) |*i, idx| {
                    if (i.kind != .file) continue;
                    const ino: InodeId = @intCast(idx);
                    if (!v.isDirty(ino)) continue;
                    report.inodes_dirty += 1;
                    if (v.tearInode(ino, d, torn_writes and !v.persona.atomicWrites(), keep, &report)) report.inodes_torn += 1;
                }
            },
        }

        // 3. Rebuild the volatile namespace from the durable one and collect orphans.
        report.inodes_orphaned = v.rebuildFromDurable();
        v.dropLostDevices();
        v.epoch +%= 1;
        v.commit_seq += 1;
        v.txn_start_ns = no_txn;
        v.timed_len = 0;
        v.bumps_len = 0;
        for (v.inodes) |*i| i.emptied = false;
        return report;
    }

    /// One choice about unsynced data: whether the new is lost.
    /// `matters`: the file keeps a name, and the two differ.
    fn losesData(d: *decide.Decider, keep: Keep, report: *CrashReport, matters: bool) bool {
        const lose = keep.losesData() orelse d.boolean(.crash);
        if (matters) {
            report.data_choices += 1;
            report.data_lost += @intFromBool(lose);
        }
        return lose;
    }

    /// The `k`th length a crash can leave a file whose newest one is lost:
    /// the synced one, one it had since, or, where a write made it longer,
    /// as many whole pages as had gone out. Null: no more.
    pub fn olderLength(v: *const Vfs, ino: InodeId, k: usize) ?u64 {
        const i = &v.inodes[ino];
        if (k == 0) return i.dur_len_bytes;
        const passed = i.passed[0..i.passed_len];
        if (k <= passed.len) return passed[k - 1];
        const least = if (passed.len > 0) @min(passed[0], i.dur_len_bytes) else i.dur_len_bytes;
        const end = (least / page_bytes + k - passed.len) * page_bytes;
        return if (end < i.cur_len_bytes) end else null;
    }

    /// Draws only when there is a choice.
    fn lengthLeft(v: *const Vfs, ino: InodeId, d: *decide.Decider, keep: Keep) u64 {
        const i = &v.inodes[ino];
        var n: usize = i.passed_len + @as(usize, @intCast(i.cur_len_bytes / page_bytes)) + 1;
        while (v.olderLength(ino, n - 1) == null) n -= 1;
        if (keep != .drawn) return v.cutAt(ino) orelse i.dur_len_bytes;
        if (n == 1) return i.dur_len_bytes;
        return v.olderLength(ino, @intCast(d.uniform(.crash, n))).?;
    }

    /// Decides what survives of an unsynced file. Returns true if the result
    /// mixes old and new contents.
    fn tearInode(v: *Vfs, ino: InodeId, d: *decide.Decider, torn_writes: bool, keep: Keep, report: *CrashReport) bool {
        const i = &v.inodes[ino];
        // The names are settled: the durable ones are what is left.
        const named = i.dur_links > 0;
        if (!torn_writes) {
            if (!losesData(d, keep, report, named and (v.passedOver(ino) or v.dataDiffers(ino)))) {
                v.syncData(ino);
            } else if (i.started > 0 and (if (keep == .drawn) d.boolean(.crash) else !v.dataDiffers(ino) and v.cutAt(ino) == null)) {
                // What had gone out before it was written again.
                const n = pagesFor(@max(i.cur_len_bytes, i.dur_len_bytes));
                const started = v.startedSlots(ino, if (keep == .drawn) @intCast(d.uniform(.crash, i.started)) else v.startedDiffers(ino) orelse 0).?;
                const len = @min(i.cur_len_bytes, started.len * page_bytes);
                // None past the length: a file made longer later would show it.
                for (v.durSlots(ino)[0..@max(n, started.len)], 0..) |*p, k| {
                    const s = if (k < started.len and k < pagesFor(len)) started[k] else 0;
                    v.pageRef(s);
                    v.pageUnref(p.*);
                    p.* = s;
                }
                i.dur_len_bytes = len;
                // First, for the pages that it gives back.
                v.resetCurToDur(ino);
                v.cutTail(ino);
            } else if (v.cutAt(ino)) |len| if (keep != .drawn or d.boolean(.crash)) {
                // Cut short, and what was written after that lost. Of the
                // other lengths it is not known which bytes went with them.
                v.resetCurToDur(ino);
                v.cutSynced(ino, len);
                i.dur_len_bytes = len;
            };
            v.resetCurToDur(ino);
            return false;
        }
        // A length it had since may be left though it has the synced one again.
        const other_len = v.cutAt(ino) != null or i.cur_len_bytes != i.dur_len_bytes or keep == .drawn and i.passed_len > 0;
        const new_len = if (!losesData(d, keep, report, named and other_len)) i.cur_len_bytes else v.lengthLeft(ino, d, keep);
        const old_len = i.dur_len_bytes;
        // What the last sync kept past the least length since: there, or
        // gone with the truncation.
        const old_end = if (v.cutAt(ino)) |len| (if (keep == .drawn and new_len > len and d.boolean(.crash)) len else old_len) else old_len;
        // Where data is lost, what is there: the synced state (0), one that
        // had gone out before the file was written again, or by sectors
        // any of them.
        const states: usize = @as(usize, i.started) + 1;
        const older: usize = if (states == 1)
            0
        else if (keep == .drawn)
            @intCast(d.uniform(.crash, states + 1))
        else if (v.cutAt(ino) == null and !v.dataDiffers(ino))
            (if (v.startedDiffers(ino)) |k| k + 1 else 0)
        else
            0;
        const cur = v.curSlots(ino);
        const dur = v.durSlots(ino);
        var n = @max(pagesFor(i.cur_len_bytes), pagesFor(i.dur_len_bytes));
        for (0..i.started) |k| n = @max(n, v.startedSlots(ino, k).?.len);
        const keep_pages = pagesFor(new_len);
        var mixed = false;
        var p: usize = 0;
        while (p < n) : (p += 1) {
            const c = cur[p];
            const o = dur[p];
            var result: u32 = o;
            var fresh_page = false;
            if (p >= keep_pages) {
                result = 0;
            } else {
                const buf = &v.scratch_page;
                var any_new = false;
                var any_old = false;
                var s: usize = 0;
                while (s < sectors_per_page) : (s += 1) {
                    const off = s * sector_bytes;
                    const abs: u64 = @as(u64, p) * page_bytes + off;
                    var old: [sector_bytes]u8 = @splat(0);
                    const from: usize = if (older < states) older else @intCast(d.uniform(.crash, states));
                    const same = c == o and from == 0;
                    if (from == 0) {
                        const old_n: usize = @intCast(@min(sector_bytes, old_end -| abs));
                        @memcpy(old[0..old_n], v.pageData(o)[off..][0..old_n]);
                    } else {
                        const started = v.startedSlots(ino, from - 1).?;
                        if (p < started.len) @memcpy(&old, v.pageData(started[p])[off..][0..sector_bytes]);
                    }
                    const differs = named and !same and abs < new_len and blk: {
                        const len: usize = @intCast(@min(sector_bytes, new_len - abs));
                        break :blk !std.mem.eql(u8, v.pageData(c)[off..][0..len], old[0..len]);
                    };
                    const take_new = same or !losesData(d, keep, report, differs);
                    if (take_new) {
                        @memcpy(buf[off..][0..sector_bytes], v.pageData(c)[off..][0..sector_bytes]);
                        any_new = true;
                    } else {
                        @memcpy(buf[off..][0..sector_bytes], &old);
                        any_old = true;
                    }
                }
                if (any_new and any_old) mixed = true;
                // Zero everything at or beyond the surviving length.
                const page_start: u64 = @as(u64, p) * page_bytes;
                if (new_len < page_start + page_bytes) {
                    const tail: usize = @intCast(new_len - page_start);
                    @memset(buf[tail..], 0);
                }
                if (std.mem.eql(u8, buf, v.pageData(c))) {
                    result = c;
                } else if (std.mem.eql(u8, buf, v.pageData(o))) {
                    result = o;
                } else if (std.mem.allEqual(u8, buf, 0)) {
                    result = 0;
                } else if (v.pageAlloc()) |fresh| {
                    @memcpy(v.pageData(fresh), buf);
                    result = fresh;
                    fresh_page = true;
                } else |_| {
                    // No page is free. One that only this file has is about
                    // to be given back: it is used again. Else the new data
                    // is lost.
                    result = o;
                    for ([_]u32{ c, o }) |own| {
                        if (own == 0 or v.page_refs[own] != @as(u16, if (c == o) 2 else 1)) continue;
                        @memcpy(v.pageData(own), buf);
                        result = own;
                        break;
                    }
                }
            }
            // Install `result` into both views. Take the new references before
            // dropping the old ones, since `result` may equal `c` or `o`.
            // A fresh page already carries one reference from `pageAlloc`.
            if (!fresh_page) v.pageRef(result);
            v.pageRef(result);
            v.pageUnref(c);
            v.pageUnref(o);
            cur[p] = result;
            dur[p] = result;
        }
        i.cur_len_bytes = new_len;
        i.dur_len_bytes = new_len;
        i.passed_len = 0;
        v.dropStarted(ino);
        v.dataSame(ino);
        return mixed;
    }

    fn resetCurToDur(v: *Vfs, ino: InodeId) void {
        const i = &v.inodes[ino];
        const cur = v.curSlots(ino);
        const dur = v.durSlots(ino);
        const n = @max(pagesFor(i.cur_len_bytes), pagesFor(i.dur_len_bytes));
        for (cur[0..n], dur[0..n]) |*c, dp| {
            if (c.* == dp) continue;
            v.pageRef(dp);
            v.pageUnref(c.*);
            c.* = dp;
        }
        i.cur_len_bytes = i.dur_len_bytes;
        i.passed_len = 0;
        v.dropStarted(ino);
        v.dataSame(ino);
    }

    /// cur namespace := dur namespace; frees inodes unreachable from root.
    fn rebuildFromDurable(v: *Vfs) u32 {
        // Reachability over durable dentries (iterative fixed point).
        const reach = v.gpa.alloc(bool, v.inodes.len) catch @panic("tardis: out of memory during crash");
        defer v.gpa.free(reach);
        @memset(reach, false);
        reach[root_inode] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (v.dur_dentries[0..v.dur_hwm]) |*dd| {
                if (!dd.used or !reach[dd.parent] or reach[dd.inode]) continue;
                reach[dd.inode] = true;
                changed = true;
            }
        }
        for (v.dur_dentries[0..v.dur_hwm], 0..) |*dd, idx| {
            if (dd.used and !reach[dd.parent]) v.durRemove(idx);
        }

        // Rebuild cur dentries.
        for (v.cur_dentries[0..v.cur_hwm]) |*cd| cd.used = false;
        for (v.inodes) |*i| i.cur_links = 0;
        var out: usize = 0;
        for (v.dur_dentries[0..v.dur_hwm]) |*dd| {
            if (!dd.used) continue;
            v.cur_dentries[out] = dd.*;
            out += 1;
            const i = &v.inodes[dd.inode];
            i.cur_links += 1;
            if (i.kind == .dir) i.parent = dd.parent;
        }
        v.cur_hwm = out;
        v.inodes[root_inode].cur_links = 1;
        v.inodes[root_inode].attrs = v.inodes[root_inode].dur_attrs;
        // Short names are not journaled: they are given again, in entry
        // order (NTFS keeps them on disk, so an ordinal can differ after a
        // crash here where it would not on a real volume).
        for (v.cur_dentries[0..out], 0..) |*cd, idx| {
            cd.short = 0;
            cd.short = v.shortOrdinal(cd.parent, cd.nameSlice(), idx);
        }

        var orphans: u32 = 0;
        for (v.inodes, 0..) |*i, idx| {
            if (idx == root_inode or i.kind == .free) continue;
            if (!reach[idx]) {
                assert(i.dur_links == 0);
                i.cur_links = 0;
                i.journal_refs = 0;
                i.open_count = 0;
                v.inodeRelease(@intCast(idx));
                orphans += 1;
                continue;
            }
            // Live inode: cur view equals dur view after a crash.
            i.attrs = i.dur_attrs;
            if (i.kind == .file) v.resetCurToDur(@intCast(idx));
        }
        return orphans;
    }
};

// ----------------------------------------------------------------------
// Tests

// ----------------------------------------------------------------------
// Name rules of the personas (shared with `tardis_sec`'s path confusions)

/// Win32's view of a name component: trailing dots and spaces dropped,
/// then a `::$DATA` suffix (the default data stream), so `secret.key.`,
/// `secret.key ` and `secret.key::$DATA` all name `secret.key`.
pub fn win32Name(name: []const u8) []const u8 {
    var n = std.mem.trimEnd(u8, name, ". ");
    const stream = "::$DATA";
    if (n.len > stream.len and std.ascii.endsWithIgnoreCase(n, stream)) n = n[0 .. n.len - stream.len];
    return n;
}

/// `~1`..`~4`: past that Windows derives a hashed short name.
pub const short_ordinal_max = 4;

fn shortChar(c: u8) ?u8 {
    return switch (c) {
        'a'...'z' => std.ascii.toUpper(c),
        'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '(', ')', '-', '@', '^', '_', '`', '{', '}', '~' => c,
        ' ', '.' => null,
        else => '_', // `+,;=[]` and non-ASCII bytes
    };
}

fn isShortValid(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const base = if (dot) |d| name[0..d] else name;
    const ext = if (dot) |d| name[d + 1 ..] else "";
    if (base.len == 0 or base.len > 8 or ext.len > 3) return false;
    if (std.mem.indexOfScalar(u8, base, '.') != null) return false;
    for (name) |c| {
        if (c == '.') continue;
        const m = shortChar(c) orelse return false;
        if (m == '_' and c != '_') return false;
    }
    return true;
}

/// The 8.3 short name `ordinal` gives a long name (`PRIVAT~1.PEM` for
/// `private_key.pem`), in `out`; null for a name that is already 8.3 (it
/// needs none) or has no usable character before its extension. Windows'
/// generation: spaces and dots dropped, other characters not allowed in
/// 8.3 made `_`, upper case, the first six of the base and the first three
/// of the last extension.
pub fn shortName(name: []const u8, ordinal: u8, out: *[12]u8) ?[]const u8 {
    std.debug.assert(ordinal >= 1 and ordinal <= 9);
    if (isShortValid(name)) return null;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const base = if (dot) |d| (if (d == 0) name else name[0..d]) else name;
    const ext = if (dot) |d| (if (d == 0) "" else name[d + 1 ..]) else "";
    var n: usize = 0;
    for (base) |c| {
        if (n == 6) break;
        out[n] = shortChar(c) orelse continue;
        n += 1;
    }
    if (n == 0) return null;
    out[n] = '~';
    out[n + 1] = '0' + ordinal;
    n += 2;
    var e: usize = 0;
    for (ext) |c| {
        if (e == 3) break;
        const m = shortChar(c) orelse continue;
        if (e == 0) {
            out[n] = '.';
            n += 1;
        }
        out[n] = m;
        n += 1;
        e += 1;
    }
    return out[0..n];
}

/// Canonical decompositions of the Latin-1 letters U+00E0..U+00FF (lower
/// case): base letter and combining mark, or 0 for none.
const latin1_nfd = blk: {
    const D = struct { base: u8, mark: u21 };
    var t: [32]D = @splat(.{ .base = 0, .mark = 0 });
    const rows = .{
        .{ 0xE0, 'a', 0x300 }, .{ 0xE1, 'a', 0x301 }, .{ 0xE2, 'a', 0x302 }, .{ 0xE3, 'a', 0x303 },
        .{ 0xE4, 'a', 0x308 }, .{ 0xE5, 'a', 0x30A }, .{ 0xE7, 'c', 0x327 }, .{ 0xE8, 'e', 0x300 },
        .{ 0xE9, 'e', 0x301 }, .{ 0xEA, 'e', 0x302 }, .{ 0xEB, 'e', 0x308 }, .{ 0xEC, 'i', 0x300 },
        .{ 0xED, 'i', 0x301 }, .{ 0xEE, 'i', 0x302 }, .{ 0xEF, 'i', 0x308 }, .{ 0xF1, 'n', 0x303 },
        .{ 0xF2, 'o', 0x300 }, .{ 0xF3, 'o', 0x301 }, .{ 0xF4, 'o', 0x302 }, .{ 0xF5, 'o', 0x303 },
        .{ 0xF6, 'o', 0x308 }, .{ 0xF9, 'u', 0x300 }, .{ 0xFA, 'u', 0x301 }, .{ 0xFB, 'u', 0x302 },
        .{ 0xFC, 'u', 0x308 }, .{ 0xFD, 'y', 0x301 }, .{ 0xFF, 'y', 0x308 },
    };
    for (rows) |r| t[r[0] - 0xE0] = .{ .base = r[1], .mark = r[2] };
    break :blk t;
};

fn foldLatin1(c: u21) u21 {
    return switch (c) {
        'A'...'Z' => c + 0x20,
        0xC0...0xD6, 0xD8...0xDE => c + 0x20,
        else => c,
    };
}

/// The code points of a name as a case-insensitive persona compares them:
/// case folded (ASCII and Latin-1), and with `decompose` the Latin-1
/// letters decomposed (NFD), so composed and decomposed spellings yield the
/// same sequence. A byte that is not valid UTF-8 yields itself above
/// U+10FFFF, so it equals only the same byte.
pub const NameIterator = struct {
    s: []const u8,
    decompose: bool,
    i: usize = 0,
    pending: u21 = 0,

    pub fn next(it: *NameIterator) ?u21 {
        if (it.pending != 0) {
            defer it.pending = 0;
            return it.pending;
        }
        if (it.i >= it.s.len) return null;
        const invalid = 0x110000 + @as(u21, it.s[it.i]);
        const len = std.unicode.utf8ByteSequenceLength(it.s[it.i]) catch 0;
        const cp: u21 = if (len > 0 and it.i + len <= it.s.len)
            std.unicode.utf8Decode(it.s[it.i..][0..len]) catch invalid
        else
            invalid;
        it.i += if (cp >= 0x110000) 1 else len;
        const folded = foldLatin1(cp);
        if (it.decompose and folded >= 0xE0 and folded <= 0xFF) {
            const d = latin1_nfd[folded - 0xE0];
            if (d.base != 0) {
                it.pending = d.mark;
                return d.base;
            }
        }
        return folded;
    }
};

/// `name` with its composed Latin-1 letters decomposed (NFD for them), in
/// `out`; null when it has none or `out` is too small.
pub fn decomposeLatin1(name: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var changed = false;
    var i: usize = 0;
    while (i < name.len) {
        const len = std.unicode.utf8ByteSequenceLength(name[i]) catch 0;
        const cp: ?u21 = if (len > 0 and i + len <= name.len) std.unicode.utf8Decode(name[i..][0..len]) catch null else null;
        const piece_len = if (cp != null) len else 1;
        defer i += piece_len;
        if (cp) |x| if (x >= 0xC0 and x <= 0xFF) {
            const lower = foldLatin1(x);
            if (lower >= 0xE0 and latin1_nfd[lower - 0xE0].base != 0) {
                const d = latin1_nfd[lower - 0xE0];
                if (n + 3 > out.len) return null;
                out[n] = if (lower != x) std.ascii.toUpper(d.base) else d.base;
                n += 1 + (std.unicode.utf8Encode(d.mark, out[n + 1 ..]) catch unreachable);
                changed = true;
                continue;
            }
        };
        if (n + piece_len > out.len) return null;
        @memcpy(out[n..][0..piece_len], name[i..][0..piece_len]);
        n += piece_len;
    }
    return if (changed) out[0..n] else null;
}

fn composed(base: u8, mark_bytes: []const u8) ?u21 {
    // `utf8Decode` asserts the lead byte matches the length.
    if ((std.unicode.utf8ByteSequenceLength(mark_bytes[0]) catch 0) != 2) return null;
    const mark = std.unicode.utf8Decode(mark_bytes) catch return null;
    const lower = std.ascii.toLower(base);
    for (latin1_nfd, 0..) |d, k| {
        if (d.base != lower or d.mark != mark) continue;
        const cp: u21 = 0xE0 + @as(u21, @intCast(k));
        if (base == lower) return cp;
        return if (cp == 0xFF) null else cp - 0x20; // `Ÿ` is not Latin-1
    }
    return null;
}

/// `name` with each Latin-1 letter written as base and combining mark
/// composed (NFC for them), in `out`; null when it has none or `out` is
/// too small.
pub fn composeLatin1(name: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var changed = false;
    var i: usize = 0;
    while (i < name.len) {
        const c = name[i];
        if (i + 3 <= name.len and std.ascii.isAlphabetic(c)) {
            if (composed(c, name[i + 1 ..][0..2])) |cp| {
                if (n + 2 > out.len) return null;
                n += std.unicode.utf8Encode(cp, out[n..]) catch unreachable;
                i += 3;
                changed = true;
                continue;
            }
        }
        if (n + 1 > out.len) return null;
        out[n] = c;
        n += 1;
        i += 1;
    }
    return if (changed) out[0..n] else null;
}

/// Whether two names are the same file on a case-insensitive persona.
pub fn namesEqual(a: []const u8, b: []const u8, decompose: bool) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    var ia: NameIterator = .{ .s = a, .decompose = decompose };
    var ib: NameIterator = .{ .s = b, .decompose = decompose };
    while (true) {
        const x = ia.next();
        const y = ib.next();
        if (x == null or y == null) return x == null and y == null;
        if (x.? != y.?) return false;
    }
}

const testing = std.testing;

fn testVfs(persona: Persona) !Vfs {
    return Vfs.init(testing.allocator, .{ .pages_max = 64, .file_pages_max = 8, .inodes_max = 16, .dentries_max = 32, .journal_max = 8, .handles_max = 8 }, persona);
}

fn readAll(v: *Vfs, ino: InodeId, buf: []u8) []u8 {
    return buf[0..v.read(ino, 0, buf)];
}

test "create, write, read, sync, crash keeps synced data" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    var d = decide.Decider.init(1);
    const f = try v.createFile(root_inode, "a.txt", .{});
    _ = try v.write(f, 0, "hello");
    v.sync(f);
    _ = v.crash(.power_loss, &d, true, true);
    const f2 = try v.lookup(root_inode, "a.txt");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("hello", readAll(&v, f2, &buf));
    try v.checkPageConservation();
}

test "process crash keeps unsynced data, power loss may not" {
    var lost_any = false;
    var seed: u64 = 0;
    while (seed < 32) : (seed += 1) {
        var v = try testVfs(.linux_ext4);
        defer v.deinit();
        var d = decide.Decider.init(seed);
        const f = try v.createFile(root_inode, "a", .{});
        const xs: [1000]u8 = @splat('x');
        _ = try v.write(f, 0, &xs);
        v.sync(f);
        const ys: [1000]u8 = @splat('y');
        _ = try v.write(f, 0, &ys);
        _ = v.crash(.power_loss, &d, true, true);
        const f2 = try v.lookup(root_inode, "a");
        var buf: [1000]u8 = undefined;
        const got = readAll(&v, f2, &buf);
        try testing.expectEqual(@as(usize, 1000), got.len);
        // Every sector is entirely old or entirely new.
        var s: usize = 0;
        while (s < 1000) : (s += sector_bytes) {
            const end = @min(s + sector_bytes, 1000);
            const first = got[s];
            try testing.expect(first == 'x' or first == 'y');
            for (got[s..end]) |c| try testing.expectEqual(first, c);
            if (first == 'x') lost_any = true;
        }
        try v.checkPageConservation();
    }
    try testing.expect(lost_any);

    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    var d = decide.Decider.init(9);
    const f = try v.createFile(root_inode, "a", .{});
    _ = try v.write(f, 0, "volatile");
    _ = v.crash(.process_crash, &d, true, true);
    const f2 = try v.lookup(root_inode, "a");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("volatile", readAll(&v, f2, &buf));
}

test "unsynced create can vanish on power loss" {
    var vanished = false;
    var survived = false;
    var seed: u64 = 0;
    while (seed < 16) : (seed += 1) {
        var v = try testVfs(.linux_xfs);
        defer v.deinit();
        var d = decide.Decider.init(seed);
        _ = try v.createFile(root_inode, "new", .{});
        _ = v.crash(.power_loss, &d, true, true);
        if (v.lookup(root_inode, "new")) |_| survived = true else |_| vanished = true;
        try v.checkPageConservation();
    }
    try testing.expect(vanished and survived);
}

test "rename over without fsync: XFS may lose data and length, ext4 the data, ZFS neither" {
    var xfs_lost = false;
    var ext4_zeros = false;
    var seed: u64 = 0;
    while (seed < 32) : (seed += 1) {
        inline for (.{ Persona.linux_xfs, Persona.linux_ext4, Persona.freebsd_zfs }) |persona| {
            var v = try testVfs(persona);
            defer v.deinit();
            var d = decide.Decider.init(seed);
            const old = try v.createFile(root_inode, "config", .{});
            _ = try v.write(old, 0, "old-config");
            v.sync(old);
            const tmp = try v.createFile(root_inode, "tmp", .{});
            _ = try v.write(tmp, 0, "new-config");
            try v.rename(root_inode, "tmp", root_inode, "config");
            v.sync(root_inode); // commits the rename (journaled persona)
            _ = v.crash(.power_loss, &d, true, true);
            const f = try v.lookup(root_inode, "config");
            var buf: [32]u8 = undefined;
            const got = readAll(&v, f, &buf);
            if (persona == .freebsd_zfs) {
                try testing.expectEqualStrings("new-config", got);
            } else if (persona == .linux_ext4) {
                // Never empty, as it can be on XFS.
                try testing.expectEqual(@as(usize, 10), got.len);
                if (std.mem.allEqual(u8, got, 0)) ext4_zeros = true else try testing.expectEqualStrings("new-config", got);
            } else if (!std.mem.eql(u8, got, "new-config")) {
                xfs_lost = true;
            }
            try v.checkPageConservation();
        }
    }
    try testing.expect(xfs_lost);
}

test "posix_strict: file fsync does not persist the directory entry" {
    var lost = false;
    var seed: u64 = 0;
    while (seed < 16) : (seed += 1) {
        var v = try testVfs(.posix_strict);
        defer v.deinit();
        var d = decide.Decider.init(seed);
        const f = try v.createFile(root_inode, "f", .{});
        _ = try v.write(f, 0, "data");
        v.sync(f);
        _ = v.crash(.power_loss, &d, true, true);
        if (v.lookup(root_inode, "f")) |_| {} else |_| lost = true;
    }
    try testing.expect(lost);

    // With a directory fsync the entry always survives.
    seed = 0;
    while (seed < 16) : (seed += 1) {
        var v = try testVfs(.posix_strict);
        defer v.deinit();
        var d = decide.Decider.init(seed);
        const f = try v.createFile(root_inode, "f", .{});
        _ = try v.write(f, 0, "data");
        v.sync(f);
        v.sync(root_inode);
        _ = v.crash(.power_loss, &d, true, true);
        _ = try v.lookup(root_inode, "f");
    }
}

test "fsync of a file commits a waiting unlink only if the file changed since the last commit (ext4, XFS)" {
    // The rows of `docs/power-cut.md`, as measured on ext4.
    const Row = enum {
        unchanged_file,
        written_after,
        written_before,
        unchanged_dir,
        created_before,
        overwritten_before_a_commit,
        appended_before_a_commit,
        replaced_by_a_rename,
        none,
    };
    for ([_]Persona{ .linux_ext4, .linux_xfs, .windows_ntfs, .macos_apfs, .freebsd_zfs }) |persona| {
        for (std.enums.values(Row)) |row| {
            // What the measured ext4 does; XFS differs for a directory.
            const commits = switch (row) {
                .none => false,
                .unchanged_file, .overwritten_before_a_commit, .appended_before_a_commit => !persona.syncNeedsOwnChange(),
                .unchanged_dir => !persona.dirSyncNeedsOwnChange(),
                .written_after, .written_before, .created_before, .replaced_by_a_rename => true,
            };
            var back = false;
            var seed: u64 = 0;
            while (seed < 32) : (seed += 1) {
                var v = try testVfs(persona);
                defer v.deinit();
                var d = decide.Decider.init(seed);
                const a = try v.createFile(root_inode, "a", .{});
                _ = try v.write(a, 0, "data");
                const other = try v.createFile(root_inode, "other", .{});
                _ = try v.write(other, 0, "other");
                const carrier = try v.createFile(root_inode, "carrier", .{});
                const quiet = try v.makeDir(root_inode, "quiet");
                v.sync(a);
                v.sync(other);
                v.sync(root_inode);
                try testing.expectEqual(@as(u32, 0), v.journalPending());
                switch (row) {
                    .unchanged_file => {
                        try v.deleteFile(root_inode, "a");
                        v.sync(other);
                    },
                    .written_after => {
                        try v.deleteFile(root_inode, "a");
                        _ = try v.write(other, 5, "more");
                        v.sync(other);
                    },
                    .written_before => {
                        _ = try v.write(other, 5, "more");
                        try v.deleteFile(root_inode, "a");
                        v.sync(other);
                    },
                    .unchanged_dir => {
                        try v.deleteFile(root_inode, "a");
                        v.sync(quiet);
                    },
                    .created_before => {
                        const fresh = try v.createFile(root_inode, "fresh", .{});
                        try v.deleteFile(root_inode, "a");
                        v.sync(fresh);
                    },
                    .overwritten_before_a_commit, .appended_before_a_commit => {
                        _ = try v.write(other, if (row == .appended_before_a_commit) 5 else 0, "XXXX");
                        _ = try v.write(carrier, 0, "more");
                        v.sync(carrier);
                        try v.deleteFile(root_inode, "a");
                        v.sync(other);
                        // The data went out with the `fsync` all the same.
                        try testing.expect(!v.isDirty(other));
                    },
                    .replaced_by_a_rename => {
                        // Another file renamed over it changes its link
                        // count; a handle keeps it to be synced.
                        const h = try v.openHandle(other, true, false);
                        defer v.closeHandle(h);
                        try v.rename(root_inode, "carrier", root_inode, "other");
                        try v.deleteFile(root_inode, "a");
                        v.sync(other);
                    },
                    .none => try v.deleteFile(root_inode, "a"),
                }
                try testing.expectEqual(commits, v.journalPending() == 0);
                _ = v.crash(.power_loss, &d, true, true);
                if (v.lookup(root_inode, "a")) |_| {
                    back = true;
                } else |_| {}
                if (row == .created_before) _ = try v.lookup(root_inode, "fresh");
                try v.checkPageConservation();
            }
            // A waiting unlink is undone on some seed, a committed one on none.
            try testing.expectEqual(!commits, back);
        }
    }
}

test "fsync of a renamed file whose data is synced commits the rename; without it the rename can be undone" {
    for ([_]Persona{ .linux_ext4, .linux_xfs }) |persona| {
        for ([_]bool{ true, false }) |synced| {
            var undone = false;
            var seed: u64 = 0;
            while (seed < 32) : (seed += 1) {
                var v = try testVfs(persona);
                defer v.deinit();
                var d = decide.Decider.init(seed);
                const h = try v.createFile(root_inode, "h", .{});
                _ = try v.write(h, 0, "data");
                v.sync(h);
                v.sync(root_inode);
                try v.rename(root_inode, "h", root_inode, "h2");
                if (synced) v.sync(h);
                _ = v.crash(.power_loss, &d, true, true);
                const name: []const u8 = if (v.lookup(root_inode, "h2")) |_| "h2" else |_| "h";
                if (name.len == 1) undone = true;
                var buf: [8]u8 = undefined;
                try testing.expectEqualStrings("data", readAll(&v, try v.lookup(root_inode, name), &buf));
            }
            try testing.expectEqual(!synced, undone);
        }
    }
}

test "a change older than the commit interval is no longer waiting with its file (ext4, XFS)" {
    // Rows 4c and 4g of `docs/power-cut.md`, and the interval's edges.
    const Row = enum {
        /// Create, unlink, `fsync` of the created file: row 4c.
        at_once,
        /// The same with a pause just short of the interval.
        short_pause,
        /// With a pause of the interval and two seconds: row 4g.
        long_pause,
        /// The interval runs from the first change, not from the file's:
        /// another file is written, then the create four fifths of the
        /// interval later, then the unlink after the interval's end.
        earlier_change,
        /// A write after the pause is a new change of the file's own.
        written_again,
    };
    for (std.enums.values(Persona)) |persona| {
        if (!persona.fileSyncCommitsJournal()) continue;
        const interval = persona.commitIntervalNs() orelse 5 * std.time.ns_per_s;
        for (std.enums.values(Row)) |row| {
            const commits = persona.commitIntervalNs() == null or switch (row) {
                .at_once, .short_pause, .written_again => true,
                .long_pause, .earlier_change => false,
            };
            var back = false;
            var seed: u64 = 0;
            while (seed < 32) : (seed += 1) {
                var v = try testVfs(persona);
                defer v.deinit();
                var d = decide.Decider.init(seed);
                v.now_ns = 1000;
                const a = try v.createFile(root_inode, "a", .{});
                _ = try v.write(a, 0, "data");
                const other = try v.createFile(root_inode, "other", .{});
                v.sync(a);
                v.sync(other);
                v.sync(root_inode);
                try testing.expectEqual(@as(u32, 0), v.journalPending());
                if (row == .earlier_change) {
                    _ = try v.write(other, 0, "x");
                    v.now_ns += interval / 5 * 4;
                }
                const fresh = try v.createFile(root_inode, "fresh", .{});
                switch (row) {
                    .at_once => {},
                    .short_pause => v.now_ns += interval - 1,
                    .long_pause, .written_again => v.now_ns += interval + 2 * std.time.ns_per_s,
                    .earlier_change => v.now_ns += interval / 5 * 2,
                }
                try v.deleteFile(root_inode, "a");
                if (row == .written_again) _ = try v.write(fresh, 0, "x");
                v.sync(fresh);
                // Where the periodic commit came first, the file's own
                // creation is committed and the unlink after it is not.
                try testing.expectEqual(@as(u32, if (commits) 0 else 1), v.journalPending());
                _ = v.crash(.power_loss, &d, true, true);
                if (v.lookup(root_inode, "a")) |_| {
                    back = true;
                } else |_| {}
                _ = try v.lookup(root_inode, "fresh");
                try v.checkPageConservation();
            }
            try testing.expectEqual(!commits, back);
        }
    }
}

test "a file replaced by a rename when the journal is full: its fsync still commits the rename" {
    for ([_]Persona{ .linux_ext4, .linux_xfs }) |persona| {
        var v = try testVfs(persona);
        defer v.deinit();
        const other = try v.createFile(root_inode, "other", .{});
        _ = try v.createFile(root_inode, "carrier", .{});
        _ = try v.createFile(root_inode, "x", .{});
        v.sync(root_inode);
        // Fill the journal to its last place.
        var flip = false;
        while (v.journalPending() < v.journal.len) : (flip = !flip) {
            try v.rename(root_inode, if (flip) "y" else "x", root_inode, if (flip) "x" else "y");
        }
        const h = try v.openHandle(other, true, false);
        defer v.closeHandle(h);
        try v.rename(root_inode, "carrier", root_inode, "other");
        try testing.expectEqual(@as(u32, 1), v.journalPending());
        v.sync(other);
        try testing.expectEqual(@as(u32, 0), v.journalPending());
        try v.checkPageConservation();
    }
}

test "a file and its directory synced long after the file was made: the file is kept" {
    // What a correct program does, at any pace: on no persona may the
    // periodic commit leave the file's creation beyond the reach of both.
    for (std.enums.values(Persona)) |persona| {
        for ([_]bool{ true, false }) |data_only| {
            for ([_]bool{ true, false }) |dir_first| {
                var seed: u64 = 0;
                while (seed < 16) : (seed += 1) {
                    var v = try testVfs(persona);
                    defer v.deinit();
                    var d = decide.Decider.init(seed);
                    const dir = try v.makeDir(root_inode, "d");
                    v.sync(root_inode);
                    v.now_ns += 40 * std.time.ns_per_s;
                    const f = try v.createFile(dir, "f", .{});
                    _ = try v.write(f, 0, "data");
                    v.now_ns += 40 * std.time.ns_per_s;
                    // A change after the periodic commit, in another place.
                    _ = try v.createFile(root_inode, "later", .{});
                    if (dir_first) v.sync(dir);
                    if (data_only) v.dataSync(f) else v.sync(f);
                    if (!dir_first) v.sync(dir);
                    _ = v.crash(.power_loss, &d, true, true);
                    var buf: [8]u8 = undefined;
                    try testing.expectEqualStrings("data", readAll(&v, try v.lookup(try v.lookup(root_inode, "d"), "f"), &buf));
                    try v.checkPageConservation();
                }
            }
        }
    }
}

test "fdatasync of a file commits a waiting unlink only for the file's creation or a change of its length (ext4, XFS)" {
    // Rows 4i to 4m and 4r of `docs/power-cut.md`, as measured on ext4.
    // `overwritten_at_once` is not measured: see `Persona.clockTickNs`.
    const Row = enum { appended, overwritten, overwritten_at_once, renamed, created, shortened };
    for (std.enums.values(Persona)) |persona| {
        if (!persona.fileSyncCommitsJournal()) continue;
        for (std.enums.values(Row)) |row| {
            for ([_]bool{ true, false }) |data_only| {
                const commits = !persona.syncNeedsOwnChange() or switch (row) {
                    .appended, .created, .shortened => true,
                    .overwritten, .renamed => !data_only,
                    .overwritten_at_once => false,
                };
                var back = false;
                var seed: u64 = 0;
                while (seed < 32) : (seed += 1) {
                    var v = try testVfs(persona);
                    defer v.deinit();
                    var d = decide.Decider.init(seed);
                    const a = try v.createFile(root_inode, "a", .{});
                    _ = try v.write(a, 0, "data");
                    const other = try v.createFile(root_inode, "other", .{});
                    _ = try v.write(other, 0, "0123456789");
                    v.sync(a);
                    v.sync(other);
                    v.sync(root_inode);
                    try testing.expectEqual(@as(u32, 0), v.journalPending());
                    try v.deleteFile(root_inode, "a");
                    var target = other;
                    switch (row) {
                        .appended => _ = try v.write(other, 10, "more"),
                        .overwritten => {
                            v.now_ns += 20 * std.time.ns_per_ms;
                            _ = try v.write(other, 0, "XXXX");
                        },
                        .overwritten_at_once => _ = try v.write(other, 0, "XXXX"),
                        .renamed => try v.rename(root_inode, "other", root_inode, "other2"),
                        .created => target = try v.createFile(root_inode, "fresh", .{}),
                        .shortened => try v.setLength(other, 4),
                    }
                    if (data_only) v.dataSync(target) else v.sync(target);
                    // The data went out either way.
                    try testing.expect(!v.isDirty(target));
                    try testing.expectEqual(commits, v.journalPending() == 0);
                    _ = v.crash(.power_loss, &d, true, true);
                    if (v.lookup(root_inode, "a")) |_| {
                        back = true;
                    } else |_| {}
                    if (commits and row == .created) _ = try v.lookup(root_inode, "fresh");
                    if (commits and row == .renamed) _ = try v.lookup(root_inode, "other2");
                    if (row == .overwritten or row == .overwritten_at_once) {
                        var buf: [16]u8 = undefined;
                        try testing.expectEqualStrings("XXXX456789", readAll(&v, try v.lookup(root_inode, "other"), &buf));
                    }
                    try v.checkPageConservation();
                }
                try testing.expectEqual(!commits, back);
            }
        }
    }
}

test "a power loss can leave a length the file had in between: emptied, made longer, or cut at a page" {
    const Case = enum { emptied, extended, appended };
    for (std.enums.values(Persona)) |persona| {
        for (std.enums.values(Case)) |case| {
            for ([_]bool{ true, false }) |torn| {
                var lengths: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
                defer lengths.deinit(testing.allocator);
                for (0..64) |seed| {
                    var v = try testVfs(persona);
                    defer v.deinit();
                    var d = decide.Decider.init(seed);
                    const f = try v.createFile(root_inode, "f", .{});
                    _ = try v.write(f, 0, "0123456789");
                    v.sync(f);
                    v.sync(root_inode);
                    switch (case) {
                        .emptied => {
                            try v.setLength(f, 0);
                            _ = try v.write(f, 0, "new");
                        },
                        .extended => {
                            try v.setLength(f, 500);
                            _ = try v.write(f, 0, &@as([600]u8, @splat('n')));
                        },
                        .appended => _ = try v.write(f, 10, &@as([5000]u8, @splat('n'))),
                    }
                    try testing.expect(v.isDirty(f));
                    _ = v.crash(.power_loss, &d, torn, true);
                    try lengths.put(testing.allocator, v.inode(f).cur_len_bytes, {});
                    try testing.expect(!v.isDirty(f));
                    try v.checkPageConservation();
                }
                const between: u64 = switch (case) {
                    .emptied => 0,
                    .extended => 500,
                    .appended => page_bytes,
                };
                // Without tears, all that is known is that an empty file
                // holds nothing.
                const can = torn and !persona.atomicWrites() or case == .emptied;
                try testing.expectEqual(can, lengths.contains(between));
                try testing.expect(lengths.contains(10));
                try testing.expectEqual(@as(usize, if (can) 3 else 2), lengths.count());
            }
        }
    }
}

test "of many lengths since the last sync, the least and the newest are kept, and a sync forgets them" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const f = try v.createFile(root_inode, "f", .{});
    _ = try v.write(f, 0, "0123456789");
    v.sync(f);
    for ([_]u64{ 20, 5, 30, 40, 50, 60, 20, 70, 80, 90, 100, 110 }) |len| try v.setLength(f, len);
    const i = v.inode(f);
    try testing.expectEqual(@as(u64, 5), i.passed[0]);
    try testing.expectEqualSlices(u64, &.{ 40, 50, 60, 70, 80, 90, 100 }, i.passed[1..i.passed_len]);
    v.sync(f);
    try testing.expectEqual(@as(?u64, 110), v.olderLength(f, 0));
    try testing.expectEqual(@as(?u64, null), v.olderLength(f, 1));
}

test "ext4: a rename over a file brings the length it had, not one that came after" {
    for ([_]bool{ false, true }) |written_after| {
        var lost = false;
        for (0..64) |seed| {
            var v = try testVfs(.linux_ext4);
            defer v.deinit();
            var d = decide.Decider.init(seed);
            const old = try v.createFile(root_inode, "f", .{});
            v.sync(old);
            const tmp = try v.createFile(root_inode, "tmp", .{});
            _ = try v.write(tmp, 0, "new");
            try v.rename(root_inode, "tmp", root_inode, "f");
            if (written_after) _ = try v.write(tmp, 3, " and more");
            v.sync(root_inode);
            _ = v.crash(.power_loss, &d, true, true);
            var buf: [16]u8 = undefined;
            const got = readAll(&v, try v.lookup(root_inode, "f"), &buf);
            if (!written_after) try testing.expect(std.mem.eql(u8, got, "new") or std.mem.eql(u8, got, "\x00\x00\x00"));
            if (got.len == 0) lost = true;
        }
        try testing.expectEqual(written_after, lost);
    }
}

test "ext4: an fsync that may have committed leaves nothing for the next one to commit" {
    // Seen: b's name, made after the first of them, is lost though c was
    // synced since, c having had nothing left to write.
    var lost = false;
    for (0..32) |seed| {
        var v = try testVfs(.linux_ext4);
        defer v.deinit();
        var d = decide.Decider.init(seed);
        const c = try v.createFile(root_inode, "a", .{});
        v.sync(c);
        _ = try v.write(c, 0, "data");
        v.sync(root_inode);
        try v.rename(root_inode, "a", root_inode, "c");
        v.dataSync(c);
        _ = try v.createFile(root_inode, "b", .{});
        v.sync(c);
        // Its own name is there all the same.
        _ = v.crash(.power_loss, &d, true, true);
        try testing.expectEqual(c, try v.lookup(root_inode, "c"));
        if (std.meta.isError(v.lookup(root_inode, "b"))) lost = true;
    }
    try testing.expect(lost);
}

test "a snapshot given up at once leaves the pages as they were" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const a = try v.createFile(root_inode, "a", .{});
    _ = try v.write(a, 0, "data");
    v.sync(a);
    _ = try v.write(a, 0, "more");
    const before = try testing.allocator.dupe(u16, v.page_refs[0..v.page_hwm]);
    defer testing.allocator.free(before);
    var sn = try v.snapshot(testing.allocator);
    try testing.expect(!std.mem.eql(u16, before, v.page_refs[0..v.page_hwm]));
    v.unpin();
    sn.deinit(testing.allocator);
    try testing.expectEqualSlices(u16, before, v.page_refs[0..v.page_hwm]);
    try v.checkPageConservation();
}

test "ntfs: an open file can be renamed and deleted, case-insensitive, reserved names" {
    var v = try testVfs(.windows_ntfs);
    defer v.deinit();
    const f = try v.createFile(root_inode, "Data.Log", .{});
    const h = try v.openHandle(f, true, true);
    try v.rename(root_inode, "DATA.LOG", root_inode, "x");
    try v.deleteFile(root_inode, "X");
    v.closeHandle(h);
    _ = try v.createFile(root_inode, "Data.Log", .{});
    try v.deleteFile(root_inode, "DATA.log");
    try testing.expectError(error.BadPathName, v.createFile(root_inode, "nul.txt", .{}));
    try testing.expectError(error.BadPathName, v.createFile(root_inode, "a:b", .{}));
    _ = try v.makeDir(root_inode, "dir");
    _ = try v.createFile(root_inode, "dir\\inner", .{});
    _ = try v.lookup(root_inode, "DIR/INNER");
}

test "ntfs: a directory with something open below it is not renamed" {
    // Windows 11: AccessDenied, at any depth, for a file or a directory
    // open below; once that is deleted, the rename goes through.
    for ([_]Persona{ .windows_ntfs, .linux_ext4 }) |persona| {
        var v = try testVfs(persona);
        defer v.deinit();
        _ = try v.makeDir(root_inode, "P");
        _ = try v.makeDir(root_inode, "P/C");
        const k = try v.createFile(root_inode, "P/C/k", .{});
        const h = try v.openHandle(k, true, false);
        if (persona == .windows_ntfs) {
            try testing.expectError(error.AccessDenied, v.rename(root_inode, "P", root_inode, "Q"));
            try v.deleteFile(root_inode, "P/C/k");
        }
        try v.rename(root_inode, "P", root_inode, "Q");
        v.closeHandle(h);
    }
}

test "nothing is made in a directory deleted while open" {
    // Without the check a file made in it outlived it and turned up under
    // the next directory given its inode.
    for ([_]Persona{ .windows_ntfs, .linux_ext4 }) |persona| {
        var v = try testVfs(persona);
        defer v.deinit();
        const d = try v.makeDir(root_inode, "D");
        const h = try v.openHandle(d, true, false);
        try v.deleteDir(root_inode, "D");
        const expected: Error = if (persona == .windows_ntfs) error.FileBusy else error.FileNotFound;
        try testing.expectError(expected, v.createFile(d, "child", .{}));
        try testing.expectError(expected, v.makeDir(d, "sub"));
        v.closeHandle(h);
        _ = try v.makeDir(root_inode, "E");
        try testing.expectError(error.FileNotFound, v.lookup(root_inode, "E/child"));
    }
}

test "ntfs: trailing dots and spaces, the default stream and 8.3 short names name the same file" {
    var v = try testVfs(.windows_ntfs);
    defer v.deinit();
    const f = try v.createFile(root_inode, "secret.key", .{});
    for ([_][]const u8{ "secret.key.", "secret.key ", "secret.key. .", "SECRET.KEY::$DATA", "secret.key::$data" }) |p| {
        try testing.expectEqual(f, try v.lookup(root_inode, p));
    }
    // Creating a confusable name opens the same file.
    try testing.expectEqual(f, try v.createFile(root_inode, "secret.key.", .{}));
    try testing.expectError(error.BadPathName, v.createFile(root_inode, "secret.key:other", .{}));
    try testing.expectError(error.BadPathName, v.lookup(root_inode, " . "));

    // 8.3: ~1 and ~2 in creation order, per short base and extension; an
    // 8.3 name (`secret.key`) has none.
    const a = try v.createFile(root_inode, "private_key.pem", .{});
    const b = try v.createFile(root_inode, "private key 2.pem", .{});
    const c = try v.createFile(root_inode, "private_key.pem.bak", .{});
    try testing.expectEqual(a, try v.lookup(root_inode, "PRIVAT~1.PEM"));
    try testing.expectEqual(b, try v.lookup(root_inode, "privat~2.pem"));
    try testing.expectEqual(c, try v.lookup(root_inode, "PRIVAT~1.BAK"));
    try testing.expectError(error.FileNotFound, v.lookup(root_inode, "SECRET~1.KEY"));
    _ = try v.makeDir(root_inode, "Program Files");
    _ = try v.createFile(root_inode, "PROGRA~1/app.exe", .{});
    _ = try v.lookup(root_inode, "Program Files/APP.EXE");
    // A rename takes a fresh short name; the freed ordinal is reused.
    try v.rename(root_inode, "PRIVAT~1.PEM", root_inode, "public_key.pem");
    try testing.expectEqual(a, try v.lookup(root_inode, "PUBLIC~1.PEM"));
    try testing.expectError(error.FileNotFound, v.lookup(root_inode, "PRIVAT~1.PEM"));
    const d = try v.createFile(root_inode, "private-key.pem", .{});
    try testing.expectEqual(d, try v.lookup(root_inode, "PRIVAT~1.PEM"));
    // ext4 takes every one of these names literally.
    var e = try testVfs(.linux_ext4);
    defer e.deinit();
    _ = try e.createFile(root_inode, "secret.key", .{});
    try testing.expectError(error.FileNotFound, e.lookup(root_inode, "secret.key."));
}

test "names: short names, Latin-1 case folding and decomposition" {
    var buf: [12]u8 = undefined;
    try testing.expectEqualStrings("PRIVAT~1.PEM", shortName("private_key.pem", 1, &buf).?);
    try testing.expectEqualStrings("A_BC~3", shortName("a+b c", 3, &buf).?);
    try testing.expectEqualStrings("LONGFI~1.TXT", shortName("longfilename.txt", 1, &buf).?);
    try testing.expectEqualStrings("BASHRC~1", shortName(".bashrc", 1, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), shortName("README.md", 1, &buf));
    try testing.expectEqual(@as(?[]const u8, null), shortName("secret.key", 1, &buf));
    try testing.expectEqualStrings("secret.key", win32Name("secret.key. "));
    try testing.expectEqualStrings("a", win32Name("a::$Data"));
    try testing.expectEqualStrings("::$DATA", win32Name("::$DATA"));
    // Case: ASCII and Latin-1; normalization only with `decompose`.
    try testing.expect(namesEqual("CAF\u{C9}", "caf\u{E9}", false));
    try testing.expect(!namesEqual("cafe\u{301}", "caf\u{E9}", false));
    try testing.expect(namesEqual("CAFE\u{301}", "caf\u{E9}", true));
    try testing.expect(namesEqual("\u{C5}ngstr\u{F6}m", "a\u{30A}ngstro\u{308}m", true));
    try testing.expect(!namesEqual("caf\u{E9}", "cafe", true));
    try testing.expect(!namesEqual("\xFF", "\u{FF}", true));
}

test "names: Latin-1 decomposition and composition round-trip" {
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    const nfd = decomposeLatin1("R\u{E9}sum\u{C9}.txt", &a).?;
    try testing.expectEqualStrings("Re\u{301}sumE\u{301}.txt", nfd);
    try testing.expectEqualStrings("R\u{E9}sum\u{C9}.txt", composeLatin1(nfd, &b).?);
    try testing.expectEqual(@as(?[]const u8, null), decomposeLatin1("plain.txt", &a));
    try testing.expectEqual(@as(?[]const u8, null), decomposeLatin1("\xE9", &a));
    try testing.expectEqual(@as(?[]const u8, null), composeLatin1("plain.txt", &a));
    try testing.expectEqualStrings("\u{FF}", composeLatin1("y\u{308}", &a).?);
    try testing.expectEqual(@as(?[]const u8, null), composeLatin1("Y\u{308}", &a));
}

test "apfs: composed and decomposed spellings name the same file" {
    var v = try testVfs(.macos_apfs);
    defer v.deinit();
    const f = try v.createFile(root_inode, "r\u{E9}sum\u{E9}.txt", .{});
    try testing.expectEqual(f, try v.lookup(root_inode, "re\u{301}sume\u{301}.txt"));
    try testing.expectEqual(f, try v.lookup(root_inode, "R\u{C9}SUM\u{C9}.TXT"));
    try testing.expectError(error.FileNotFound, v.lookup(root_inode, "resume.txt"));
    // NTFS folds the case but keeps the spellings apart.
    var n = try testVfs(.windows_ntfs);
    defer n.deinit();
    const g = try n.createFile(root_inode, "r\u{E9}sum\u{E9}.txt", .{});
    try testing.expectEqual(g, try n.lookup(root_inode, "R\u{C9}SUM\u{C9}.TXT"));
    try testing.expectError(error.FileNotFound, n.lookup(root_inode, "re\u{301}sume\u{301}.txt"));
}

test "posix: unlinked open file stays readable, freed on close" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const f = try v.createFile(root_inode, "a", .{});
    _ = try v.write(f, 0, "abc");
    const h = try v.openHandle(f, true, false);
    try v.deleteFile(root_inode, "a");
    v.sync(root_inode);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("abc", readAll(&v, f, &buf));
    v.closeHandle(h);
    try testing.expectEqual(Kind.free, v.inodes[f].kind);
    try testing.expectEqual(@as(u32, 0), v.livePageCount());
}

test "paths, dirs, errors" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const r = try v.makePath(root_inode, "a/b/c");
    try testing.expectEqual(Vfs.MakePathStatus.created, r.status);
    _ = try v.createFile(root_inode, "a/b/c/f", .{});
    try testing.expectError(error.DirNotEmpty, v.deleteDir(root_inode, "a/b/c"));
    try testing.expectError(error.NotDir, v.createFile(root_inode, "a/b/c/f/g", .{}));
    try testing.expectError(error.PathAlreadyExists, v.createFile(root_inode, "a/b/c/f", .{ .exclusive = true }));
    try testing.expectError(error.IsDir, v.createFile(root_inode, "a", .{}));
    const c = try v.lookup(root_inode, "a/b/c");
    try testing.expectEqual(c, try v.lookup(c, "../c/./"));
    try testing.expectError(error.BadPathName, v.rename(root_inode, "a", root_inode, "a/b/x"));
    try v.rename(root_inode, "a/b/c/f", root_inode, "top");
    try v.deleteDir(root_inode, "a/b/c");
    try testing.expectError(error.FileNotFound, v.lookup(root_inode, "a/b/c"));
}

test "rename onto the directory the source is in: Linux says not empty, the BSD kernels compare kinds first" {
    for ([_]Persona{ .linux_ext4, .linux_xfs, .posix_strict, .macos_apfs, .freebsd_zfs, .windows_ntfs }) |persona| {
        var v = try testVfs(persona);
        defer v.deinit();
        _ = try v.makePath(root_inode, "d/sub");
        _ = try v.createFile(root_inode, "d/f", .{});
        _ = try v.createFile(root_inode, "d/sub/deep", .{});
        try v.symLink(root_inode, "nowhere", "d/l");
        // Windows compares kinds first as well, as it did before.
        const want: Error = if (persona.renameComparesKindsFirst() or persona.win32Names()) error.IsDir else error.DirNotEmpty;
        try testing.expectError(want, v.rename(root_inode, "d/f", root_inode, "d"));
        try testing.expectError(want, v.rename(root_inode, "d/l", root_inode, "d"));
        try testing.expectError(want, v.rename(root_inode, "d/sub/deep", root_inode, "d"));
        // A directory onto the directory it is in: not empty, everywhere.
        try testing.expectError(error.DirNotEmpty, v.rename(root_inode, "d/sub", root_inode, "d"));
    }
}

test "setLength shrink then grow reads zeros" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const f = try v.createFile(root_inode, "a", .{});
    _ = try v.write(f, 0, "abcdefgh");
    try v.setLength(f, 3);
    try v.setLength(f, 6);
    var buf: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, "abc\x00\x00\x00", readAll(&v, f, &buf));
    try v.checkPageConservation();
}

test "disk full and file too big" {
    var v = try testVfs(.linux_ext4);
    defer v.deinit();
    const f = try v.createFile(root_inode, "big", .{});
    const chunk: [page_bytes]u8 = @splat(1);
    var i: u32 = 0;
    while (i < 8) : (i += 1) _ = try v.write(f, @as(u64, i) * page_bytes, &chunk);
    try testing.expectError(error.FileTooBig, v.write(f, 8 * page_bytes, "x"));
    // Fill the pool through other files until NoSpaceLeft.
    var name_buf: [8]u8 = undefined;
    var got_full = false;
    var k: u32 = 0;
    while (k < 12 and !got_full) : (k += 1) {
        const name = try std.fmt.bufPrint(&name_buf, "f{d}", .{k});
        const g = try v.createFile(root_inode, name, .{});
        var j: u32 = 0;
        while (j < 8) : (j += 1) {
            _ = v.write(g, @as(u64, j) * page_bytes, &chunk) catch |err| {
                try testing.expectEqual(error.NoSpaceLeft, err);
                got_full = true;
                break;
            };
        }
    }
    try testing.expect(got_full);
    try v.checkPageConservation();
}

/// A drawn sequence of file operations, the same for the same seed.
fn drawnOps(v: *Vfs, seed: u64) !void {
    var d = decide.Decider.init(seed);
    const names = [_][]const u8{ "a", "b", "c", "e" };
    for (0..3 + d.uniform(.fuzz, 24)) |_| {
        const name = names[@intCast(d.uniform(.fuzz, names.len))];
        const other = names[@intCast(d.uniform(.fuzz, names.len))];
        const ino: ?InodeId = v.lookup(root_inode, name) catch null;
        const byte: [700]u8 = @splat('a' + @as(u8, @intCast(d.uniform(.fuzz, 3))));
        switch (d.uniform(.fuzz, 9)) {
            0 => _ = v.createFile(root_inode, name, .{ .truncate = d.boolean(.fuzz) }) catch {},
            1, 2, 3 => if (ino) |i| {
                _ = v.write(i, d.uniform(.fuzz, 3) * 300, byte[0 .. 1 + d.uniform(.fuzz, 700)]) catch {};
            },
            4 => if (ino) |i| v.setLength(i, d.uniform(.fuzz, 900)) catch {},
            5 => if (ino) |i| v.sync(i),
            6 => v.rename(root_inode, name, root_inode, other) catch {},
            7 => v.deleteFile(root_inode, name) catch {},
            8 => if (ino) |i| v.hardLink(i, root_inode, other) catch {},
            else => unreachable,
        }
    }
}

test "crash: what atRisk says a power loss can leave is what one told to leave it does, on every persona" {
    var seen: [@typeInfo(Survival).@"enum".field_names.len]u32 = @splat(0);
    for (std.enums.values(Persona)) |persona| {
        for (0..300) |seed| {
            const torn = seed % 2 == 0;
            const metadata = seed % 5 != 0;
            var risk: Vfs.Risk = undefined;
            {
                var v = try testVfs(persona);
                defer v.deinit();
                try drawnOps(&v, seed);
                risk = v.atRisk(metadata);
            }
            var buf: [4]Vfs.Leaves = undefined;
            for (risk.leaves(&buf)) |leaf| {
                var v = try testVfs(persona);
                defer v.deinit();
                try drawnOps(&v, seed);
                var d = decide.Decider.init(seed);
                const report = v.crashKeeping(.power_loss, &d, torn, metadata, leaf.keep);
                try testing.expectEqual(leaf.survival, report.survival(.power_loss));
                try v.checkPageConservation();
                seen[@backingInt(leaf.survival)] += 1;
            }
        }
    }
    // Each was met often enough to say so.
    for ([_]Survival{ .clean, .kept, .lost, .names_only, .data_only }) |s| try testing.expect(seen[@backingInt(s)] >= 20);
}

/// Asks `dataDiffers` of every file, which also makes it keep the answers,
/// and compares each with one that keeps nothing; and `atRisk` with a look
/// at every file.
fn checkDiffers(v: *Vfs, seen: *[2]u32, risks: *[8]u32) !void {
    var want: Vfs.Risk = .{ .names = v.journal_len > 0 };
    for (v.inodes, 0..) |*i, idx| {
        if (i.kind != .file) continue;
        const ino: InodeId = @intCast(idx);
        const bytes = for (0..Vfs.pagesFor(i.cur_len_bytes)) |p| {
            if (v.pageDiffers(ino, p)) break true;
        } else false;
        const cut = v.passedOver(ino);
        const differs = bytes or cut or i.cur_len_bytes != i.dur_len_bytes;
        // With the length written out: what was synced, up to the least
        // length since, then zeros.
        const zeroed = for (0..@intCast(i.cur_len_bytes)) |at| {
            const kept = at < i.dur_len_bytes and (i.passed_len == 0 or at < i.passed[0] or i.passed[0] >= i.dur_len_bytes);
            const was = if (kept) v.pageData(v.durSlots(ino)[at / page_bytes])[at % page_bytes] else 0;
            if (v.pageData(v.curSlots(ino)[at / page_bytes])[at % page_bytes] != was) break true;
        } else false;
        seen[@intFromBool(differs)] += 1;
        if (!differs) continue;
        if (i.dur_links > 0) want.data_names_lost = true;
        if (i.cur_links > 0 and !v.flushedByRename(ino) and (zeroed or v.startedDiffers(ino) != null or !v.lengthFlushedByRename(ino))) want.data_names_kept = true;
    }
    // First, so that it finds the answers as the operations left them.
    try testing.expectEqual(want, v.atRisk(true));
    risks[@as(usize, @intFromBool(want.names)) | @as(usize, @intFromBool(want.data_names_kept)) << 1 | @as(usize, @intFromBool(want.data_names_lost)) << 2] += 1;
    for (v.inodes, 0..) |*i, idx| {
        if (i.kind != .file) continue;
        const ino: InodeId = @intCast(idx);
        const differs = i.cur_len_bytes != i.dur_len_bytes or for (0..Vfs.pagesFor(i.cur_len_bytes)) |p| {
            if (v.pageDiffers(ino, p)) break true;
        } else false;
        try testing.expectEqual(differs, v.dataDiffers(ino));
    }
}

test "crash: what is kept about a file's data, and atRisk, say what a full comparison says, after any operation" {
    const names = [_][]const u8{ "a", "b", "c", "m/d", "m/e" };
    var seen: [2]u32 = @splat(0);
    var risks: [8]u32 = @splat(0);
    var met: [19]u32 = @splat(0);
    for (std.enums.values(Persona)) |persona| {
        for (0..120) |seed| {
            // Few pages in some: a write or a truncation that finds none.
            var v = try Vfs.init(testing.allocator, .{ .pages_max = if (seed % 3 == 0) 14 else 64, .file_pages_max = 4, .inodes_max = 16, .dentries_max = 32, .journal_max = 8, .handles_max = 4 }, persona);
            defer v.deinit();
            v.devices[0].options.reflinks = seed % 2 == 0;
            // `m` is a device of its own in half.
            _ = try v.makePath(root_inode, "m");
            v.sync(root_inode);
            if (seed % 4 < 2) _ = try v.mountDevice(try v.lookup(root_inode, "m"), .{ .reflinks = true, .disk_pages = if (seed % 4 == 0) 4 else null });
            if (seed % 5 == 0) v.resources.disk_pages = 6;
            var d = decide.Decider.init(seed);
            var sn: ?Vfs.Snapshot = null;
            defer if (sn) |*s| s.deinit(testing.allocator);
            var open: [4]u32 = undefined;
            var open_len: usize = 0;
            for (0..80) |_| {
                const name = names[@intCast(d.uniform(.fuzz, names.len))];
                const other = names[@intCast(d.uniform(.fuzz, names.len))];
                // A file by its name, or an open one, perhaps deleted.
                const ino: ?InodeId = if (open_len > 0 and d.uniform(.fuzz, 4) == 0)
                    v.handles[try v.decodeHandle(open[@intCast(d.uniform(.fuzz, open_len))])].inode
                else
                    v.lookup(root_inode, name) catch null;
                const to: ?InodeId = v.lookup(root_inode, other) catch null;
                // Two bytes to choose from, so that a file often gets its
                // own bytes again.
                const bytes: [2 * page_bytes]u8 = @splat('a' + @as(u8, @intCast(d.uniform(.fuzz, 2))));
                const op: usize = @intCast(d.uniform(.fuzz, met.len));
                // What an operation that fails did counts too.
                const done: Error!void = switch (op) {
                    0 => if (v.createFile(root_inode, name, .{ .truncate = d.boolean(.fuzz) })) |_| {} else |e| e,
                    1, 2, 3 => if (v.write(ino orelse continue, d.uniform(.fuzz, 8) * page_bytes / 2, bytes[0..@intCast(d.uniform(.fuzz, bytes.len + 1))])) |_| {} else |e| e,
                    4 => v.setLength(ino orelse continue, d.uniform(.fuzz, 3 * page_bytes)),
                    5 => v.sync(ino orelse continue),
                    6 => v.dataSync(ino orelse continue),
                    7 => v.rename(root_inode, name, root_inode, other),
                    8 => v.deleteFile(root_inode, name),
                    9 => v.hardLink(ino orelse continue, root_inode, other),
                    10 => v.clone(ino orelse continue, to orelse continue),
                    // A part of the file written again as it is.
                    11, 17 => blk: {
                        var buf: [4 * page_bytes]u8 = undefined;
                        const at = if (op == 11) 0 else d.uniform(.fuzz, 4) * page_bytes;
                        const n = v.read(ino orelse continue, at, buf[0..if (op == 11) buf.len else page_bytes]);
                        if (n == 0) continue;
                        break :blk if (v.write(ino.?, at, buf[0..n])) |_| {} else |e| e;
                    },
                    12 => v.sync(root_inode),
                    // A few bytes here and there in a synced file, each its
                    // own or not.
                    16 => blk: {
                        const len = v.inodes[ino orelse continue].cur_len_bytes;
                        if (v.inodes[ino.?].kind != .file or len <= page_bytes) continue;
                        v.sync(ino.?);
                        for (0..2 + d.uniform(.fuzz, 2)) |_| {
                            var one: [1]u8 = undefined;
                            const at = d.uniform(.fuzz, len);
                            _ = v.read(ino.?, at, &one);
                            if (d.uniform(.fuzz, 3) == 0) one[0] ^= 1;
                            _ = v.write(ino.?, at, &one) catch |e| break :blk e;
                        }
                    },
                    13 => if (d.uniform(.fuzz, 3) == 0) {
                        const keep: Keep = @fromBackingInt(@as(u8, @intCast(d.uniform(.fuzz, keep_count))));
                        const mode: CrashMode = if (d.boolean(.fuzz)) .power_loss else .process_crash;
                        _ = v.crashKeeping(mode, &d, d.boolean(.fuzz), d.boolean(.fuzz), keep);
                        open_len = 0;
                    } else continue,
                    14 => if (sn == null and open_len == 0) {
                        sn = try v.snapshot(testing.allocator);
                        try v.savePages(&sn.?, testing.allocator);
                    } else continue,
                    // Another state in between, on the same pages.
                    15 => if (sn) |*s| {
                        v.reset(persona);
                        const f = try v.createFile(root_inode, "z", .{});
                        _ = try v.write(f, 0, &bytes);
                        try testing.expect(v.dataDiffers(f));
                        v.reset(persona);
                        v.loadPages(s);
                        v.restore(s);
                        open_len = 0;
                    } else continue,
                    18 => if (open_len < open.len and d.boolean(.fuzz)) blk: {
                        const i = ino orelse continue;
                        if (v.inodes[i].kind != .file) continue;
                        open[open_len] = v.openHandle(i, true, true) catch |e| break :blk e;
                        open_len += 1;
                    } else if (open_len > 0) {
                        open_len -= 1;
                        v.closeHandle(open[open_len]);
                    } else continue,
                    else => unreachable,
                };
                if (done) |_| met[op] += 1 else |_| {}
                // Not after each, so that changes add up between two looks.
                if (d.uniform(.fuzz, 3) != 0) try checkDiffers(&v, &seen, &risks);
            }
        }
    }
    for (met) |n| try testing.expect(n >= 30);
    for (seen) |n| try testing.expect(n >= 1000);
    // Data at risk in one case only (2: names kept, 4: lost) needs a name
    // change that is not on disk.
    for ([_]usize{ 0, 1, 3, 5, 6, 7 }) |r| try testing.expect(risks[r] >= 50);
}

test "crash: changes to a synced file add up until it is compared, in whatever order they came" {
    const bytes: [8 * page_bytes]u8 = @splat('a');
    for (0..8) |one| for (0..8) |two| for (0..8) |other| {
        if (other != one and other != two) continue;
        var v = try testVfs(.linux_xfs);
        defer v.deinit();
        const f = try v.createFile(root_inode, "f", .{});
        _ = try v.write(f, 0, &bytes);
        v.sync(f);
        try testing.expect(!v.dataDiffers(f));
        // Two pages written, `other` with another byte.
        for ([_]usize{ one, two }) |p| _ = try v.write(f, p * page_bytes + 9, if (p == other) "b" else "a");
        try testing.expect(v.dataDiffers(f));
        // Its own byte again, by way of a page that never differed.
        _ = try v.write(f, 7 * page_bytes, "a");
        try testing.expect(v.dataDiffers(f));
        _ = try v.write(f, other * page_bytes + 9, "a");
        try testing.expect(!v.dataDiffers(f));
    };
}

test "crash: atRisk looks on for data lost with the names after it found data lost with them kept" {
    var v = try testVfs(.linux_xfs);
    defer v.deinit();
    const a = try v.createFile(root_inode, "a", .{});
    const b = try v.createFile(root_inode, "b", .{});
    v.sync(b);
    v.sync(root_inode);
    try v.deleteFile(root_inode, "a");
    v.sync(root_inode);
    _ = try v.write(b, 0, "x");
    // Looked at before `b`, and without a name on disk.
    const c = try v.createFile(root_inode, "c", .{});
    try testing.expectEqual(a, c);
    _ = try v.write(c, 0, "x");
    try testing.expectEqual(Vfs.Risk{ .names = true, .data_names_kept = true, .data_names_lost = true }, v.atRisk(true));
    // The other way round: the file on disk first, its data not at risk
    // with the names kept, since the rename writes it out.
    var w = try testVfs(.freebsd_zfs);
    defer w.deinit();
    const d = try w.createFile(root_inode, "d", .{});
    _ = try w.createFile(root_inode, "e", .{});
    w.sync(d);
    w.sync(root_inode);
    _ = try w.write(d, 0, "x");
    try w.rename(root_inode, "d", root_inode, "e");
    try testing.expectEqual(Vfs.Risk{ .names = true, .data_names_kept = false, .data_names_lost = true }, w.atRisk(true));
    const f = try w.createFile(root_inode, "f", .{});
    try testing.expect(f > d);
    _ = try w.write(f, 0, "x");
    try testing.expectEqual(Vfs.Risk{ .names = true, .data_names_kept = true, .data_names_lost = true }, w.atRisk(true));
}
