// Private KV holds immutable parts only. SQL is authoritative for the current
// manifest and all access decisions. A stale KV read cannot authorize a viewer.
export class ChunkStore {
  constructor(kv, db) { this.kv = kv; this.db = db; }

  async createMultipartUpload() { return {uploadId: crypto.randomUUID(), abort: async () => {}}; }

  resumeMultipartUpload(key, upload) {
    return {
      uploadPart: async (part, stream) => {
        const bytes = await new Response(stream).arrayBuffer();
        const name = key + "/" + crypto.randomUUID();
        // A finite backstop also cleans up orphaned writes after interruptions.
        await this.kv.put(name, bytes, {expirationTtl: 32 * 86400});
        const old = await this.db.prepare("SELECT name FROM chunks WHERE object_key=? AND upload=? AND part=?")
          .bind(key, upload, part).first();
        await this.db.prepare("INSERT OR REPLACE INTO chunks VALUES (?, ?, ?, ?, ?)")
          .bind(key, upload, part, name, bytes.byteLength).run();
        if (old) await this.kv.delete(old.name);
        return {etag: name};
      },
      complete: async parts => {
        const rows = await this.manifest(key);
        if (rows.length !== parts.length || rows.some((r,i) => r.upload !== upload || r.name !== parts[i].etag || r.part !== i+1)) {
          throw new Error("Missing video part");
        }
      },
      abort: () => this.delete(key, upload)
    };
  }

  async manifest(key) {
    return (await this.db.prepare("SELECT * FROM chunks WHERE object_key=? ORDER BY part").bind(key).all()).results;
  }

  async delete(key, upload) {
    const rows = await this.manifest(key);
    for (const row of rows) {
      if (!upload || upload === row.upload) await this.kv.delete(row.name);
    }
    if (upload) await this.db.prepare("DELETE FROM chunks WHERE object_key=? AND upload=?").bind(key, upload).run();
    else await this.db.prepare("DELETE FROM chunks WHERE object_key=?").bind(key).run();
  }

  async head(key) {
    const rows = await this.manifest(key);
    return rows.length ? {size: rows.reduce((n,r) => n+r.size, 0), httpEtag: '"' + rows[0].upload + '"'} : null;
  }

  async get(key, {range} = {}) {
    const rows = await this.manifest(key);
    if (!rows.length) return null;
    const size = rows.reduce((n,r) => n+r.size, 0);
    const start = range?.offset ?? 0, end = start + (range?.length ?? size);
    const httpEtag = '"' + rows[0].upload + '"';
    const kv = this.kv;
    let offset = 0;
    // Pull one part at a time even for a full-file download.
    const source = new ReadableStream({
      async pull(controller) {
        while (rows.length && offset < end) {
          const row = rows.shift(), base = offset;
          offset += row.size;
          if (offset <= start) continue;
          const bytes = await kv.get(row.name, "arrayBuffer");
          if (!bytes || bytes.byteLength !== row.size) throw new Error("Video part unavailable");
          controller.enqueue(new Uint8Array(bytes).subarray(Math.max(0,start-base), end-base));
          return;
        }
        controller.close();
      }
    });
    const {readable: body, writable} = new FixedLengthStream(Math.min(size, end) - start);
    source.pipeTo(writable).catch(() => {}); // the player can cancel a range when seeking
    return {size, httpEtag, body, arrayBuffer: () => new Response(body).arrayBuffer()};
  }
}
