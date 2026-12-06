import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { after, before, beforeEach, test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const db = new PGlite();
const uid = (n) => `00000000-0000-0000-0000-${String(n).padStart(12, '0')}`;

async function loadMigration(name) {
  return readFile(
    new URL(`../../supabase/migrations/${name}`, import.meta.url),
    'utf8',
  );
}

async function asUser(query, params = [], id = uid(1)) {
  await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [id]);
  await db.exec('SET ROLE authenticated');
  try {
    return await db.query(query, params);
  } finally {
    await db.exec('RESET ROLE');
  }
}

before(async () => {
  await db.exec(`
    CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
    CREATE SCHEMA auth; CREATE SCHEMA cron; CREATE SCHEMA vault; CREATE SCHEMA net;

    CREATE TABLE auth.users(
      id uuid PRIMARY KEY,
      is_anonymous boolean DEFAULT true,
      email text,
      phone text,
      encrypted_password text,
      created_at timestamptz DEFAULT now(),
      last_sign_in_at timestamptz
    );
    CREATE TABLE auth.identities(
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id uuid REFERENCES auth.users ON DELETE CASCADE,
      provider text,
      identity_data jsonb
    );
    CREATE TABLE auth.sessions(
      id bigint GENERATED ALWAYS AS IDENTITY,
      user_id uuid REFERENCES auth.users ON DELETE CASCADE,
      created_at timestamptz DEFAULT now(),
      updated_at timestamptz DEFAULT now()
    );
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
    $$;
    GRANT USAGE ON SCHEMA auth TO authenticated, anon, service_role;

    CREATE TABLE public.clipboard(
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
      content text,
      is_encrypted boolean NOT NULL DEFAULT false,
      storage_path text,
      created_at timestamptz NOT NULL DEFAULT now()
    );
    CREATE INDEX idx_clipboard_user_id_created_at
      ON public.clipboard(user_id, created_at DESC);

    CREATE TABLE public.devices(
      id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
      device_type text NOT NULL DEFAULT 'windows',
      device_name text NOT NULL DEFAULT 'PC',
      fcm_token text,
      wns_channel_uri text,
      created_at timestamptz NOT NULL DEFAULT now(),
      last_active timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT devices_user_type_name_unique UNIQUE (user_id, device_type, device_name),
      CONSTRAINT unique_user_token UNIQUE (user_id, fcm_token)
    );
    CREATE UNIQUE INDEX devices_fcm_token_global_unique
      ON public.devices(fcm_token) WHERE fcm_token IS NOT NULL;
    CREATE INDEX idx_devices_user_device_type
      ON public.devices(user_id, device_type);

    CREATE TABLE public.mobile_link_tokens(
      token text PRIMARY KEY,
      user_id uuid REFERENCES auth.users ON DELETE CASCADE,
      expires_at timestamptz
    );
    CREATE TABLE public.user_rate_limit(
      user_id uuid PRIMARY KEY REFERENCES auth.users ON DELETE CASCADE,
      insert_count integer NOT NULL,
      window_start timestamptz NOT NULL,
      updated_at timestamptz
    );

    CREATE FUNCTION public.claim_fcm_token(uuid, text) RETURNS boolean LANGUAGE sql AS $$ SELECT true; $$;
    CREATE FUNCTION public.claim_wns_channel(uuid, text) RETURNS boolean LANGUAGE sql AS $$ SELECT true; $$;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO authenticated;
    GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated, service_role;
    GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;

    DO $$ DECLARE item text; BEGIN
      FOREACH item IN ARRAY ARRAY['clipboard', 'devices', 'mobile_link_tokens'] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', item);
        EXECUTE format(
          'CREATE POLICY own_rows ON public.%I TO authenticated USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid())',
          item
        );
      END LOOP;
    END $$;

    CREATE TABLE cron.job(
      jobid bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      jobname text UNIQUE,
      schedule text,
      command text
    );
    CREATE FUNCTION cron.schedule(n text, s text, c text) RETURNS bigint LANGUAGE sql AS $$
      INSERT INTO cron.job(jobname, schedule, command) VALUES (n, s, c)
      ON CONFLICT (jobname) DO UPDATE SET schedule = s, command = c RETURNING jobid;
    $$;
    CREATE FUNCTION cron.unschedule(i bigint) RETURNS boolean LANGUAGE sql AS $$
      DELETE FROM cron.job WHERE jobid = i RETURNING true;
    $$;
    INSERT INTO cron.job(jobname) VALUES ('cleanup-old-clips-daily');

    CREATE TABLE vault.decrypted_secrets(name text, decrypted_secret text);
    CREATE TABLE net.requests(url text, body jsonb);
    CREATE FUNCTION net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds integer)
    RETURNS bigint LANGUAGE plpgsql AS $$ BEGIN
      INSERT INTO net.requests VALUES (url, body);
      RETURN 1;
    END; $$;
  `);

  for (const name of [
    '20260915000000_bound_cleanup_and_rate_limits.sql',
    '20260915170000_deny_all_policies_on_service_tables.sql',
    '20261112220000_cloud_consent_authorization.sql',
    '20261112221000_consent_service_operations.sql',
    '20261112222000_parent_account_and_cleanup.sql',
    '20261129190000_keep_consent_policy_helpers_private.sql',
    '20261206190000_optimize_background_jobs_and_indexes.sql',
  ]) {
    await db.exec(await loadMigration(name));
  }
});

after(() => db.close());

beforeEach(async () => {
  await db.exec(`
    RESET ROLE;
    SELECT set_config('request.jwt.claim.sub', '', false);
    TRUNCATE auth.users CASCADE;
    TRUNCATE private.parental_consent_requests, private.consent_events,
      private.consent_rate_limits, private.consent_audit,
      private.kws_deletion_queue, net.requests, vault.decrypted_secrets CASCADE;
    UPDATE public.clipboard_cleanup_cursor SET last_user_id = NULL;
    UPDATE private.cloud_consent_settings SET enforce_all_accounts = true, child_consent_enabled = false;
    INSERT INTO vault.decrypted_secrets VALUES
      ('supabase_api_url', 'https://example.supabase.co'),
      ('fcm_service_role_key', 'test-secret-key');
  `);
});

test('dispatch_consent_cleanup skips HTTP when idle and fires for each due queue condition', async () => {
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 0);

  // 1. Expired unbound parental consent request
  await db.query(
    `INSERT INTO private.parental_consent_requests(claim_hash, parent_hash, age, country, notice_version, expires_at)
     VALUES ($1, $2, 10, 'US', '2026-11-12-v3', now() - interval '1 minute')`,
    ['a'.repeat(64), 'b'.repeat(64)],
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);
  assert.equal(
    (await db.query('SELECT body FROM net.requests LIMIT 1')).rows[0].body.action,
    'maintenance',
  );
  await db.exec('TRUNCATE private.parental_consent_requests, net.requests CASCADE');

  // 2. Due KWS deletion queue item (and ignored while leased)
  await db.query(
    `INSERT INTO private.kws_deletion_queue(subject_id, next_attempt_at, lease_until)
     VALUES ($1, now() - interval '1 minute', now() + interval '4 minutes')`,
    [uid(99)],
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 0);
  await db.exec('UPDATE private.kws_deletion_queue SET lease_until = NULL');
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);
  await db.exec('TRUNCATE private.kws_deletion_queue, net.requests');

  // 3. Stale consent rate limit
  await db.exec(
    `INSERT INTO private.consent_rate_limits(bucket, window_start, request_count)
     VALUES ('global', now() - interval '3 hours', 1)`,
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);
  await db.exec('TRUNCATE private.consent_rate_limits, net.requests');

  // 4. Stale consent event
  await db.query(
    `INSERT INTO private.consent_events(event_hash, event_name, event_at, received_at)
     VALUES ($1, 'grant', now() - interval '31 days', now() - interval '31 days')`,
    ['c'.repeat(64)],
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);
  await db.exec('TRUNCATE private.consent_events, net.requests');

  // 5. Orphaned stale consent audit row
  await db.exec(
    `INSERT INTO private.consent_audit(request_id, action, notice_version, recorded_at)
     VALUES (gen_random_uuid(), 'revoked', '2026-11-12-v3', now() - interval '31 days')`,
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);
  await db.exec('TRUNCATE private.consent_audit, net.requests');

  // 6. Revoked parent-managed account past 30-day retention
  await db.query('INSERT INTO auth.users(id) VALUES ($1)', [uid(1)]);
  await db.query(
    `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status, cloud_sync, file_sync, valid_until, revoked_at)
     VALUES ($1, 'parent_managed', 'US', '2026-11-12-v3', 'revoked', false, false, now(), now() - interval '31 days')`,
    [uid(1)],
  );
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 1);

  // Missing Vault secrets fail loudly when work is due, but not when idle.
  await db.exec('TRUNCATE vault.decrypted_secrets, net.requests');
  await assert.rejects(
    db.exec('SELECT public.dispatch_consent_cleanup()'),
    /Vault/,
  );
  await db.exec('TRUNCATE auth.users CASCADE');
  await db.exec('SELECT public.dispatch_consent_cleanup()');
  assert.equal((await db.query('SELECT * FROM net.requests')).rows.length, 0);
});

test('cleanup_abandoned_anonymous_users reclaims stale device-only guests while protecting active, data-bearing, and parent-managed users', async () => {
  // uid(1): stale 45d anon with stale 45d device and 0 clips -> MUST BE DELETED
  // uid(2): stale 45d anon with active 5d device and 0 clips -> PRESERVED
  // uid(3): stale 45d anon with stale device and 1 clip -> PRESERVED
  // uid(4): stale 45d anon with active 5d session -> PRESERVED
  // uid(5): stale 45d anon with live link token -> PRESERVED
  // uid(6): stale 45d parent_managed anon with 0 clips -> PRESERVED
  // uid(7): stale 45d permanent user with 0 clips -> PRESERVED
  for (let i = 1; i <= 7; i++) {
    await db.query(
      `INSERT INTO auth.users(id, is_anonymous, created_at, last_sign_in_at)
       VALUES ($1, $2, now() - interval '45 days', now() - interval '45 days')`,
      [uid(i), i !== 7],
    );
  }
  await db.query(
    `INSERT INTO public.devices(user_id, device_name, created_at, last_active)
     VALUES ($1, 'Old PC', now() - interval '45 days', now() - interval '45 days'),
            ($2, 'Active PC', now() - interval '45 days', now() - interval '5 days'),
            ($3, 'Clip PC', now() - interval '45 days', now() - interval '45 days')`,
    [uid(1), uid(2), uid(3)],
  );
  await db.query('INSERT INTO public.clipboard(user_id, content) VALUES ($1, $2)', [
    uid(3),
    'keep me',
  ]);
  await db.query(
    `INSERT INTO auth.sessions(user_id, created_at, updated_at)
     VALUES ($1, now() - interval '45 days', now() - interval '5 days')`,
    [uid(4)],
  );
  await db.query(
    `INSERT INTO public.mobile_link_tokens(token, user_id, expires_at)
     VALUES ('live-tok', $1, now() + interval '5 minutes')`,
    [uid(5)],
  );
  await db.query(
    `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status, cloud_sync, file_sync, valid_until)
     VALUES ($1, 'parent_managed', 'CA', '2026-11-12-v3', 'authorized', true, false, now() + interval '15 minutes')`,
    [uid(6)],
  );

  await db.exec('SELECT public.cleanup_abandoned_anonymous_users()');

  const remaining = (
    await db.query('SELECT id FROM auth.users ORDER BY id')
  ).rows.map((r) => r.id);
  assert.deepEqual(remaining, [uid(2), uid(3), uid(4), uid(5), uid(6), uid(7)]);

  const schedule = (
    await db.query(
      "SELECT schedule FROM cron.job WHERE jobname = 'cleanup-empty-anonymous-accounts'",
    )
  ).rows[0].schedule;
  assert.equal(schedule, '17 4 * * *');
});

test('cleanup_old_clipboard_items_deep skips empty users and retains newest 20 across bounded runs', async () => {
  // Insert 50 empty users plus 2 clip-owning users.
  await db.query(
    `INSERT INTO auth.users(id)
     SELECT ('00000000-0000-0000-0000-' || lpad(i::text, 12, '0'))::uuid
     FROM generate_series(1, 52) i`,
  );
  await db.query(
    `INSERT INTO public.clipboard(user_id, content)
     SELECT $1::uuid, 'clip-' || i FROM generate_series(1, 5030) i`,
    [uid(10)],
  );
  await db.query(
    `INSERT INTO public.clipboard(user_id, content)
     SELECT $1::uuid, 'clip-' || i FROM generate_series(1, 25) i`,
    [uid(45)],
  );

  const first = (
    await db.query('SELECT * FROM public.cleanup_old_clipboard_items_deep()')
  ).rows[0];
  assert.equal(Number(first.deleted_count), 5000);
  assert.equal(Number(first.processed_users), 1);

  const second = (
    await db.query('SELECT * FROM public.cleanup_old_clipboard_items_deep()')
  ).rows[0];
  assert.equal(Number(second.deleted_count), 15);
  // Only the 2 clip-owning users were visited, not the 50 empty accounts.
  assert.equal(Number(second.processed_users), 2);

  const counts = (
    await db.query(
      'SELECT user_id, count(*)::int AS cnt FROM public.clipboard GROUP BY user_id ORDER BY user_id',
    )
  ).rows;
  assert.deepEqual(counts, [
    { user_id: uid(10), cnt: 20 },
    { user_id: uid(45), cnt: 20 },
  ]);
  assert.equal(
    (await db.query('SELECT last_user_id FROM public.clipboard_cleanup_cursor'))
      .rows[0].last_user_id,
    null,
  );
});

test('indexes are updated and redundant device constraints/indexes are dropped', async () => {
  const clipIdx = (
    await db.query(
      `SELECT indexname, indexdef FROM pg_indexes
       WHERE schemaname = 'public' AND tablename = 'clipboard'`,
    )
  ).rows;
  assert.ok(
    clipIdx.some((r) => r.indexname === 'idx_clipboard_user_id_created_at_id'),
  );
  assert.equal(
    clipIdx.some((r) => r.indexname === 'idx_clipboard_user_id_created_at'),
    false,
  );

  const devIdx = (
    await db.query(
      `SELECT indexname FROM pg_indexes
       WHERE schemaname = 'public' AND tablename = 'devices'`,
    )
  ).rows.map((r) => r.indexname);
  assert.equal(devIdx.includes('unique_user_token'), false);
  assert.equal(devIdx.includes('idx_devices_user_device_type'), false);
  assert.ok(devIdx.includes('devices_fcm_token_global_unique'));
  assert.ok(devIdx.includes('devices_user_type_name_unique'));
});

test('streamlined consent RLS helpers preserve exact adult, staging, and parent-managed enforcement', async () => {
  await db.query('INSERT INTO auth.users(id) VALUES ($1), ($2)', [
    uid(1),
    uid(2),
  ]);

  // Enforced mode, unclassified user -> denied
  await assert.rejects(
    asUser("INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'blocked')", [uid(1)]),
    /row-level security/,
  );

  // Staging mode (enforce_all_accounts = false), unclassified user -> allowed text & files
  await db.exec('UPDATE private.cloud_consent_settings SET enforce_all_accounts = false');
  await asUser(
    "INSERT INTO public.clipboard(user_id, content, storage_path) VALUES ($1, 'legacy', 'file')",
    [uid(1)],
  );
  assert.equal((await asUser('SELECT * FROM public.clipboard')).rows.length, 1);

  // Classified parent-managed child with expired lease -> STILL denied in staging mode
  await db.query(
    `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status, cloud_sync, file_sync, valid_until)
     VALUES ($1, 'parent_managed', 'CA', '2026-11-12-v3', 'authorized', true, false, now() - interval '1 minute')`,
    [uid(2)],
  );
  await assert.rejects(
    asUser(
      "INSERT INTO public.clipboard(user_id, content, is_encrypted) VALUES ($1, 'cipher', true)",
      [uid(2)],
      uid(2),
    ),
    /row-level security/,
  );

  // Valid parent-managed lease without file_sync -> allows encrypted text, blocks plaintext & files
  await db.query(
    `UPDATE public.cloud_authorizations SET valid_until = now() + interval '15 minutes' WHERE user_id = $1`,
    [uid(2)],
  );
  await assert.rejects(
    asUser(
      "INSERT INTO public.clipboard(user_id, content, is_encrypted) VALUES ($1, 'plain', false)",
      [uid(2)],
      uid(2),
    ),
    /row-level security/,
  );
  await asUser(
    "INSERT INTO public.clipboard(user_id, content, is_encrypted) VALUES ($1, 'cipher', true)",
    [uid(2)],
    uid(2),
  );
  await assert.rejects(
    asUser(
      "INSERT INTO public.clipboard(user_id, content, is_encrypted, storage_path) VALUES ($1, 'cipher', true, 'f')",
      [uid(2)],
      uid(2),
    ),
    /row-level security/,
  );

  // Enabling file_sync allows encrypted file row
  await db.query(
    `UPDATE public.cloud_authorizations SET file_sync = true WHERE user_id = $1`,
    [uid(2)],
  );
  await asUser(
    "INSERT INTO public.clipboard(user_id, content, is_encrypted, storage_path) VALUES ($1, 'cipher', true, 'f')",
    [uid(2)],
    uid(2),
  );

  // Adult account with NULL valid_until works for both plaintext and files,
  // and outdated notice_version is rejected.
  await db.exec('UPDATE private.cloud_consent_settings SET enforce_all_accounts = true');
  await db.query(
    `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status, cloud_sync, file_sync, valid_until)
     VALUES ($1, 'adult', 'US', '2026-11-12-v3', 'authorized', true, true, NULL)`,
    [uid(1)],
  );
  await asUser(
    "INSERT INTO public.clipboard(user_id, content, storage_path) VALUES ($1, 'adult', 'f2')",
    [uid(1)],
    uid(1),
  );
  await db.query(
    `UPDATE public.cloud_authorizations SET notice_version = 'old-v1' WHERE user_id = $1`,
    [uid(1)],
  );
  await assert.rejects(
    asUser(
      "INSERT INTO public.clipboard(user_id, content) VALUES ($1, 'stale notice')",
      [uid(1)],
      uid(1),
    ),
    /row-level security/,
  );

  // Missing JWT sub fails closed even in staging mode.
  await db.exec('UPDATE private.cloud_consent_settings SET enforce_all_accounts = false');
  await db.query("SELECT set_config('request.jwt.claim.sub', '', false)");
  assert.equal(
    (await db.query('SELECT private.has_cloud_access() AS ok')).rows[0].ok,
    false,
  );
  assert.equal(
    (await db.query('SELECT private.has_cloud_file_access() AS ok')).rows[0].ok,
    false,
  );

  // Private schema remains inaccessible to authenticated role
  await assert.rejects(
    asUser('SELECT private.has_cloud_access()'),
    /permission denied for schema private/,
  );
});
