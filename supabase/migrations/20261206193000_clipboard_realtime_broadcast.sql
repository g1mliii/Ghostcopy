-- Switch clipboard realtime notifications to lightweight private Broadcast
-- messages (`clipboard:<user_id>`) so clients no longer require per-subscriber
-- Postgres Changes WAL decoding on `public.clipboard`.
--
-- Rollout safety: `public.clipboard` intentionally stays in the
-- `supabase_realtime` publication here so older shipped builds continue to
-- receive Postgres Changes until the mandatory KWS app update retires them.
-- Once pre-broadcast builds are retired, run:
--   ALTER PUBLICATION supabase_realtime DROP TABLE public.clipboard;
SET lock_timeout = '5s';

-- Broadcast only lightweight routing metadata (id, device_name,
-- target_device_type). Clipboard content never enters `realtime.messages`;
-- recipients fetch the row via PostgREST under full table RLS.
CREATE OR REPLACE FUNCTION public.broadcast_clipboard_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  topic text;
  row_user_id uuid;
  payload jsonb;
BEGIN
  row_user_id := COALESCE(NEW.user_id, OLD.user_id);
  IF row_user_id IS NULL THEN
    RETURN NULL;
  END IF;

  topic := 'clipboard:' || row_user_id::text;
  payload := jsonb_build_object(
    'operation', TG_OP,
    'table', TG_TABLE_NAME,
    'schema', TG_TABLE_SCHEMA,
    'record', CASE
      WHEN TG_OP = 'DELETE' THEN NULL
      ELSE jsonb_build_object(
        'id', NEW.id,
        'device_name', NEW.device_name,
        'target_device_type', NEW.target_device_type
      )
    END,
    'old_record', CASE
      WHEN TG_OP = 'INSERT' THEN NULL
      ELSE jsonb_build_object(
        'id', OLD.id,
        'device_name', OLD.device_name,
        'target_device_type', OLD.target_device_type
      )
    END
  );

  PERFORM realtime.send(payload, TG_OP, topic, true);
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.broadcast_clipboard_changes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.broadcast_clipboard_changes() TO service_role;
COMMENT ON FUNCTION public.broadcast_clipboard_changes() IS
'Broadcasts lightweight clipboard change signals (without content) to per-user private Realtime topics.';

DROP TRIGGER IF EXISTS clipboard_broadcast_changes ON public.clipboard;
CREATE TRIGGER clipboard_broadcast_changes
  AFTER INSERT OR UPDATE OR DELETE ON public.clipboard
  FOR EACH ROW
  EXECUTE FUNCTION public.broadcast_clipboard_changes();

-- Align broadcast topic authorization with table RLS so revoked or
-- unauthorized accounts cannot subscribe to clipboard change signals.
DO $$
BEGIN
  IF to_regclass('realtime.messages') IS NOT NULL THEN
    DROP POLICY IF EXISTS "authenticated can receive clipboard broadcasts"
      ON realtime.messages;
    CREATE POLICY "authenticated can receive clipboard broadcasts"
      ON realtime.messages
      FOR SELECT
      TO authenticated
      USING (
        extension = 'broadcast'::text
        AND split_part((SELECT realtime.topic()), ':', 1) = 'clipboard'::text
        AND split_part((SELECT realtime.topic()), ':', 2) = ((SELECT auth.uid()))::text
        AND (SELECT private.has_cloud_access())
      );
  END IF;
END $$;

RESET lock_timeout;
