import fs from 'node:fs/promises';
import path from 'node:path';

// Only complete file tracks enter this directory. A rename transfers the blocks
// between an active session and storage without copying a multi-gigabyte video.
export class CompletedVideos {
  constructor(root) {
    this.root = path.join(root, 'completed-v1');
    this.entries = new Map();
    this.bytes = 0;
  }

  async load() {
    await fs.mkdir(this.root, { recursive: true, mode: 0o700 });
    for (const item of await fs.readdir(this.root, { withFileTypes: true })) {
      if (!item.isDirectory() || !/^[a-f0-9]{64}$/.test(item.name)) continue;
      try {
        const entry = JSON.parse(await fs.readFile(path.join(this.root, item.name, 'index.json'), 'utf8'));
        if (!Number.isSafeInteger(entry.bytes) || entry.bytes <= 0 || !Number.isSafeInteger(entry.saved)
          || !Number.isSafeInteger(entry.meta?.total) || entry.meta.total <= 0 || !Array.isArray(entry.blocks)
          || !entry.blocks.every(part => Array.isArray(part) && Number.isSafeInteger(part[0]) && part[0] >= 0
            && Number.isSafeInteger(part[1]) && part[1] > 0 && part[0] + part[1] <= entry.meta.total
            && /^[a-f0-9]{64}$/.test(part[2])))
          throw new Error('Invalid completed video');
        this.entries.set(item.name, entry); this.bytes += entry.bytes;
      } catch { await fs.rm(path.join(this.root, item.name), { recursive: true, force: true }); }
    }
  }

  async drop(key) {
    const entry = this.entries.get(key);
    if (!entry) return;
    await fs.rm(path.join(this.root, key), { recursive: true, force: true });
    this.entries.delete(key); this.bytes -= entry.bytes;
  }

  async trim(budget, hours) {
    const cutoff = Date.now() - hours * 3600000;
    for (const [key, entry] of this.entries) {
      if (!hours || entry.saved <= cutoff) await this.drop(key);
    }
    if (this.bytes <= budget) return;
    for (const [key] of [...this.entries].sort((a, b) => a[1].saved - b[1].saved)) {
      await this.drop(key);
      if (this.bytes <= budget) break;
    }
  }

  async save(resource) {
    const blocks = [...resource.pages.values()].flatMap(page => [...page.values()])
      .sort((a, b) => a.start - b.start || b.length - a.length);
    const total = resource.meta?.total;
    if (!total || !blocks.length || resource.manifestURL) return false;
    let end = 0;
    for (const block of blocks) {
      if (block.revision !== resource.owner.cacheRevision || block.start > end || block.start + block.length > total) return false;
      end = Math.max(end, block.start + block.length);
    }
    if (end !== total) return false;
    const entry = { saved: Date.now(), source: resource.key, meta: resource.meta,
      bytes: blocks.reduce((sum, block) => sum + block.length, 0),
      blocks: blocks.map(block => [block.start, block.length, block.digest]) };
    await fs.writeFile(path.join(resource.directory, 'index.json'), JSON.stringify(entry), { mode: 0o600 });
    await this.drop(resource.resumeKey);
    await fs.rename(resource.directory, path.join(this.root, resource.resumeKey));
    this.entries.set(resource.resumeKey, entry); this.bytes += entry.bytes;
    return true;
  }

  async take(resource, entry) {
    const key = resource.resumeKey;
    if (this.entries.get(key) !== entry) return false;
    const directory = path.join(this.root, key);
    let end = 0, bytes = 0;
    try {
      for (let index = 0; index < entry.blocks.length; index += 32) {
        const stats = [];
        for (const [start, length, digest] of entry.blocks.slice(index, index + 32)) {
          if (!Number.isSafeInteger(start) || !Number.isSafeInteger(length) || start < 0 || start > end || length <= 0
            || start + length > entry.meta.total || !/^[a-f0-9]{64}$/.test(digest)) throw new Error('Invalid block');
          end = Math.max(end, start + length); bytes += length;
          stats.push([path.join(directory, `${start}-${length}`), length]);
        }
        await Promise.all(stats.map(async ([file, length]) => {
          const stat = await fs.lstat(file);
          if (!stat.isFile() || stat.size !== length) throw new Error('Missing video bytes');
        }));
      }
      if (end !== entry.meta.total || bytes !== entry.bytes) throw new Error('Incomplete video');
      await fs.rename(directory, resource.directory);
    } catch { await this.drop(key); return false; }
    this.entries.delete(key); this.bytes -= entry.bytes;
    return true;
  }
}
