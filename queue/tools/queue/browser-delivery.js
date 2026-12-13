'use strict';
// Path checks of the host's headless browser broker (browser-broker.js, docs/browser-broker.md), and its one
// way of writing where a worker can write: the worktree delivery of answers and screenshots.
//
// The worker may plant a junction or symbolic link anywhere in its worktree, so every write there is checked
// right before it happens: each folder from the worktree root down is a plain folder that resolves to exactly
// where it should, the file is created new under a temporary name (never opened through an existing name),
// and it gets its final name through a hard link in the same folder, which fails rather than replace anything
// already there. A refused write leaves nothing outside the worktree.

const fs = require('fs');
const path = require('path');

const lower = (p) => p.toLowerCase();

function isInside(child, parent) {
  const rel = path.relative(parent, child);
  return rel === '' || (!!rel && !rel.startsWith('..') && !path.isAbsolute(rel));
}

function assertNoReparse(root, target) {
  // Every component from root (inclusive) to target (inclusive) must be a plain folder or file. lstat
  // reports Windows junctions and symbolic links alike as symbolic links.
  if (!isInside(target, root)) throw new Error('outside its root');
  let cursor = root;
  const parts = path.relative(root, target).split(path.sep).filter(Boolean);
  const check = (p) => {
    const st = fs.lstatSync(p);
    if (st.isSymbolicLink()) throw new Error('a link or junction is not allowed');
    return st;
  };
  let st = check(cursor);
  for (const part of parts) { cursor = path.join(cursor, part); st = check(cursor); }
  const real = fs.realpathSync.native(target);
  const realRoot = fs.realpathSync.native(root);
  if (!isInside(lower(real), lower(realRoot))) throw new Error('resolves outside its root');
  return st;
}

function createWorktreeWriter(worktree, channelDir) {
  worktree = path.resolve(worktree);
  channelDir = path.resolve(channelDir);
  if (!isInside(lower(channelDir), lower(worktree)) || lower(channelDir) === lower(worktree)) throw new Error('the browser channel folder must be below the worktree root');
  const expectedReal = (target) => lower(path.join(fs.realpathSync.native(worktree), path.relative(worktree, target)));
  const assertPlain = (target) => {
    assertNoReparse(worktree, target);
    // Other reparse points too: nothing on the way may redirect, not even to another place in the worktree.
    if (lower(fs.realpathSync.native(target)) !== expectedReal(target)) throw new Error('resolves somewhere else');
  };
  const ensureDir = (dir) => {
    dir = path.resolve(dir);
    if (path.dirname(dir) !== channelDir) throw new Error('not a folder of the browser channel');
    assertPlain(channelDir);
    try { fs.mkdirSync(dir); } catch (e) { if (e.code !== 'EEXIST') throw e; }
    assertPlain(dir);
    if (!fs.lstatSync(dir).isDirectory()) throw new Error('not a folder');
    return dir;
  };
  let seq = 0;
  const writeFile = (dir, name, data, maxBytes) => {
    if (!/^[A-Za-z0-9][A-Za-z0-9_.-]{0,80}$/.test(name) || name.includes('..')) throw new Error('invalid file name');
    if (data.length > maxBytes) throw new Error(`larger than ${maxBytes} bytes`);
    dir = ensureDir(dir);
    const file = path.join(dir, name);
    seq += 1;
    const tmp = path.join(dir, `.${name}.${process.pid}.${seq}.tmp`);
    // 'wx' is CREATE_NEW: it fails on any existing name, a planted link included, and never follows one.
    const fd = fs.openSync(tmp, 'wx');
    try {
      try {
        if (lower(fs.realpathSync.native(tmp)) !== expectedReal(tmp)) throw new Error('the new file resolves somewhere else');
        fs.writeSync(fd, data);
      } finally { fs.closeSync(fd); }
      assertPlain(dir);
      // A rename that never replaces: the link fails when the final name exists (a file, a link, a junction).
      fs.linkSync(tmp, file);
    } finally {
      try { fs.unlinkSync(tmp); } catch (_) { /* the worker's folder; nothing outside it */ }
    }
    return file;
  };
  return { ensureDir, writeFile };
}

module.exports = { lower, isInside, assertNoReparse, createWorktreeWriter };
