-- These consent checks are used by RLS and the push-token RPCs.
-- Moving them preserves the function OIDs and the stored policy references.
SET lock_timeout = '5s';

ALTER FUNCTION public.has_cloud_access() SET SCHEMA private;
ALTER FUNCTION public.has_cloud_file_access() SET SCHEMA private;
ALTER FUNCTION public.requires_cloud_encryption() SET SCHEMA private;

CREATE OR REPLACE FUNCTION private.has_cloud_file_access() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT private.has_cloud_access() AND EXISTS (
    SELECT 1 FROM public.cloud_authorizations
    WHERE user_id = (SELECT auth.uid()) AND file_sync)
    OR ((SELECT auth.uid()) IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.cloud_authorizations WHERE user_id = (SELECT auth.uid()))
      AND NOT (SELECT enforce_all_accounts FROM private.cloud_consent_settings));
$$;

-- Released apps call these RPCs to transfer a token between accounts safely.
CREATE OR REPLACE FUNCTION public.claim_fcm_token(p_device_id uuid, p_token text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$ BEGIN
  IF NOT private.has_cloud_access() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Cloud authorization required';
  END IF;
  RETURN private.claim_fcm_token(p_device_id, p_token);
END $$;

CREATE OR REPLACE FUNCTION public.claim_wns_channel(p_device_id uuid, p_uri text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$ BEGIN
  IF NOT private.has_cloud_access() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Cloud authorization required';
  END IF;
  RETURN private.claim_wns_channel(p_device_id, p_uri);
END $$;

NOTIFY pgrst, 'reload schema';
RESET lock_timeout;
