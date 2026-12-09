import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { after, before, beforeEach, test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

// Direct per-table RLS contract tests executed in PostgreSQL/WASM (PGlite)
// against the real SQL migrations. Never touches any network or production DB.
const db = new PGlite();
const userA = '00000000-0000-0000-0000-00000000000a';
const userB = '00000000-0000-0000-0000-00000000000b';
const validFcmToken = 'fcm-token-'.padEnd(64, 'a');
const validFcmTokenB = 'fcm-token-'.padEnd(64, 'b');
const validWnsUri = 'https://wns2-bl2p.notify.windows.com/w/?token=userA-channel';
const validWnsUriB = 'https://wns2-bl2p.notify.windows.com/w/?token=userB-channel';
const sha256A = 'a'.repeat(64);
const sha256B = 'b'.repeat(64);

async function runMigration(name) {
  const sql = await readFile(
    new URL(`../../supabase/migrations/${name}`, import.meta.url),
    'utf8',
  );
  await db.exec(sql);
}

async function asRole(role, sub, query, params = []) {
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, false)", [sub ?? '']);
  await db.query("SELECT set_config('request.jwt.claim.role', $1, false)", [role]);
  await db.exec(`SET ROLE ${role}`);
  try {
    return await db.query(query, params);
  } finally {
    await db.exec('RESET ROLE');
  }
}

const asUser = (userId, query, params = []) => asRole('authenticated', userId, query, params);
const asAnon = (query, params = []) => asRole('anon', '', query, params);

async function authorizeAdult(userId) {
  await db.query(
    `INSERT INTO public.cloud_authorizations(
       user_id, account_kind, country, notice_version, status, cloud_sync, file_sync
     ) VALUES ($1, 'adult', 'US', '2026-11-12-v3', 'authorized', true, true)`,
    [userId],
  );
}

before(async () => {
  // Stand up the minimal Supabase auth/platform schemas and base tables, then
  // apply the real RLS, push-token, and consent migrations verbatim.
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;

    CREATE SCHEMA auth;
    CREATE SCHEMA vault;
    CREATE SCHEMA net;
    CREATE SCHEMA cron;

    CREATE TABLE auth.users (
      id uuid PRIMARY KEY,
      is_anonymous boolean DEFAULT false,
      email text,
      phone text,
      encrypted_password text
    );
    CREATE TABLE auth.identities (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES auth.users(id) ON DELETE CASCADE,
      provider text,
      identity_data jsonb
    );
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
    $$;
    CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
      SELECT nullif(current_setting('request.jwt.claim.role', true), '');
    $$;
    GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;

    CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);
    CREATE FUNCTION net.http_post(
      url text, headers jsonb, body jsonb, timeout_milliseconds integer
    ) RETURNS bigint LANGUAGE sql AS $$ SELECT 1::bigint; $$;
    CREATE FUNCTION cron.schedule(text, text, text)
    RETURNS bigint LANGUAGE sql AS $$ SELECT 1::bigint; $$;

    CREATE TABLE public.clipboard (
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
      content text NOT NULL,
      device_type text NOT NULL DEFAULT 'linux',
      device_name text,
      target_device_type text[],
      content_type text DEFAULT 'text',
      file_size_bytes bigint,
      rich_text_format text,
      is_encrypted boolean NOT NULL DEFAULT false,
      storage_path text,
      created_at timestamptz NOT NULL DEFAULT now()
    );
    CREATE TABLE public.devices (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
      device_type text NOT NULL DEFAULT 'android',
      device_name text NOT NULL DEFAULT 'Phone',
      fcm_token text,
      last_active timestamptz NOT NULL DEFAULT now()
    );
    CREATE TABLE public.mobile_link_tokens (
      token text PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
      expires_at timestamptz NOT NULL DEFAULT now() + interval '5 minutes'
    );
    CREATE TABLE public.app_config (
      key text PRIMARY KEY,
      enabled boolean NOT NULL DEFAULT false
    );

    ALTER TABLE public.clipboard ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.devices ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.mobile_link_tokens ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.app_config ENABLE ROW LEVEL SECURITY;

    REVOKE ALL ON public.clipboard, public.devices, public.mobile_link_tokens, public.app_config
      FROM PUBLIC, anon, authenticated;
    GRANT SELECT, INSERT, UPDATE, DELETE ON public.clipboard, public.devices TO authenticated;
    GRANT INSERT, DELETE ON public.mobile_link_tokens TO authenticated;
    GRANT SELECT ON public.app_config TO authenticated;
    GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
    GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;

    CREATE POLICY users_insert_own_tokens ON public.mobile_link_tokens
      FOR INSERT TO authenticated WITH CHECK (user_id = (SELECT auth.uid()));
    CREATE POLICY users_delete_own_tokens ON public.mobile_link_tokens
      FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));
  `);

  // Apply real production migrations for clipboard/devices RLS, FCM/WNS claims,
  // and all consent tables + restrictive policies.
  await runMigration('20251228181527_fix_rls_initplan_optimization.sql');
  await runMigration('20260923120000_claim_fcm_token.sql');
  await runMigration('20261111120000_desktop_push.sql');
  await runMigration('20261112220000_cloud_consent_authorization.sql');
  await runMigration('20261112221000_consent_service_operations.sql');
  await runMigration('20261112222000_parent_account_and_cleanup.sql');
  await runMigration('20261117120000_cloud_authorizations_realtime.sql');
  await runMigration('20261117130000_store_consent_refs.sql');
  await runMigration('20261129190000_keep_consent_policy_helpers_private.sql');
  await runMigration('20261129190500_enforce_unique_windows_push_channels.sql');
});

after(() => db.close());

beforeEach(async () => {
  await db.exec(`
    RESET ROLE;
    SELECT set_config('request.jwt.claim.sub', '', false);
    SELECT set_config('request.jwt.claim.role', '', false);
    TRUNCATE auth.users CASCADE;
    TRUNCATE private.parental_consent_requests, private.consent_events,
      private.consent_audit, private.consent_rate_limits, private.kws_deletion_queue CASCADE;
    UPDATE private.cloud_consent_settings
      SET enforce_all_accounts = true, child_consent_enabled = false;
  `);
  await db.query('INSERT INTO auth.users(id) VALUES ($1), ($2)', [userA, userB]);
  await authorizeAdult(userA);
  await authorizeAdult(userB);
});

test('RLS is enabled on every user-data and consent table', async () => {
  const expectedTables = [
    ['public', 'clipboard'],
    ['public', 'devices'],
    ['public', 'mobile_link_tokens'],
    ['public', 'cloud_authorizations'],
    ['private', 'cloud_consent_settings'],
    ['private', 'parental_consent_requests'],
    ['private', 'consent_events'],
    ['private', 'consent_audit'],
    ['private', 'consent_rate_limits'],
    ['private', 'kws_deletion_queue'],
  ];
  for (const [schema, table] of expectedTables) {
    const { rows } = await db.query(
      'SELECT rowsecurity FROM pg_tables WHERE schemaname = $1 AND tablename = $2',
      [schema, table],
    );
    assert.equal(rows.length, 1, `Expected table ${schema}.${table} to exist`);
    assert.equal(rows[0].rowsecurity, true, `Expected RLS enabled on ${schema}.${table}`);
  }
});

test('clipboard: user A cannot select, insert, update, or delete user B rows', async () => {
  const rowA = (
    await asUser(
      userA,
      "INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'secret-A') RETURNING id",
      [userA],
    )
  ).rows[0];
  const rowB = (
    await asUser(
      userB,
      "INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'secret-B') RETURNING id",
      [userB],
    )
  ).rows[0];

  // SELECT: user A sees only their own clip.
  const visibleToA = (await asUser(userA, 'SELECT id, content FROM public.clipboard')).rows;
  assert.deepEqual(visibleToA, [{ id: rowA.id, content: 'secret-A' }]);

  // INSERT: user A cannot forge a clip belonging to user B.
  await assert.rejects(
    asUser(userA, "INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'forged')", [userB]),
    /row-level security/,
  );

  // UPDATE: user A cannot modify user B's row or reassign own row to user B.
  const updatedB = await asUser(
    userA,
    "UPDATE public.clipboard SET content = 'tampered' WHERE id = $1 RETURNING id",
    [rowB.id],
  );
  assert.equal(updatedB.rows.length, 0);
  await assert.rejects(
    asUser(userA, 'UPDATE public.clipboard SET user_id = $1 WHERE id = $2', [userB, rowA.id]),
    /row-level security/,
  );

  // DELETE: user A cannot delete user B's row.
  const deletedB = await asUser(
    userA,
    'DELETE FROM public.clipboard WHERE id = $1 RETURNING id',
    [rowB.id],
  );
  assert.equal(deletedB.rows.length, 0);

  // Verify user B's row is completely untouched.
  const stillB = (
    await db.query('SELECT content FROM public.clipboard WHERE id = $1', [rowB.id])
  ).rows;
  assert.deepEqual(stillB, [{ content: 'secret-B' }]);

  // User A can still update and delete their own row.
  await asUser(userA, "UPDATE public.clipboard SET content = 'edited-A' WHERE id = $1", [rowA.id]);
  assert.equal(
    (await asUser(userA, 'DELETE FROM public.clipboard WHERE id = $1 RETURNING id', [rowA.id]))
      .rows.length,
    1,
  );

  // Anon has zero access.
  await assert.rejects(asAnon('SELECT * FROM public.clipboard'), /permission denied/);
  await assert.rejects(
    asAnon("INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'anon')", [userB]),
    /permission denied/,
  );
});

test('devices and push tokens: user A cannot select, insert, update, delete, or claim user B devices', async () => {
  const devA = (
    await asUser(
      userA,
      `INSERT INTO public.devices(user_id, device_name, fcm_token, wns_channel_uri)
       VALUES ($1, 'A-Phone', $2, $3) RETURNING id`,
      [userA, validFcmToken, validWnsUri],
    )
  ).rows[0];
  const devB = (
    await asUser(
      userB,
      `INSERT INTO public.devices(user_id, device_name, fcm_token, wns_channel_uri)
       VALUES ($1, 'B-Phone', $2, $3) RETURNING id`,
      [userB, validFcmTokenB, validWnsUriB],
    )
  ).rows[0];

  // SELECT: user A cannot see user B's devices or tokens.
  const visibleToA = (await asUser(userA, 'SELECT id, fcm_token FROM public.devices')).rows;
  assert.deepEqual(visibleToA, [{ id: devA.id, fcm_token: validFcmToken }]);

  // INSERT: user A cannot register a device under user B.
  await assert.rejects(
    asUser(
      userA,
      "INSERT INTO public.devices(user_id, device_name) VALUES ($1, 'Rogue')",
      [userB],
    ),
    /row-level security/,
  );

  // UPDATE: user A cannot mutate user B's device or re-owner their own device to user B.
  const updatedB = await asUser(
    userA,
    "UPDATE public.devices SET device_name = 'Hijacked', fcm_token = NULL WHERE id = $1 RETURNING id",
    [devB.id],
  );
  assert.equal(updatedB.rows.length, 0);
  await assert.rejects(
    asUser(userA, 'UPDATE public.devices SET user_id = $1 WHERE id = $2', [userB, devA.id]),
    /row-level security/,
  );

  // DELETE: user A cannot delete user B's device.
  const deletedB = await asUser(
    userA,
    'DELETE FROM public.devices WHERE id = $1 RETURNING id',
    [devB.id],
  );
  assert.equal(deletedB.rows.length, 0);

  // SECURITY DEFINER push-token claims must refuse writing into user B's device row.
  const fcmClaim = (
    await asUser(userA, 'SELECT public.claim_fcm_token($1, $2) AS ok', [devB.id, validFcmToken])
  ).rows[0];
  assert.equal(fcmClaim.ok, false);
  const wnsClaim = (
    await asUser(userA, 'SELECT public.claim_wns_channel($1, $2) AS ok', [devB.id, validWnsUri])
  ).rows[0];
  assert.equal(wnsClaim.ok, false);

  // Confirm user B's device row and push tokens remain intact.
  const intactB = (
    await db.query(
      'SELECT device_name, fcm_token, wns_channel_uri FROM public.devices WHERE id = $1',
      [devB.id],
    )
  ).rows[0];
  assert.deepEqual(intactB, {
    device_name: 'B-Phone',
    fcm_token: validFcmTokenB,
    wns_channel_uri: validWnsUriB,
  });

  // Anon cannot touch devices or claim RPCs.
  await assert.rejects(asAnon('SELECT * FROM public.devices'), /permission denied/);
  await assert.rejects(
    asAnon('SELECT public.claim_fcm_token($1, $2)', [devB.id, validFcmToken]),
    /permission denied/,
  );
  await assert.rejects(
    asAnon('SELECT public.claim_wns_channel($1, $2)', [devB.id, validWnsUri]),
    /permission denied/,
  );
});

test('mobile_link_tokens: user A cannot select, insert, update, or delete user B tokens', async () => {
  await asUser(userA, 'INSERT INTO public.mobile_link_tokens(token, user_id) VALUES ($1, $2)', [
    sha256A,
    userA,
  ]);
  await asUser(userB, 'INSERT INTO public.mobile_link_tokens(token, user_id) VALUES ($1, $2)', [
    sha256B,
    userB,
  ]);

  // SELECT is revoked from authenticated altogether (token hashes are write-only for clients).
  await assert.rejects(asUser(userA, 'SELECT * FROM public.mobile_link_tokens'), /permission denied/);

  // INSERT for user B fails RLS.
  await assert.rejects(
    asUser(userA, 'INSERT INTO public.mobile_link_tokens(token, user_id) VALUES ($1, $2)', [
      'c'.repeat(64),
      userB,
    ]),
    /row-level security/,
  );

  // UPDATE is revoked from authenticated.
  await assert.rejects(
    asUser(userA, 'UPDATE public.mobile_link_tokens SET user_id = $1 WHERE token = $2', [
      userA,
      sha256B,
    ]),
    /permission denied/,
  );

  // Filtered DELETE is refused because SELECT is revoked (prevents probing
  // whether a specific token hash exists), and an unfiltered DELETE only
  // removes user A's own row while leaving user B's row intact.
  await assert.rejects(
    asUser(userA, 'DELETE FROM public.mobile_link_tokens WHERE token = $1', [sha256B]),
    /permission denied/,
  );
  await asUser(userA, 'DELETE FROM public.mobile_link_tokens');
  const remaining = (
    await db.query('SELECT user_id, token FROM public.mobile_link_tokens ORDER BY token')
  ).rows;
  assert.deepEqual(remaining, [{ user_id: userB, token: sha256B }]);

  // Anon has zero access.
  await assert.rejects(asAnon('SELECT * FROM public.mobile_link_tokens'), /permission denied/);
});

test('consent tables: cloud_authorizations isolates users and blocks all client writes; private consent tables deny all client access', async () => {
  // SELECT on public.cloud_authorizations: user A sees only user A's authorization.
  const rowsA = (await asUser(userA, 'SELECT user_id FROM public.cloud_authorizations')).rows;
  assert.deepEqual(rowsA, [{ user_id: userA }]);

  // INSERT / UPDATE / DELETE on public.cloud_authorizations are denied to clients for both own and other rows.
  await assert.rejects(
    asUser(
      userA,
      `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status)
       VALUES ($1, 'adult', 'US', '2026-11-12-v3', 'authorized')`,
      [userB],
    ),
    /permission denied/,
  );
  await assert.rejects(
    asUser(userA, "UPDATE public.cloud_authorizations SET status = 'revoked' WHERE user_id = $1", [
      userB,
    ]),
    /permission denied/,
  );
  await assert.rejects(
    asUser(userA, 'DELETE FROM public.cloud_authorizations WHERE user_id = $1', [userB]),
    /permission denied/,
  );
  await assert.rejects(asAnon('SELECT * FROM public.cloud_authorizations'), /permission denied/);

  // Seed one row in private.parental_consent_requests as service_role to ensure
  // client roles cannot select, insert, update, or delete any private consent table.
  await db.query(
    `INSERT INTO private.parental_consent_requests(
       claim_hash, parent_hash, age, country, notice_version, bound_user_id
     ) VALUES ($1, $2, 10, 'US', '2026-11-12-v3', $3)`,
    [sha256A, sha256B, userB],
  );

  const privateConsentTables = [
    'cloud_consent_settings',
    'parental_consent_requests',
    'consent_events',
    'consent_audit',
    'consent_rate_limits',
    'kws_deletion_queue',
  ];
  for (const table of privateConsentTables) {
    for (const run of [(q) => asUser(userA, q), (q) => asAnon(q)]) {
      await assert.rejects(run(`SELECT * FROM private.${table}`), /permission denied/);
      await assert.rejects(run(`DELETE FROM private.${table}`), /permission denied/);
    }
  }
  await assert.rejects(
    asUser(
      userA,
      "UPDATE private.parental_consent_requests SET status = 'authorized' WHERE bound_user_id = $1",
      [userB],
    ),
    /permission denied/,
  );
  await assert.rejects(
    asUser(
      userA,
      `INSERT INTO private.parental_consent_requests(claim_hash, parent_hash, age, country, notice_version)
       VALUES ($1, $2, 12, 'US', '2026-11-12-v3')`,
      ['d'.repeat(64), 'e'.repeat(64)],
    ),
    /permission denied/,
  );
});
