-- ============================================================================
-- Provision the per-tenant agent tables automatically, and normalise the
-- number they are named after.
--
-- The n8n agent workflows keep their per-tenant state in two tables named
-- after the tenant's WhatsApp number: `crm_<number>` (one row per lead, with
-- the agent_on_off flag the operator toggles) and `n8n_<number>` (the Postgres
-- Chat Memory table). Nothing in this database ever created them. The 57 that
-- exist were created once, in bulk, by
-- 20260814213355_seed_per_tenant_crm_tables_before_n8n_cutover, which walks
-- the profiles that existed on that day. Every account that connected a number
-- afterwards had no table until someone made one by hand, and on 2026-12-09
-- five accounts with credits and leads were in exactly that state -- two of
-- them since September, with 18 and 30 leads each.
--
-- A missing table is not inert. The workflows carry an "If Error - Create
-- Table" fallback that creates it EMPTY, and a lead with no row in `crm_` has
-- no agent_on_off value, which the workflows read as *on*: the agent resumes
-- messaging leads the operator switched off. That is the failure the August
-- migration was written to avoid, and it has been reachable ever since for
-- anyone who signed up later.
--
-- Two things are fixed here, and they have to be fixed together:
--
-- 1. The number is stored exactly as typed. The input in Settings is a free
--    text field whose placeholder is "+55 11 99999-9999", and
--    `useWhatsApp.connect` passes the raw string through to the column. Two
--    numbers in production arrived that way: one with no country code and a
--    space in it, one with a leading tab and a plus sign. (The numbers
--    themselves are customer data and are not written down here.) Neither can
--    ever be part of an identifier, so
--    provisioning alone would still leave them broken. Normalising is
--    therefore a precondition, not a cosmetic extra.
--
-- 2. Provisioning runs from a trigger rather than an RPC the client calls.
--    The client updates `profiles` directly (`useWhatsApp.connect`), so an RPC
--    would need a second call that the client could skip, forget, or fail
--    halfway -- which is the shape of the bug being fixed. A trigger cannot be
--    skipped by any writer, the app and n8n included.
--
-- The provisioning step deliberately does NOT abort the profile write when it
-- fails. Blocking a user from connecting WhatsApp because a CREATE TABLE went
-- wrong trades a silent problem for a loud one that is strictly worse for the
-- user. Instead the failure is recorded in `operational_events` and the
-- account shows up in `public.ops_missing_tenant_tables`, so it is visible
-- without being fatal.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Normalisation
-- ---------------------------------------------------------------------------
-- Brazil-only by design (see README): every usable number in production is
-- 55 + DDD(2) + 8 or 9 digits, so 12 or 13 digits in total. 61 of the 62
-- well-formed rows already start with 55; the rule below reproduces that shape
-- and rejects anything it cannot turn into it, rather than guessing.
--
-- Returns NULL for input it cannot normalise. NULL is also the answer for
-- NULL/blank input, so callers that must tell "nothing given" from "given and
-- unusable" check the input, not just the result -- the trigger below does.
CREATE OR REPLACE FUNCTION private.normalize_whatsapp_number(_raw text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  _digits text;
BEGIN
  IF _raw IS NULL THEN
    RETURN NULL;
  END IF;

  _digits := regexp_replace(_raw, '\D', '', 'g');

  -- A carrier/trunk prefix typed in front of the number ("011 9...") is not
  -- part of it. Stripping leading zeros before measuring the length keeps
  -- "011999999999" from being read as a 12-digit international number.
  _digits := regexp_replace(_digits, '^0+', '');

  IF _digits = '' THEN
    RETURN NULL;
  END IF;

  -- Local form, no country code: DDD + 8 or 9 digits.
  IF length(_digits) IN (10, 11) THEN
    RETURN '55' || _digits;
  END IF;

  -- Already carrying the country code.
  IF length(_digits) IN (12, 13) AND left(_digits, 2) = '55' THEN
    RETURN _digits;
  END IF;

  -- Anything else (too short, too long, or a country code this product does
  -- not serve) is not something to guess at.
  RETURN NULL;
END;
$$;

COMMENT ON FUNCTION private.normalize_whatsapp_number(text) IS
  'Brazilian WhatsApp number as 12-13 digits (55 + DDD + number), or NULL if the input cannot be read as one.';

-- ---------------------------------------------------------------------------
-- 2. Provisioning
-- ---------------------------------------------------------------------------
-- Schema mirrors what already exists in production, which is in turn what the
-- workflows' fallback node creates: verified on 2026-12-09 against the pair
-- belonging to one tenant that already had both tables (the number that names
-- them is customer data and is not written down here). Diverging here would be
-- worse than not
-- running at all, because the fallback would stop firing and the workflows
-- would write into a shape they do not expect.
--
-- RLS is enabled with no policy on purpose: these tables are read and written
-- only by n8n through the service role, which bypasses RLS. No policy means no
-- client can reach them even though they live in the exposed `public` schema.
CREATE OR REPLACE FUNCTION private.provision_tenant_tables(_user_id uuid, _number text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _crm text;
  _n8n text;
BEGIN
  -- Defence in depth: the identifiers below are built by interpolation, so the
  -- digits-only shape is asserted here as well and not merely assumed from the
  -- normalising trigger. `format('%I')` would quote a hostile name safely, but
  -- a name that is not digits means something upstream is wrong either way.
  IF _number IS NULL OR _number !~ '^[0-9]{12,13}$' THEN
    RAISE EXCEPTION 'INVALID_TENANT_NUMBER: %', coalesce(_number, '<null>');
  END IF;

  _crm := 'crm_' || _number;
  _n8n := 'n8n_' || _number;

  EXECUTE format(
    'create table if not exists public.%I (
       id bigint generated by default as identity not null,
       created_at timestamp with time zone not null default now(),
       phone text null,
       agent_on_off text null,
       name text null,
       last_msg_timestamp text null,
       constraint %I primary key (id)
     )', _crm, _crm || '_pkey');
  EXECUTE format('alter table public.%I enable row level security', _crm);

  EXECUTE format(
    'create table if not exists public.%I (
       id bigint generated by default as identity not null,
       session_id character varying null,
       message jsonb null,
       constraint %I primary key (id)
     )', _n8n, _n8n || '_pkey');
  EXECUTE format('alter table public.%I enable row level security', _n8n);

  -- Seed the on/off flag from this database's own source of truth, the same
  -- way the August migration did. For a brand-new account this inserts
  -- nothing; for an account that has been running without a table it is the
  -- difference between the operator's switched-off leads being honoured and
  -- the agent messaging them again.
  --
  -- last_msg_timestamp is left NULL: its text format is written by n8n and is
  -- not reproducible from here, and NULL is what a freshly created table would
  -- hold anyway.
  EXECUTE format(
    'insert into public.%I (phone, agent_on_off, name)
     select l.phone,
            case when l.ai_agent_enabled then ''ON'' else ''OFF'' end,
            l.name
     from public.leads l
     where l.user_id = %L
       and l.phone is not null
       and l.phone <> ''''
       and not exists (
         select 1 from public.%I x where x.phone = l.phone
       )', _crm, _user_id, _crm);
END;
$$;

REVOKE ALL ON FUNCTION private.provision_tenant_tables(uuid, text) FROM PUBLIC;

COMMENT ON FUNCTION private.provision_tenant_tables(uuid, text) IS
  'Creates crm_<number> and n8n_<number> if absent and seeds agent_on_off from leads.ai_agent_enabled. Idempotent.';

-- ---------------------------------------------------------------------------
-- 3. Triggers on profiles
-- ---------------------------------------------------------------------------
-- BEFORE: normalise, and refuse a value that cannot be normalised. Refusing is
-- the point -- storing an unusable number is what produced the two broken rows
-- in production, and it fails silently months before anyone notices. The error
-- surfaces in the UI as a failed WhatsApp connect, which is the truth.
--
-- whatsapp_number_last is the fallback the status check uses when
-- whatsapp_number is NULL, so it is normalised too; an unusable value there is
-- worthless to that lookup, so it is dropped rather than kept.
--
-- SECURITY DEFINER because schema `private` is `postgres=UC/postgres`: neither
-- `authenticated` (the browser) nor `service_role` (n8n, through the edge
-- functions) holds USAGE on it, so the invoker's own rights would not reach
-- `private.normalize_whatsapp_number` and every write to the column would fail
-- with a permission error. Granting USAGE on the whole schema instead would
-- expose the rest of it to reach one function. Nothing is widened here: the
-- body touches no table, only the NEW record of a write that `profiles`' own
-- RLS already allowed.
CREATE OR REPLACE FUNCTION private.profiles_normalize_whatsapp()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _normalized text;
BEGIN
  IF NEW.whatsapp_number IS NOT NULL AND btrim(NEW.whatsapp_number) <> '' THEN
    _normalized := private.normalize_whatsapp_number(NEW.whatsapp_number);
    IF _normalized IS NULL THEN
      RAISE EXCEPTION 'INVALID_WHATSAPP_NUMBER: %', NEW.whatsapp_number;
    END IF;
    NEW.whatsapp_number := _normalized;
  ELSIF NEW.whatsapp_number IS NOT NULL THEN
    -- Blank is a disconnect, not a number.
    NEW.whatsapp_number := NULL;
  END IF;

  IF NEW.whatsapp_number_last IS NOT NULL AND btrim(NEW.whatsapp_number_last) <> '' THEN
    NEW.whatsapp_number_last := private.normalize_whatsapp_number(NEW.whatsapp_number_last);
  ELSIF NEW.whatsapp_number_last IS NOT NULL THEN
    NEW.whatsapp_number_last := NULL;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS profiles_normalize_whatsapp ON public.profiles;
CREATE TRIGGER profiles_normalize_whatsapp
  BEFORE INSERT OR UPDATE OF whatsapp_number, whatsapp_number_last ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION private.profiles_normalize_whatsapp();

-- AFTER: provision. Fires only when the number actually arrives or changes, so
-- an ordinary profile edit does no DDL.
--
-- SECURITY DEFINER for three reasons, all load-bearing: the same schema-USAGE
-- problem as above, the DDL needs an owner, and `operational_events` has RLS
-- with a single admin SELECT policy, so
-- an INSERT as `authenticated` would be refused -- and a refused INSERT inside
-- the handler would abort the statement, which is precisely the outcome the
-- handler exists to prevent. Nothing is widened: this trigger is only reachable
-- by a write to `profiles` that the table's own RLS already allowed.
CREATE OR REPLACE FUNCTION private.profiles_provision_tenant()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.whatsapp_number IS NULL THEN
    RETURN NULL;
  END IF;

  BEGIN
    PERFORM private.provision_tenant_tables(NEW.id, NEW.whatsapp_number);
  EXCEPTION WHEN OTHERS THEN
    -- Never block the profile write; see the header. Recorded, not swallowed:
    -- the warning carries SQLSTATE and SQLERRM to postgres_logs, the event
    -- makes it queryable, and `ops_missing_tenant_tables` lists the account
    -- until it is fixed.
    RAISE WARNING 'provision_tenant_tables failed for % (%): %',
      NEW.id, SQLSTATE, SQLERRM;

    -- `attributes` is allow-listed by `observability_attributes_are_safe`, and
    -- the number is exactly the kind of value that guard exists to keep out of
    -- telemetry -- so it is not put here. `entity_id` identifies the account;
    -- the detail lives in the warning above. `error_code` is a fixed symbol
    -- because the constraint on that column requires ^[A-Z][A-Z0-9_]*, which a
    -- SQLSTATE like 42P01 does not match.
    BEGIN
      INSERT INTO public.operational_events
        (event_id, event_name, event_version, source, occurred_at, received_at,
         operation_type, entity_type, entity_id, status, error_code, attributes)
      VALUES
        (gen_random_uuid(), 'tenant.provision_failed', 1, 'database', now(), now(),
         'tenant_provision', 'profile', NEW.id, 'failed', 'TENANT_PROVISION_FAILED',
         jsonb_build_object('action', 'provision_tenant_tables',
                            'operation_stage', 'create_tables'));
    EXCEPTION WHEN OTHERS THEN
      -- Deliberately empty: the failure is already in postgres_logs via the
      -- warning, and failing to *record* a failure must not escalate into
      -- failing the user's write.
      NULL;
    END;
  END;

  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS profiles_provision_tenant ON public.profiles;
CREATE TRIGGER profiles_provision_tenant
  AFTER INSERT OR UPDATE OF whatsapp_number ON public.profiles
  FOR EACH ROW
  WHEN (NEW.whatsapp_number IS NOT NULL)
  EXECUTE FUNCTION private.profiles_provision_tenant();

-- ---------------------------------------------------------------------------
-- 4. Visibility
-- ---------------------------------------------------------------------------
-- The detector for the class, not just for today's five accounts: any profile
-- carrying a number whose tables are missing. security_invoker, so RLS on
-- `profiles` decides who sees which rows -- an ordinary user sees only their
-- own, an admin sees all, matching the other ops_ views.
-- Existence is checked against pg_class by exact relname, not with
-- to_regclass: to_regclass parses its argument and raises on a name that is
-- not valid identifier syntax. The regex guard below would normally filter
-- such a row out first, but WHERE and SELECT evaluation order is not
-- guaranteed, and a view that errors on one bad row is a worse detector than
-- one that reports it. pg_class is world-readable, so this costs nothing under
-- security_invoker.
CREATE OR REPLACE VIEW public.ops_missing_tenant_tables
WITH (security_invoker = true) AS
SELECT
  p.id AS user_id,
  p.whatsapp_number,
  p.whatsapp_status,
  p.created_at,
  NOT EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'crm_' || p.whatsapp_number
  ) AS falta_crm,
  NOT EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'n8n_' || p.whatsapp_number
  ) AS falta_n8n,
  (SELECT count(*) FROM public.leads l WHERE l.user_id = p.id) AS leads
FROM public.profiles p
WHERE p.whatsapp_number ~ '^[0-9]{12,13}$'
  AND NOT (
    EXISTS (
      SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND c.relname = 'crm_' || p.whatsapp_number
    )
    AND EXISTS (
      SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND c.relname = 'n8n_' || p.whatsapp_number
    )
  );

GRANT SELECT ON public.ops_missing_tenant_tables TO authenticated, service_role;

COMMENT ON VIEW public.ops_missing_tenant_tables IS
  'Accounts with a WhatsApp number whose per-tenant agent tables are missing.';

-- ---------------------------------------------------------------------------
-- 5. Backfill
-- ---------------------------------------------------------------------------
-- The malformed numbers first. Measured on 2026-12-09: two in
-- `whatsapp_number` (the two shapes described in the header, both
-- whatsapp_status = 'pending' with no n8n_workflow_id -- a connect that was
-- started and never finished, so no live Evolution instance is bound to the old
-- string and nothing still refers to it), and six in `whatsapp_number_last`,
-- four of them on accounts whose `whatsapp_number` is NULL. That column is not
-- cosmetic: it is the fallback the status check sends to n8n when
-- `whatsapp_number` is empty, so a malformed value there is a reconnect that
-- cannot work.
--
-- Touching the columns lets the BEFORE trigger do the rewrite, so the rule
-- lives in one place. Every one of the eight normalises to a valid number
-- (verified against production before this ran), so none of them trips the
-- trigger's refusal.
UPDATE public.profiles
SET whatsapp_number = whatsapp_number,
    whatsapp_number_last = whatsapp_number_last
WHERE (whatsapp_number IS NOT NULL
       AND whatsapp_number <> ''
       AND private.normalize_whatsapp_number(whatsapp_number) IS DISTINCT FROM whatsapp_number)
   OR (whatsapp_number_last IS NOT NULL
       AND whatsapp_number_last <> ''
       AND private.normalize_whatsapp_number(whatsapp_number_last) IS DISTINCT FROM whatsapp_number_last);

-- Then every account still missing a table, including the ones just rewritten.
-- The AFTER trigger does not fire for them (the UPDATE above does not change
-- whatsapp_number for rows that were already well-formed), so this is an
-- explicit pass.
DO $$
DECLARE
  r record;
  _provisioned integer := 0;
BEGIN
  -- Materialised first: the view reads pg_class, which this loop changes as it
  -- runs, so iterating it directly would mean deciding what still needs doing
  -- against a catalog that is moving underneath the cursor.
  CREATE TEMP TABLE _to_provision ON COMMIT DROP AS
    SELECT user_id, whatsapp_number FROM public.ops_missing_tenant_tables;

  FOR r IN SELECT user_id AS id, whatsapp_number FROM _to_provision LOOP
    PERFORM private.provision_tenant_tables(r.id, r.whatsapp_number);
    _provisioned := _provisioned + 1;
  END LOOP;

  RAISE NOTICE 'provisioned % tenant(s)', _provisioned;
END;
$$;
