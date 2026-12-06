import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { after, before, beforeEach, test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const db = new PGlite();
const userA = '00000000-0000-0000-0000-000000000001';
const userB = '00000000-0000-0000-0000-000000000002';

async function loadMigration(name) {
  return readFile(
    new URL(`../../supabase/migrations/${name}`, import.meta.url),
    'utf8',
  );
}

async function asUser(query, params = [], id = userA, topic = `clipboard:${id}`) {
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, false)", [id]);
  await db.query("SELECT set_config('realtime.topic', $1, false)", [topic]);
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
    CREATE SCHEMA auth; CREATE SCHEMA vault; CREATE SCHEMA net; CREATE SCHEMA cron; CREATE SCHEMA realtime;

    CREATE TABLE auth.users(id uuid PRIMARY KEY, is_anonymous boolean DEFAULT true, email text, phone text, encrypted_password text);
    CREATE TABLE auth.identities(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid REFERENCES auth.users ON DELETE CASCADE, provider text, identity_data jsonb);
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
    $$;
    GRANT USAGE ON SCHEMA auth TO authenticated, anon, service_role;

    CREATE TABLE realtime.messages(
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      topic text NOT NULL,
      extension text NOT NULL,
      event text NOT NULL,
      payload jsonb NOT NULL,
      private boolean NOT NULL DEFAULT true
    );
    ALTER TABLE realtime.messages ENABLE ROW LEVEL SECURITY;
    GRANT USAGE ON SCHEMA realtime TO authenticated, service_role;
    GRANT SELECT ON realtime.messages TO authenticated;
    CREATE FUNCTION realtime.topic() RETURNS text LANGUAGE sql STABLE AS $$
      SELECT current_setting('realtime.topic', true);
    $$;
    GRANT EXECUTE ON FUNCTION realtime.topic() TO authenticated, service_role;
    CREATE FUNCTION realtime.send(payload jsonb, event text, topic text, private boolean DEFAULT true)
    RETURNS void LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO realtime.messages(topic, extension, event, payload, private)
      VALUES (topic, 'broadcast', event, payload, private);
    END;
    $$;

    CREATE TABLE public.clipboard(
      id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      user_id uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
      content text,
      device_name text,
      target_device_type text[],
      is_encrypted boolean NOT NULL DEFAULT false,
      storage_path text
    );
    CREATE TABLE public.devices(id uuid DEFAULT gen_random_uuid() PRIMARY KEY, user_id uuid REFERENCES auth.users ON DELETE CASCADE, fcm_token text, wns_channel_uri text);
    CREATE TABLE public.mobile_link_tokens(token text PRIMARY KEY, user_id uuid REFERENCES auth.users ON DELETE CASCADE);
    CREATE FUNCTION public.claim_fcm_token(uuid, text) RETURNS boolean LANGUAGE sql AS $$ SELECT true; $$;
    CREATE FUNCTION public.claim_wns_channel(uuid, text) RETURNS boolean LANGUAGE sql AS $$ SELECT true; $$;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO authenticated;
    GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated, service_role;
    GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
  `);

  for (const name of [
    '20261112220000_cloud_consent_authorization.sql',
    '20261129190000_keep_consent_policy_helpers_private.sql',
    '20261206193000_clipboard_realtime_broadcast.sql',
  ]) {
    await db.exec(await loadMigration(name));
  }
});

after(() => db.close());

beforeEach(async () => {
  await db.exec(`
    RESET ROLE;
    SELECT set_config('request.jwt.claim.sub', '', false);
    SELECT set_config('realtime.topic', '', false);
    TRUNCATE auth.users, realtime.messages CASCADE;
    UPDATE private.cloud_consent_settings SET enforce_all_accounts = true, child_consent_enabled = false;
    INSERT INTO auth.users(id) VALUES ('${userA}'), ('${userB}');
  `);
});

test('broadcast trigger emits private metadata-only signals on INSERT, UPDATE, and DELETE without content', async () => {
  const inserted = (
    await db.query(
      `INSERT INTO public.clipboard(user_id, content, device_name, target_device_type, storage_path)
       VALUES ($1::uuid, 'super secret text', 'Work Laptop', ARRAY['ios'], $1::text || '/secret.png')
       RETURNING id`,
      [userA],
    )
  ).rows[0];

  await db.query(
    `UPDATE public.clipboard SET device_name = 'Renamed Laptop' WHERE id = $1`,
    [inserted.id],
  );
  await db.query(`DELETE FROM public.clipboard WHERE id = $1`, [inserted.id]);

  const rows = (
    await db.query(
      'SELECT topic, extension, event, payload, private FROM realtime.messages ORDER BY ctid',
    )
  ).rows;
  assert.equal(rows.length, 3);

  for (const row of rows) {
    assert.equal(row.topic, `clipboard:${userA}`);
    assert.equal(row.extension, 'broadcast');
    assert.equal(row.private, true);
    const serialized = JSON.stringify(row.payload);
    assert.equal(serialized.includes('super secret text'), false);
    assert.equal(serialized.includes('secret.png'), false);
  }

  assert.equal(rows[0].event, 'INSERT');
  assert.deepEqual(rows[0].payload.record, {
    id: Number(inserted.id),
    device_name: 'Work Laptop',
    target_device_type: ['ios'],
  });
  assert.equal(rows[0].payload.old_record, null);

  assert.equal(rows[1].event, 'UPDATE');
  assert.equal(rows[1].payload.record.device_name, 'Renamed Laptop');
  assert.equal(rows[1].payload.old_record.device_name, 'Work Laptop');

  assert.equal(rows[2].event, 'DELETE');
  assert.equal(rows[2].payload.record, null);
  assert.equal(rows[2].payload.old_record.id, Number(inserted.id));
});

test('realtime.messages RLS restricts clipboard broadcasts to the owner with valid cloud access', async () => {
  await db.query(
    `INSERT INTO public.clipboard(user_id, content, device_name)
     VALUES ($1, 'hello', 'PC')`,
    [userA],
  );

  // Unclassified user when enforce_all_accounts = true -> blocked
  assert.equal(
    (await asUser('SELECT * FROM realtime.messages', [], userA)).rows.length,
    0,
  );

  // Authorized adult -> can read own topic, cannot read another user's topic
  await db.query(
    `INSERT INTO public.cloud_authorizations(user_id, account_kind, country, notice_version, status, cloud_sync, file_sync)
     VALUES ($1, 'adult', 'US', '2026-11-12-v3', 'authorized', true, true),
            ($2, 'adult', 'US', '2026-11-12-v3', 'authorized', true, true)`,
    [userA, userB],
  );
  assert.equal(
    (await asUser('SELECT * FROM realtime.messages', [], userA, `clipboard:${userA}`)).rows.length,
    1,
  );
  assert.equal(
    (await asUser('SELECT * FROM realtime.messages', [], userB, `clipboard:${userA}`)).rows.length,
    0,
  );

  // Revoked user -> blocked immediately
  await db.query(
    `UPDATE public.cloud_authorizations SET status = 'revoked', cloud_sync = false WHERE user_id = $1`,
    [userA],
  );
  assert.equal(
    (await asUser('SELECT * FROM realtime.messages', [], userA, `clipboard:${userA}`)).rows.length,
    0,
  );
});
