-- Backend-only Postgres optimizations from the 2026-12-06 production audit.
-- All changes are backwards-compatible with every shipped client build.
SET lock_timeout = '5s';

-- 1. Skip empty consent maintenance dispatches.
--    dispatch_consent_cleanup() runs every 15 minutes and previously fired
--    net.http_post -> cloud-consent -> consent_service('cleanup') on every tick
--    even when every consent table was empty. Mirror dispatch_storage_cleanup()
--    by checking whether any of the six maintenance conditions has due work
--    before touching Vault or pg_net.
CREATE OR REPLACE FUNCTION public.dispatch_consent_cleanup() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  api_url text;
  service_key text;
  has_work boolean;
BEGIN
  SELECT (
    EXISTS (
      SELECT 1 FROM public.cloud_authorizations
      WHERE account_kind = 'parent_managed'
        AND (
          updated_at < now() - interval '90 days'
          OR (
            status = 'revoked'
            AND coalesce(revoked_at, updated_at) < now() - interval '30 days'
          )
        )
    )
    OR EXISTS (
      SELECT 1 FROM private.parental_consent_requests
      WHERE bound_user_id IS NULL AND expires_at <= now()
    )
    OR EXISTS (
      SELECT 1 FROM private.consent_rate_limits
      WHERE window_start < now() - interval '2 hours'
    )
    OR EXISTS (
      SELECT 1 FROM private.consent_events
      WHERE received_at < now() - interval '30 days'
    )
    OR EXISTS (
      SELECT 1 FROM private.consent_audit a
      WHERE a.recorded_at < now() - interval '30 days'
        AND NOT EXISTS (
          SELECT 1 FROM private.parental_consent_requests r
          WHERE r.id = a.request_id
        )
    )
    OR EXISTS (
      SELECT 1 FROM private.kws_deletion_queue
      WHERE next_attempt_at <= now()
        AND (lease_until IS NULL OR lease_until <= now())
    )
  ) INTO has_work;

  IF NOT has_work THEN
    RETURN;
  END IF;

  SELECT decrypted_secret INTO api_url
  FROM vault.decrypted_secrets
  WHERE name = 'supabase_api_url'
  LIMIT 1;
  SELECT decrypted_secret INTO service_key
  FROM vault.decrypted_secrets
  WHERE name = 'fcm_service_role_key'
  LIMIT 1;
  IF coalesce(api_url, '') = '' OR coalesce(service_key, '') = '' THEN
    RAISE EXCEPTION 'Consent cleanup requires existing API URL and service key in Vault';
  END IF;

  PERFORM net.http_post(
    url := api_url || '/functions/v1/cloud-consent',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || service_key,
      'apikey', service_key,
      'Content-Type', 'application/json'
    ),
    body := '{"action":"maintenance"}'::jsonb,
    timeout_milliseconds := 30000
  );
END;
$$;
REVOKE ALL ON FUNCTION public.dispatch_consent_cleanup() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dispatch_consent_cleanup() TO service_role;

-- 2. Reclaim 30-day-stale zero-clip anonymous accounts even when an
--    auto-registered device row exists, while still preserving any guest with
--    clips, recent device/session activity, a live link token, or a
--    parent-managed authorization (which follows its own 90-day / 30-day
--    revoked retention schedule). Also move the cron job from hourly to daily.
CREATE OR REPLACE FUNCTION public.cleanup_abandoned_anonymous_users() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  DELETE FROM auth.users WHERE id IN (
    SELECT u.id FROM auth.users u
    WHERE u.is_anonymous
      AND COALESCE(u.last_sign_in_at, u.created_at) < now() - interval '30 days'
      AND NOT EXISTS (
        SELECT 1 FROM public.clipboard c WHERE c.user_id = u.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.devices d
        WHERE d.user_id = u.id
          AND GREATEST(d.last_active, d.created_at) > now() - interval '30 days'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.mobile_link_tokens t
        WHERE t.user_id = u.id AND t.expires_at > now()
      )
      AND NOT EXISTS (
        SELECT 1 FROM auth.sessions s
        WHERE s.user_id = u.id
          AND COALESCE(s.updated_at, s.created_at) > now() - interval '30 days'
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.cloud_authorizations ca
        WHERE ca.user_id = u.id AND ca.account_kind = 'parent_managed'
      )
    ORDER BY u.id LIMIT 1000 FOR UPDATE OF u SKIP LOCKED
  );
END;
$$;
REVOKE ALL ON FUNCTION public.cleanup_abandoned_anonymous_users() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_abandoned_anonymous_users() TO service_role;
COMMENT ON FUNCTION public.cleanup_abandoned_anonymous_users() IS
'Reclaim anonymous accounts inactive for 30 days that own zero clips and have no active device/session/link token. Parent-managed accounts follow their own retention rules.';

SELECT cron.unschedule(jobid) FROM cron.job
  WHERE jobname = 'cleanup-empty-anonymous-accounts';
SELECT cron.schedule('cleanup-empty-anonymous-accounts', '17 4 * * *',
  'SELECT public.cleanup_abandoned_anonymous_users()');

-- 3. Replace (user_id, created_at DESC) on clipboard with
--    (user_id, created_at DESC, id DESC) so the tray health-check poll
--    (`SELECT id ... ORDER BY created_at DESC, id DESC LIMIT 1`), history
--    pagination, and clip retention all get an exact sort-order index-only
--    scan. Build the replacement before dropping the narrower index.
CREATE INDEX IF NOT EXISTS idx_clipboard_user_id_created_at_id
  ON public.clipboard (user_id, created_at DESC, id DESC);
DROP INDEX IF EXISTS public.idx_clipboard_user_id_created_at;

-- 4. Drop redundant indexes on devices:
--    - unique_user_token (user_id, fcm_token) is strictly weaker than
--      devices_fcm_token_global_unique (fcm_token) WHERE fcm_token IS NOT NULL.
--    - idx_devices_user_device_type (user_id, device_type) is a leading prefix
--      of devices_user_type_name_unique (user_id, device_type, device_name).
ALTER TABLE public.devices DROP CONSTRAINT IF EXISTS unique_user_token;
DROP INDEX IF EXISTS public.idx_devices_user_device_type;

-- 5. Skip empty accounts in clip retention via a loose index scan over
--    public.clipboard (leading user_id column of
--    idx_clipboard_user_id_created_at_id). Preserves the exact bounded budget
--    (at most 1000 users and 5000 deletions per run) and mid-user cursor resume.
CREATE OR REPLACE FUNCTION public.cleanup_old_clipboard_items_deep()
RETURNS TABLE(deleted_count bigint, processed_users bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  cursor_id uuid;
  candidate uuid;
  batch_count integer;
  visited integer := 0;
BEGIN
  SELECT last_user_id INTO cursor_id FROM public.clipboard_cleanup_cursor
    WHERE singleton FOR UPDATE;
  deleted_count := 0;
  processed_users := 0;

  LOOP
    EXIT WHEN visited >= 1000 OR deleted_count >= 5000;
    SELECT c.user_id INTO candidate
    FROM public.clipboard c
    WHERE c.user_id > COALESCE(cursor_id, '00000000-0000-0000-0000-000000000000'::uuid)
    ORDER BY c.user_id
    LIMIT 1;
    EXIT WHEN NOT FOUND;

    visited := visited + 1;
    DELETE FROM public.clipboard WHERE id IN (
      SELECT id FROM public.clipboard WHERE user_id = candidate
      ORDER BY created_at DESC, id DESC
      LIMIT (5000 - deleted_count) OFFSET 20
    );
    GET DIAGNOSTICS batch_count = ROW_COUNT;
    deleted_count := deleted_count + batch_count;
    processed_users := processed_users + 1;
    -- Resume this user next time if the deletion budget was exhausted.
    EXIT WHEN deleted_count >= 5000;
    cursor_id := candidate;
  END LOOP;

  IF visited < 1000 AND deleted_count < 5000 THEN cursor_id := NULL; END IF;
  UPDATE public.clipboard_cleanup_cursor SET last_user_id = cursor_id WHERE singleton;
  RETURN NEXT;
END;
$$;
REVOKE ALL ON FUNCTION public.cleanup_old_clipboard_items_deep() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cleanup_old_clipboard_items_deep() TO service_role;
COMMENT ON FUNCTION public.cleanup_old_clipboard_items_deep() IS
'One bounded transaction: visit at most 1000 clip-owning users via loose index scan and delete at most 5000 rows, retaining the newest 20 per user. Resume via a persistent user cursor.';

-- 6. Streamline private consent RLS helpers so each check performs a single
--    primary-key lookup on public.cloud_authorizations instead of up to four
--    separate queries (and eliminates the nested has_cloud_access() call inside
--    has_cloud_file_access()). Function OIDs and schema permissions stay intact.
CREATE OR REPLACE FUNCTION private.has_cloud_access() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT COALESCE((
    SELECT CASE
      WHEN ca.user_id IS NULL THEN NOT s.enforce_all_accounts
      ELSE ca.status = 'authorized'
        AND ca.cloud_sync
        AND ca.notice_version = private.notice_version()
        AND (ca.account_kind = 'adult' OR ca.valid_until > statement_timestamp())
    END
    FROM private.cloud_consent_settings s
    LEFT JOIN public.cloud_authorizations ca
      ON ca.user_id = (SELECT auth.uid())
    WHERE (SELECT auth.uid()) IS NOT NULL
    LIMIT 1
  ), false);
$$;

CREATE OR REPLACE FUNCTION private.has_cloud_file_access() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT COALESCE((
    SELECT CASE
      WHEN ca.user_id IS NULL THEN NOT s.enforce_all_accounts
      ELSE ca.status = 'authorized'
        AND ca.cloud_sync
        AND ca.file_sync
        AND ca.notice_version = private.notice_version()
        AND (ca.account_kind = 'adult' OR ca.valid_until > statement_timestamp())
    END
    FROM private.cloud_consent_settings s
    LEFT JOIN public.cloud_authorizations ca
      ON ca.user_id = (SELECT auth.uid())
    WHERE (SELECT auth.uid()) IS NOT NULL
    LIMIT 1
  ), false);
$$;

RESET lock_timeout;
