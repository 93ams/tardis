#!/usr/bin/env python3
"""Every power cut of a script, on a real filesystem in a small virtual machine.

usage: vm.py --kernel IMAGE --guest PROGRAM --fs ext4 --out FILE [options] SCRIPT

Runs on Linux as an ordinary user: it needs qemu-system-x86_64, read and
write access to /dev/kvm, and the filesystem's mkfs. Nothing of the host is
mounted, and everything is made in one directory (--work), removed at the end.

1. A disk image is made with mkfs, and the machine (its only program is
   guest.zig) does the steps of SCRIPT (ops.zig) on it, while QEMU logs each
   write and flush of the disk in order.
2. A second machine goes through the log, and at every write makes the disks
   that a power cut at that moment may leave, mounts each, and prints what is
   there. FILE gets the script with, after each step, when it began (`@` and
   microseconds), and after each program what was seen:
   `S <steps done> <files>`, the power having failed after so many steps or
   while the next was under way.

SCRIPT may be `random:COUNT:SEED`: so many programs of random steps. With
`replace:COUNT:SEED` many of them write files anew in place (`o`), rename
them, and write them again after; with `names:COUNT:SEED` more of them change
names and sync one file or another.
src/tests/powercut_test.zig holds the simulated filesystem to such files.
"""

import argparse
import os
import random
import shutil
import subprocess
import sys
import tempfile

MIB = 1 << 20
MKFS = {
    "ext4": (["mkfs.ext4", "-q", "-F"], 64),
    "xfs": (["mkfs.xfs", "-q", "-f"], 320),
    "btrfs": (["mkfs.btrfs", "-q", "-f"], 128),
}


# How often each step is drawn.
RANDOM = "ccwwwwturrlfffyyddz"
REPLACE = "ccwooootrrrfffyddzz"
NAMES = "cccwwoturrrlluffffyyyyydzz"


def programs(count, seed, steps):
    """Random programs whose every step can be done."""
    rnd = random.Random(seed)
    out = []
    for n in range(1, count + 1):
        out.append(f"p {n}")
        size = {}  # by name; a file's names share one list
        letters = iter("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        for _ in range(rnd.randint(4, 12)):
            while True:
                what = rnd.choice(steps)
                have, free = sorted(size), [x for x in "abcd" if x not in size]
                if what == "c" and free:
                    f = rnd.choice(free)
                    size[f] = [0]
                    out.append(f"c {f}")
                elif what == "z" and rnd.random() < 0.3:
                    out.append(f"z {rnd.choice([5, 30, 30, 6000])}")
                elif what == "d":
                    out.append("d")
                elif not have or what in "cz":
                    continue
                elif what == "w":
                    f = rnd.choice(have)
                    end = size[f][0]
                    at = rnd.choice([0, 0, end, end, end // 2, end + 3000])
                    n_bytes = rnd.choice([10, 100, 1000, 4096, 6000])
                    if at + n_bytes > 30000:
                        continue
                    size[f][0] = max(end, at + n_bytes)
                    out.append(f"w {f} {at} {n_bytes} {next(letters)}")
                elif what == "o":
                    f = rnd.choice(have)
                    size[f][0] = rnd.choice([10, 1000, 4096, 6000])
                    out.append(f"o {f} {size[f][0]} {next(letters)}")
                elif what == "t":
                    f = rnd.choice(have)
                    size[f][0] = rnd.choice([0, size[f][0] // 2, size[f][0] + 500])
                    out.append(f"t {f} {size[f][0]}")
                elif what == "u":
                    f = rnd.choice(have)
                    del size[f]
                    out.append(f"u {f}")
                elif what == "r":
                    f, g = rnd.choice(have), rnd.choice("abcd")
                    if f == g or size.get(g) is size[f]:
                        continue
                    size[g] = size.pop(f)
                    out.append(f"r {f} {g}")
                elif what == "l" and free:
                    f, g = rnd.choice(have), rnd.choice(free)
                    size[g] = size[f]
                    out.append(f"l {f} {g}")
                elif what in "fy":
                    out.append(f"{what} {rnd.choice(have)}")
                else:
                    continue
                break
    return "\n".join(out) + "\n"


def together(script, text):
    """The script with the times and the outcomes of each program."""
    times, seen = {}, {}
    for line in text.split("\n"):
        w = line.split(" ", 3)
        if w[0] == "T":
            times[int(w[1]), int(w[2])] = w[3]
        elif w[0] == "S":
            seen.setdefault(int(w[1]), set()).add((int(w[2]), w[3] if len(w) > 3 else ""))
    out, program, step = [], None, 0

    def finish():
        for steps, files in sorted(seen.get(program, ())):
            out.append(f"S {steps} {files}".rstrip())

    for line in script.split("\n"):
        if not line:
            continue
        if line[0] == "p":
            finish()
            program, step = int(line[2:]), 0
            out.append(line)
        else:
            step += 1
            out.append(f"{line} @{times[program, step]}")
    finish()
    return "\n".join(out) + "\n", sum(len(s) for s in seen.values())


def cpio(files):
    """An initramfs (the "newc" format) of regular, executable files."""
    out = bytearray()

    def pad():
        out.extend(b"\0" * (-len(out) % 4))

    def entry(name, mode, data):
        name = name.encode() + b"\0"
        fields = [entry.ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name), 0]
        out.extend(b"070701" + b"".join(b"%08X" % f for f in fields) + name)
        pad()
        out.extend(data)
        pad()
        entry.ino += 1

    entry.ino = 1
    for name, data in files:
        entry(name, 0o100755, data)
    entry("TRAILER!!!", 0, b"")
    return bytes(out)


def boot(args, work, words, drives, seconds):
    """Starts the machine, waits for it to power off, returns what it printed."""
    line = "console=ttyS0 quiet loglevel=3 panic=-1 " + " ".join(f"{k}={v}" for k, v in words.items())
    command = [
        "qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-m", str(args.memory), "-smp", "2",
        "-nodefaults", "-no-reboot", "-display", "none", "-serial", "stdio", "-nic", "none",
        "-kernel", args.kernel, "-initrd", os.path.join(work, "init.cpio"), "-append", line,
    ]
    for d in drives:
        command += d
    try:
        done = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=seconds, check=False)
        text = done.stdout.decode(errors="replace").replace("\r", "")
    except subprocess.TimeoutExpired as late:
        text = (late.stdout or b"").decode(errors="replace").replace("\r", "")
        sys.exit(f"the machine was not done after {seconds} s:\n{text[-2000:]}")
    if "GUEST DONE" not in text or "GUEST FAILED" in text or "GUEST PANIC" in text:
        sys.exit(f"the machine failed:\n{text[-3000:]}")
    return text


def main():
    p = argparse.ArgumentParser()
    p.add_argument("script")
    p.add_argument("--kernel", required=True, help="a bzImage with virtio, a serial console, loop and the filesystem")
    p.add_argument("--guest", required=True, help="guest.zig, built for x86_64-linux-musl")
    p.add_argument("--fs", default="ext4", choices=sorted(MKFS))
    p.add_argument("--mkfs-args", default="", help="more arguments for mkfs")
    p.add_argument("--module", action="append", default=[], help="a module the kernel needs, in order")
    p.add_argument("--parts", type=int, default=4, help="random parts of the unflushed writes tried at each write")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--memory", type=int, default=1536, help="MiB")
    p.add_argument("--seconds", type=int, default=600, help="for each of the two machines")
    p.add_argument("--work", default=None)
    p.add_argument("--out", required=True)
    args = p.parse_args()

    work = tempfile.mkdtemp(prefix="tardis-powercut-", dir=args.work)
    try:
        path = lambda n: os.path.join(work, n)
        files = [("init", open(args.guest, "rb").read())]
        files += [(os.path.basename(m), open(m, "rb").read()) for m in args.module]
        with open(path("init.cpio"), "wb") as f:
            f.write(cpio(files))
        if args.script.startswith(("random:", "replace:", "names:")):
            kind, count, seed = args.script.split(":")
            steps = {"random": RANDOM, "replace": REPLACE, "names": NAMES}[kind]
            script = programs(int(count), int(seed), steps).encode()
        else:
            script = open(args.script, "rb").read()
        with open(path("script"), "wb") as f:
            f.write(script + b"\0" * (-len(script) % 4096))

        mkfs, mib = MKFS[args.fs]
        size = mib * MIB
        with open(path("disk"), "wb") as f:
            f.truncate(size)
        subprocess.run(mkfs + args.mkfs_args.split() + [path("disk")], check=True)
        # Room for the marks, past the filesystem.
        with open(path("disk"), "r+b") as f:
            f.truncate(size + MIB)
        subprocess.run(["cp", "--sparse=always", path("disk"), path("base")], check=True)
        open(path("log"), "wb").close()

        raw = lambda n, name, more="": [
            "-blockdev", f"driver=file,filename={path(name)},node-name=f{n}{more}",
        ]
        disk = lambda node: ["-device", f"virtio-blk-pci,drive={node},logical_block_size=512,discard=off,write-zeroes=off"]
        common = {"fs": args.fs, "mark": size, "size": size}
        boot(args, work, common | {"mode": "record", "script": len(script)}, [
            raw(0, "disk"), raw(1, "log"),
            ["-blockdev", "driver=blklogwrites,node-name=w,file=f0,log=f1,log-sector-size=512"],
            disk("w"), raw(2, "script"), disk("f2"),
        ], args.seconds)
        text = boot(args, work, common | {"mode": "check", "parts": args.parts, "seed": args.seed}, [
            raw(0, "base", ",read-only=on"), disk("f0"), raw(1, "log", ",read-only=on"), disk("f1"),
        ], args.seconds)
        whole, outcomes = together(script.decode(), text)
        with open(args.out, "w") as f:
            f.write(whole)
        print(next(l for l in text.split("\n") if l.startswith("GUEST TRIED")).replace("GUEST ", "").lower()
              + f", {outcomes} different outcomes")
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
