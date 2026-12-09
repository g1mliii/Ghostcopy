import assert from 'node:assert/strict';
import { readdir, readFile } from 'node:fs/promises';
import { after, before, beforeEach, describe, test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

// Row-level security is GhostCopy's security boundary: the publishable key is
// compiled into every client, so anyone can talk to PostgREST as `anon` or as
// their own `authenticated` user. This checks, table by table, that user A can
// neither read nor write user B's rows - and, because a control that blocks
// everything also "passes" (tasks/lessons.md, 2026-09-14), that A can still do
// all of it to A's own rows.
//
// The database is the real thing, not a hand-written imitation of it:
// supabase/schema.sql (the dumped schema, with its policies and grants) and
// then every migration from 20260911000000 on, which is where that dump stops.
// Only hosted platform pieces are stubbed - auth.uid(), Vault, pg_net, cron.
// Nothing touches the production project.

const db = new PGlite();
const uid = (n) => `00000000-0000-0000-0000-${String(n).padStart(12, '0')}`;
const A = uid(1);
const B = uid(2);
const hex = (c) => c.repeat(64);
// The first migration supabase/schema.sql does not include. Regenerating
// schema.sql means moving this to the first migration after the new dump, or
// the test re-applies migrations the dump already holds and fails on
// "already exists".
const DUMP_COVERS_BEFORE = '20260911000000';

before(async () => {
  await db.exec(`
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
    CREATE ROLE supabase_admin; CREATE ROLE supabase_realtime_admin;
    GRANT anon, authenticated, service_role TO CURRENT_USER;
    CREATE SCHEMA auth; CREATE SCHEMA extensions; CREATE SCHEMA vault;
    CREATE SCHEMA net; CREATE SCHEMA cron; CREATE SCHEMA storage;
    CREATE TABLE auth.users(id uuid PRIMARY KEY, is_anonymous boolean DEFAULT false,
      email text, phone text, encrypted_password text, raw_user_meta_data jsonb,
      created_at timestamptz DEFAULT now(), last_sign_in_at timestamptz);
    CREATE TABLE auth.identities(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES auth.users ON DELETE CASCADE, provider text, identity_data jsonb);
    CREATE TABLE auth.sessions(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES auth.users ON DELETE CASCADE,
      created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now());
    -- PostgREST puts the caller's claims in these settings; auth.uid() and
    -- auth.role() read them back, as on the hosted platform.
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
      $$ SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS
      $$ SELECT nullif(current_setting('request.jwt.claim.role', true), '') $$;
    CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS
      $$ SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
    GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
    CREATE TABLE vault.decrypted_secrets(name text, decrypted_secret text);
    CREATE FUNCTION net.http_post(url text, headers jsonb DEFAULT '{}', body jsonb DEFAULT '{}',
      params jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 1000)
      RETURNS bigint LANGUAGE sql AS $$ SELECT 1::bigint $$;
    GRANT USAGE ON SCHEMA net TO anon, authenticated, service_role;
    CREATE TABLE cron.job(jobid bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      jobname text UNIQUE, schedule text, command text);
    CREATE FUNCTION cron.schedule(n text, s text, c text) RETURNS bigint LANGUAGE sql AS $$
      INSERT INTO cron.job(jobname, schedule, command) VALUES (n, s, c)
      ON CONFLICT (jobname) DO UPDATE SET schedule = s, command = c RETURNING jobid $$;
    CREATE FUNCTION cron.unschedule(i bigint) RETURNS boolean LANGUAGE sql AS
      $$ DELETE FROM cron.job WHERE jobid = i RETURNING true $$;
    CREATE FUNCTION cron.unschedule(n text) RETURNS boolean LANGUAGE sql AS
      $$ DELETE FROM cron.job WHERE jobname = n RETURNING true $$;
    CREATE PUBLICATION supabase_realtime;
  `);
  const schema = (await readFile(new URL('../../supabase/schema.sql', import.meta.url), 'utf8'))
    // Extensions are hosted-platform features PGlite does not ship; the
    // functions that call them are stubbed above.
    .replace(/^CREATE EXTENSION.*$/gm, '');
  await db.exec(schema);
  // The dump empties search_path and turns row security off for itself; a
  // PostgREST session has neither.
  await db.exec(`SET search_path = "$user", public, extensions; SET row_security = on`);
  const directory = new URL('../../supabase/migrations/', import.meta.url);
  const migrations = (await readdir(directory)).filter((f) => f >= DUMP_COVERS_BEFORE).sort();
  assert.ok(migrations.length > 0);
  for (const name of migrations) await db.exec(await readFile(new URL(name, directory), 'utf8'));
});
after(() => db.close());

beforeEach(async () => {
  await db.exec(`
    RESET ROLE;
    TRUNCATE auth.users CASCADE;
    TRUNCATE public.user_rate_limit;
    UPDATE private.cloud_consent_settings SET enforce_all_accounts = true;
  `);
  await db.query('INSERT INTO auth.users(id) VALUES ($1), ($2)', [A, B]);
  // Both are authorized adults, so the consent policies let their own rows
  // through and only ownership decides.
  await db.query(`
    INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version,
      status, cloud_sync, file_sync)
    SELECT id, 'adult', 'US', private.notice_version(), 'authorized', true, true
    FROM auth.users`);
  for (const [owner, tag] of [[A, 'a'], [B, 'b']]) {
    await db.query(`INSERT INTO public.clipboard(user_id, content, device_type)
      VALUES ($1, $2, 'windows')`, [owner, `clip of ${tag}`]);
    await db.query(`INSERT INTO public.devices(user_id, device_type, device_name, fcm_token)
      VALUES ($1, 'android', $2, $3)`, [owner, `phone ${tag}`, `token-${tag}`]);
    await db.query(`INSERT INTO public.mobile_link_tokens(user_id, token, pin_hash, expires_at)
      VALUES ($1, $2, $3, now() + interval '5 minutes')`, [owner, hex(tag), hex(tag)]);
  }
});

/// Run [work] as [user] through the same role and claims PostgREST would use.
/// [user] null is the anon role. Everything is rolled back afterwards.
async function as(user, work) {
  return db.transaction(async (tx) => {
    await tx.exec(`SET LOCAL ROLE ${user ? 'authenticated' : 'anon'}`);
    await tx.query(`SELECT set_config('request.jwt.claim.sub', $1, true),
      set_config('request.jwt.claim.role', $2, true),
      set_config('request.jwt.claims', $3, true)`,
    [user ?? '', user ? 'authenticated' : 'anon',
      JSON.stringify(user ? { sub: user, role: 'authenticated' } : { role: 'anon' })]);
    try {
      return await work(tx);
    } finally {
      await tx.rollback();
    }
  });
}

const denied = /row-level security|permission denied/;

/// Assert [sql] is refused, without aborting the surrounding transaction.
async function refused(tx, sql, params = [], message) {
  await tx.exec('SAVEPOINT refused');
  await assert.rejects(tx.query(sql, params), denied, message);
  await tx.exec('ROLLBACK TO SAVEPOINT refused');
}

const owners = async (tx, table) =>
  (await tx.query(`SELECT user_id FROM public.${table} ORDER BY user_id`)).rows.map((r) => r.user_id);

describe('clipboard', () => {
  test('A reads only A\'s clips', async () => {
    assert.deepEqual(await as(A, (tx) => owners(tx, 'clipboard')), [A]);
  });

  test('A cannot insert a clip as B', async () => {
    await as(A, async (tx) => {
      await refused(tx, `INSERT INTO public.clipboard(user_id, content, device_type)
        VALUES ($1, 'planted', 'windows')`, [B]);
    });
  });

  test('A cannot update or delete B\'s clips, nor give A\'s to B', async () => {
    await as(A, async (tx) => {
      assert.equal((await tx.query(`UPDATE public.clipboard SET content = 'x' WHERE user_id = $1`, [B])).affectedRows, 0);
      assert.equal((await tx.query(`DELETE FROM public.clipboard WHERE user_id = $1`, [B])).affectedRows, 0);
      await refused(tx, `UPDATE public.clipboard SET user_id = $1 WHERE user_id = $2`, [B, A]);
    });
    const b = await db.query(`SELECT content FROM public.clipboard WHERE user_id = $1`, [B]);
    assert.deepEqual(b.rows, [{ content: 'clip of b' }]);
  });

  test('unfiltered writes reach only A\'s clips', async () => {
    // No WHERE, and nothing read in SET: only the UPDATE and DELETE policies
    // decide which rows these touch, not the SELECT policy.
    await as(A, async (tx) => {
      assert.equal((await tx.query(`UPDATE public.clipboard SET is_encrypted = false`)).affectedRows, 1);
      assert.equal((await tx.query(`DELETE FROM public.clipboard`)).affectedRows, 1);
    });
  });

  test('A can still insert, update and delete A\'s own clips', async () => {
    await as(A, async (tx) => {
      await tx.query(`INSERT INTO public.clipboard(user_id, content, device_type)
        VALUES ($1, 'new', 'macos')`, [A]);
      assert.equal((await tx.query(`UPDATE public.clipboard SET content = 'edited' WHERE user_id = $1`, [A])).affectedRows, 2);
      assert.equal((await tx.query(`DELETE FROM public.clipboard WHERE user_id = $1`, [A])).affectedRows, 2);
    });
  });

  test('revoked consent hides even A\'s own clips', async () => {
    await db.query(`UPDATE public.cloud_authorizations SET status = 'revoked', revoked_at = now() WHERE user_id = $1`, [A]);
    assert.deepEqual(await as(A, (tx) => owners(tx, 'clipboard')), []);
  });
});

describe('devices (FCM tokens)', () => {
  test('A reads only A\'s devices and tokens', async () => {
    const rows = await as(A, async (tx) => (await tx.query(`SELECT user_id, fcm_token FROM public.devices`)).rows);
    assert.deepEqual(rows, [{ user_id: A, fcm_token: 'token-a' }]);
  });

  test('A cannot register a device for B', async () => {
    await as(A, async (tx) => {
      await refused(tx, `INSERT INTO public.devices(user_id, device_type, device_name)
        VALUES ($1, 'ios', 'planted')`, [B]);
    });
  });

  test('A cannot take, change or delete B\'s token', async () => {
    await as(A, async (tx) => {
      assert.equal((await tx.query(`UPDATE public.devices SET fcm_token = 'stolen' WHERE user_id = $1`, [B])).affectedRows, 0);
      assert.equal((await tx.query(`DELETE FROM public.devices WHERE user_id = $1`, [B])).affectedRows, 0);
      await refused(tx, `UPDATE public.devices SET user_id = $1 WHERE user_id = $2`, [B, A]);
    });
    const b = await db.query(`SELECT fcm_token FROM public.devices WHERE user_id = $1`, [B]);
    assert.deepEqual(b.rows, [{ fcm_token: 'token-b' }]);
  });

  test('unfiltered writes reach only A\'s devices', async () => {
    // No WHERE, and nothing read in SET: only the UPDATE and DELETE policies
    // decide which rows these touch, not the SELECT policy.
    await as(A, async (tx) => {
      assert.equal((await tx.query(`UPDATE public.devices SET last_active = now()`)).affectedRows, 1);
      assert.equal((await tx.query(`DELETE FROM public.devices`)).affectedRows, 1);
    });
  });

  // claim_fcm_token / claim_wns_channel are SECURITY DEFINER, so RLS does not
  // guard them - their own ownership check does. Ported from #156.
  const deviceOf = async (owner) =>
    (await db.query('SELECT id FROM public.devices WHERE user_id = $1', [owner])).rows[0].id;
  const wns = (tag) => `https://wns2-bl2p.notify.windows.com/w/?token=${tag}`;
  const fcm = (tag) => 'fcm-token-'.padEnd(64, tag);

  test('A cannot claim a push token or WNS channel onto B\'s device', async () => {
    const theirs = await deviceOf(B);
    await as(A, async (tx) => {
      assert.equal((await tx.query('SELECT public.claim_fcm_token($1, $2) AS ok', [theirs, fcm('x')])).rows[0].ok, false);
      assert.equal((await tx.query('SELECT public.claim_wns_channel($1, $2) AS ok', [theirs, wns('x')])).rows[0].ok, false);
    });
    const b = await db.query('SELECT fcm_token, wns_channel_uri FROM public.devices WHERE user_id = $1', [B]);
    assert.deepEqual(b.rows, [{ fcm_token: 'token-b', wns_channel_uri: null }]);
  });

  test('A can claim a push token and WNS channel onto A\'s own device', async () => {
    const mine = await deviceOf(A);
    await as(A, async (tx) => {
      assert.equal((await tx.query('SELECT public.claim_fcm_token($1, $2) AS ok', [mine, fcm('n')])).rows[0].ok, true);
      assert.equal((await tx.query('SELECT public.claim_wns_channel($1, $2) AS ok', [mine, wns('a')])).rows[0].ok, true);
    });
  });

  test('anon cannot call the claim functions', async () => {
    const theirs = await deviceOf(B);
    await as(null, async (tx) => {
      await refused(tx, 'SELECT public.claim_fcm_token($1, $2)', [theirs, fcm('x')]);
      await refused(tx, 'SELECT public.claim_wns_channel($1, $2)', [theirs, wns('x')]);
    });
  });

  test('A can still register, update and remove A\'s own device', async () => {
    await as(A, async (tx) => {
      await tx.query(`INSERT INTO public.devices(user_id, device_type, device_name)
        VALUES ($1, 'ios', 'tablet')`, [A]);
      assert.equal((await tx.query(`UPDATE public.devices SET device_name = 'renamed' WHERE user_id = $1`, [A])).affectedRows, 2);
      assert.equal((await tx.query(`DELETE FROM public.devices WHERE user_id = $1`, [A])).affectedRows, 2);
    });
  });
});

describe('mobile_link_tokens', () => {
  test('no user can read link tokens at all, their own included', async () => {
    await as(A, async (tx) => {
      await refused(tx, `SELECT * FROM public.mobile_link_tokens`);
    });
  });

  test('A cannot create a link token for B', async () => {
    await as(A, async (tx) => {
      await refused(tx, `INSERT INTO public.mobile_link_tokens(user_id, token, pin_hash, expires_at)
        VALUES ($1, $2, $2, now() + interval '5 minutes')`, [B, hex('c')]);
    });
  });

  test('A cannot delete B\'s link tokens, but can delete A\'s', async () => {
    await as(A, async (tx) => {
      // No SELECT grant, so the WHERE cannot name a column; RLS still
      // scopes the delete to A's rows.
      assert.equal((await tx.query(`DELETE FROM public.mobile_link_tokens`)).affectedRows, 1);
    });
    const left = await db.query(`SELECT user_id FROM public.mobile_link_tokens ORDER BY user_id`);
    assert.deepEqual(left.rows.map((r) => r.user_id), [A, B]); // rolled back
  });

  test('A can create A\'s own link token', async () => {
    await as(A, async (tx) => {
      await tx.query(`INSERT INTO public.mobile_link_tokens(user_id, token, pin_hash, expires_at)
        VALUES ($1, $2, $2, now() + interval '5 minutes')`, [A, hex('d')]);
    });
  });
});

describe('consent records', () => {
  test('A reads only A\'s cloud authorization', async () => {
    assert.deepEqual(await as(A, (tx) => owners(tx, 'cloud_authorizations')), [A]);
  });

  test('no user can write a cloud authorization, their own included', async () => {
    await as(A, async (tx) => {
      await refused(tx, `UPDATE public.cloud_authorizations SET status = 'authorized' WHERE user_id = $1`, [B]);
      await refused(tx, `DELETE FROM public.cloud_authorizations`);
      await refused(tx, `INSERT INTO public.cloud_authorizations(user_id, account_kind, country,
        notice_version, status) VALUES ($1, 'adult', 'US', 'x', 'authorized')`, [A]);
    });
  });

  test('the private consent tables are out of reach entirely', async () => {
    const tables = (await db.query(`SELECT tablename FROM pg_tables WHERE schemaname = 'private' ORDER BY 1`))
      .rows.map((r) => r.tablename);
    assert.ok(tables.includes('parental_consent_requests'), tables.join());
    for (const user of [A, null]) {
      for (const table of tables) {
        await as(user, async (tx) => {
          await refused(tx, `SELECT 1 FROM private.${table} LIMIT 1`, [], table);
        });
      }
    }
  });
});

describe('anonymous callers', () => {
  for (const table of ['clipboard', 'devices', 'mobile_link_tokens', 'cloud_authorizations']) {
    test(`anon reads nothing from ${table}`, async () => {
      await as(null, async (tx) => {
        try {
          assert.equal((await tx.query(`SELECT 1 FROM public.${table}`)).rows.length, 0);
        } catch (error) {
          assert.match(error.message, denied);
        }
      });
    });
  }
});

test('every public table has row-level security on', async () => {
  const off = await db.query(`SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND NOT c.relrowsecurity`);
  assert.deepEqual(off.rows, []);
});
