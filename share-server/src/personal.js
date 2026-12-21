// Single-owner deployment. Only the Worker can call the library's SQL RPC.
// Each owner has an isolated SQLite database. Video bytes never pass through it.
import { DurableObject } from "cloudflare:workers";
import schema from "../migrations/0001_init.sql";
import privacy from "../migrations/0002_private_links.sql";
import service from "./index.js";
import { ChunkStore } from "./chunks.js";

export class PrivateLibrary extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    const sql = ctx.storage.sql;
    ctx.blockConcurrencyWhile(async () => {
      ctx.storage.transactionSync(() => {
        sql.exec("CREATE TABLE IF NOT EXISTS revisions (id INTEGER PRIMARY KEY)");
        for (const [id, migration] of [schema, privacy].entries()) {
          if (!sql.exec("SELECT id FROM revisions WHERE id = ?", id).toArray().length) {
            sql.exec(migration);
            sql.exec("INSERT INTO revisions VALUES (?)", id);
          }
        }
        sql.exec("CREATE TABLE IF NOT EXISTS chunks (object_key TEXT, upload TEXT, part INTEGER, name TEXT, size INTEGER, PRIMARY KEY(object_key,upload,part))");
        if (env.OWNER_TOKEN_HASH) {
          sql.exec("INSERT INTO uploaders VALUES ('owner', ?, ?) ON CONFLICT(id) DO UPDATE SET token_hash=excluded.token_hash",
            env.OWNER_TOKEN_HASH, Date.now());
        }
      });
    });
  }

  // A batch is a single transaction, including counters and upload state changes.
  execute(statements) {
    return this.ctx.storage.transactionSync(() => statements.map(({query, args}) => {
      const cursor = this.ctx.storage.sql.exec(query, ...args);
      const results = cursor.toArray();
      return {results, meta: {changes: cursor.rowsWritten}};
    }));
  }
}

// The shared handler uses the same parameterized statements with D1 or SQLite.
function bindings(env) {
  const library = env.LIBRARIES.getByName(env.LIBRARY_ID || "local");
  const db = {
    prepare(query) {
      const statement = {
        query, args: [],
        bind(...args) { this.args = args; return this; },
        async run() { return (await db.batch([this]))[0]; },
        async first() { return (await this.run()).results[0] ?? null; },
        all() { return this.run(); }
      };
      return statement;
    },
    batch(statements) { return library.execute(statements.map(({query, args}) => ({query, args}))); }
  };
  return {...env, DB: db, VIDEOS: new ChunkStore(env.CHUNKS, db)};
}

export default {
  fetch(request, env, ctx) { return service.fetch(request, bindings(env), ctx); },
  scheduled(event, env, ctx) { return service.scheduled(event, bindings(env), ctx); }
};
