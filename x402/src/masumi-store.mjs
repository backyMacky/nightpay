import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import path from "node:path";

/**
 * Durable file-backed Masumi quote store.
 *
 * A paid retry must be answered with the exact requirements the buyer was
 * quoted, so quotes cannot live only in memory. This store serializes mutations
 * per process and writes the whole map atomically. It is suitable for a single
 * gateway process; multi-instance deployments need a backend with
 * cross-process conditional writes (Postgres/Redis) implementing the same
 * `get`/`updateTerms` contract.
 */
export class FileMasumiTermsStorage {
  static async open({ filePath, maxEntries = 10_000 }) {
    const store = new FileMasumiTermsStorage({ filePath, maxEntries });
    await store.init();
    return store;
  }

  constructor({ filePath, maxEntries = 10_000 }) {
    if (!filePath) throw new Error("FileMasumiTermsStorage requires filePath");
    this.filePath = path.resolve(filePath);
    this.maxEntries = maxEntries;
    this.records = new Map();
    this.queue = Promise.resolve();
    this.initialized = null;
  }

  init() {
    if (!this.initialized) {
      this.initialized = this.#load();
    }
    return this.initialized;
  }

  async #load() {
    await mkdir(path.dirname(this.filePath), { recursive: true, mode: 0o700 });
    try {
      const raw = await readFile(this.filePath, "utf8");
      const parsed = JSON.parse(raw);
      const entries = Array.isArray(parsed?.entries) ? parsed.entries : [];
      for (const entry of entries) {
        if (!entry?.digest || !entry?.terms) continue;
        this.records.set(entry.digest, {
          terms: entry.terms,
          storedAt: Number(entry.storedAt) || 0,
        });
      }
    } catch (error) {
      if (error.code !== "ENOENT") {
        throw new Error(`cannot read Masumi terms store ${this.filePath}: ${error.message}`);
      }
    }
    this.#prune();
  }

  async get(digest) {
    await this.init();
    return this.records.get(digest)?.terms;
  }

  async updateTerms(digest, update) {
    await this.init();
    return this.#enqueue(async () => {
      const current = this.records.get(digest)?.terms;
      const next = update(current);
      if (next === current) {
        return { terms: current, status: "unchanged" };
      }
      if (next === undefined) {
        this.records.delete(digest);
        await this.#persist();
        return { terms: undefined, status: "deleted" };
      }
      this.records.set(digest, { terms: next, storedAt: Date.now() });
      this.#prune();
      await this.#persist();
      return { terms: next, status: "updated" };
    });
  }

  #enqueue(work) {
    const run = this.queue.then(work, work);
    this.queue = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  #prune() {
    if (this.records.size <= this.maxEntries) return;
    const ordered = [...this.records.entries()].sort(
      (a, b) => a[1].storedAt - b[1].storedAt,
    );
    for (const [digest] of ordered.slice(0, this.records.size - this.maxEntries)) {
      this.records.delete(digest);
    }
  }

  async #persist() {
    const payload = {
      version: 1,
      updated_at: new Date().toISOString(),
      entries: [...this.records.entries()].map(([digest, entry]) => ({
        digest,
        storedAt: entry.storedAt,
        terms: entry.terms,
      })),
    };
    const tmp = `${this.filePath}.${process.pid}.${Date.now()}.tmp`;
    await writeFile(tmp, `${JSON.stringify(payload)}\n`, { mode: 0o600 });
    try {
      await rename(tmp, this.filePath);
    } catch (error) {
      // Windows can refuse to replace an existing destination.
      if (["EPERM", "EEXIST", "EACCES"].includes(error.code)) {
        await rm(this.filePath, { force: true });
        await rename(tmp, this.filePath);
      } else {
        await rm(tmp, { force: true });
        throw error;
      }
    }
  }
}
