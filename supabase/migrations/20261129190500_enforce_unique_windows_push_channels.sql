-- A Windows channel addresses one installation even across accounts.
SET lock_timeout = '5s';

CREATE UNIQUE INDEX devices_wns_channel_global_unique
  ON public.devices (wns_channel_uri)
  WHERE wns_channel_uri IS NOT NULL;

CREATE OR REPLACE FUNCTION private.claim_wns_channel(p_device_id uuid, p_uri text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Not signed in';
  END IF;
  IF p_uri IS NULL
     OR length(p_uri) > 2048
     OR p_uri !~ '^https://[a-z0-9.-]+\.notify\.windows\.com/' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Not a WNS channel URI';
  END IF;

  -- Serialize claims for the same URI before locking any device row. The
  -- unique index also protects writes that go directly to the devices table.
  PERFORM pg_advisory_xact_lock(hashtextextended('ghostcopy:wns:' || p_uri, 0));
  PERFORM 1 FROM public.devices
  WHERE id = p_device_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  UPDATE public.devices SET wns_channel_uri = NULL
  WHERE wns_channel_uri = p_uri AND id <> p_device_id;
  UPDATE public.devices SET wns_channel_uri = p_uri, last_active = now()
  WHERE id = p_device_id;
  RETURN true;
END;
$$;

RESET lock_timeout;
