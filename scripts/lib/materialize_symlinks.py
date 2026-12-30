#!/usr/bin/env python3
"""Copy `src` into `dst`, replacing symlinks with real copies of their targets.

Symlinks are resolved relative to `src`, not the host's real filesystem root.
Symlinks that don't resolve within `src` are dropped.

Safe to re-run against a `dst` that already holds a previous run's output.
"""

import os
import shutil
import sys

def resolve(root: str, path: str, depth: int = 0) -> str | None:
    if depth > 40:
        return None
    if not os.path.lexists(path):
        return None
    if not os.path.islink(path):
        return path

    target = os.readlink(path)
    if os.path.isabs(target):
        next_path = os.path.normpath(os.path.join(root, target.lstrip("/")))
    else:
        next_path = os.path.normpath(os.path.join(os.path.dirname(path), target))

    return resolve(root, next_path, depth + 1)


def clear_if_wrong_type(dst: str, want_dir: bool) -> None:
    if not os.path.lexists(dst):
        return
    if not os.path.islink(dst) and os.path.isdir(dst) == want_dir:
        return  # already the right kind, merge into/overwrite it below
    if os.path.isdir(dst) and not os.path.islink(dst):
        shutil.rmtree(dst)
    else:
        os.remove(dst)


def sync(src: str, dst: str, keep_symlinks: bool) -> None:
    os.makedirs(dst, exist_ok=True)
    for name in os.listdir(src):
        s = os.path.join(src, name)
        d = os.path.join(dst, name)
        if keep_symlinks and os.path.islink(s):
            if os.path.isdir(d) and not os.path.islink(d):
                shutil.rmtree(d)
            elif os.path.lexists(d):
                os.remove(d)
            os.symlink(os.readlink(s), d)
            continue

        target = resolve(src, s)
        if target is None:
            clear_if_wrong_type(d, want_dir=False)
            continue

        if os.path.isdir(target):
            clear_if_wrong_type(d, want_dir=True)
            sync(target, d, keep_symlinks)
        else:
            clear_if_wrong_type(d, want_dir=False)
            shutil.copy2(target, d)

if __name__ == "__main__":
    args = sys.argv[1:]
    keep_symlinks = "--keep-symlinks" in args
    if keep_symlinks:
        args.remove("--keep-symlinks")
    if len(args) != 2:
        print(f"Usage: {sys.argv[0]} [--keep-symlinks] <src dir> <dst dir>", file=sys.stderr)
        sys.exit(1)
    sync(os.path.abspath(args[0]), os.path.abspath(args[1]), keep_symlinks)
