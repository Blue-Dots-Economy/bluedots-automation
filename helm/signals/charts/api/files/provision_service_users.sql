-- helmcharts/dpg/charts/api/files/provision_service_users.sql
--
-- Idempotent upsert for internal/integrating service accounts + apikeys.
-- Applied by the helm migrate-job's provision container, after migrate-ddl has
-- created the organization/users/user_identities/member/apikey tables, on every
-- install AND upgrade. It never writes the old "user" table.
--
-- Each service has one network_service org (by slug) and one account, found
-- through the org's `member` row with role 'service'. With no such member it
-- creates the account: a `users` row (account_type 'service', no contact), a
-- keycloak `user_identities` row whose subject is the account id, and the
-- member. With a member it writes no account rows and only upserts the apikey
-- keyed on member.user_id.
--
-- Source of truth for each raw key is the api k8s Secret; this file derives the
-- SHA-256(key) hash that the api's in-process verifier
-- (plugins/auth/verify_api_key.ts) and signals-search look up at verify time.
-- Re-running with a rotated key UPDATEs that row in place — the old key stops
-- working immediately. Rows are keyed per service account, so rotating
-- one service's key never touches another's.
--
-- Service accounts provisioned (add a row to the VALUES list below to extend):
--   aggregator-dpg        ← AGGREGATOR_DPG_API_KEY  (aggregator → signals api)
--   signals-search-client ← SIGNALS_SEARCH_API_KEY  (signals api → signals-search
--                           POST /v1/relevance, which backs match-score since
--                           signals-dpg#352 retired the dpg_scoring provider.
--                           signals-search verifies it with authenticateApiKey
--                           against this same `apikey` table, using an identical
--                           base64url(sha256(raw)) hash — so seeding here is all
--                           that is required on the callee side.)
--   raya-voice-bot        ← RAYA_VOICE_BOT_API_KEY  (raya voice bot → signals api.
--                           Same inbound direction as aggregator-dpg above. This is
--                           the api-key path for the bot that also has the `voice-dpg`
--                           Keycloak client-credentials client; the two credentials are
--                           independent and rotate separately.)
--   exchange-adapter      ← no key: the exchange adapter calls signals and
--                           signals-search with a Keycloak token (client
--                           `exchange-adapter`), which signals-dpg maps to this
--                           org's service member by slug. Only the org and the
--                           member are provisioned (a row with no key GUC).
--
-- Required psql variables:  aggregator_dpg_api_key, signals_search_api_key,
--                           raya_voice_bot_api_key
-- Invoked from migrate-job.yaml as:
--   psql -v aggregator_dpg_api_key="$AGGREGATOR_DPG_API_KEY" \
--        -v signals_search_api_key="$SIGNALS_SEARCH_API_KEY" \
--        -v raya_voice_bot_api_key="$RAYA_VOICE_BOT_API_KEY" \
--        -f /sql/provision_service_users.sql
--
-- Requires pgcrypto (digest, gen_random_bytes, gen_random_uuid), provisioned by common-services.
--
-- Hash format is a cross-repo contract (signals api + signals-search), kept
-- byte-identical to the retired @better-auth/api-key `defaultKeyHasher` so no
-- existing key had to rotate when better-auth was removed (signals-dpg#757):
--   base64url(sha256(raw_key))  — unpadded, '+/' → '-_'.

\set ON_ERROR_STOP on

-- psql `:'var'` interpolation does NOT expand inside $$...$$ dollar-quoted
-- blocks. Stash each raw key in a session GUC outside the DO block, read it
-- back inside via current_setting().
SELECT set_config('signals.aggregator_dpg_api_key', :'aggregator_dpg_api_key', false);
SELECT set_config('signals.signals_search_api_key', :'signals_search_api_key', false);
SELECT set_config('signals.raya_voice_bot_api_key', :'raya_voice_bot_api_key', false);

DO $$
DECLARE
  _svc         record;
  _raw_key      text;
  _hashed       text;
  _key_prefix   text := 'sk_signals_';
  _org_id       text;
  _user_id      uuid;
  _existing_key text;
  _key_enabled  boolean;
  _id_bytes     bytea;
  _actor        text := 'service:provision-service-users';
BEGIN
  FOR _svc IN
    SELECT * FROM (VALUES
      ('aggregator-dpg',        'signals.aggregator_dpg_api_key',   NULL::uuid,                             false),
      ('signals-search-client', 'signals.signals_search_api_key',   NULL::uuid,                             false),
      ('raya-voice-bot',        'signals.raya_voice_bot_api_key',   NULL::uuid,                             false),
      ('exchange-adapter',      NULL::text,                         NULL::uuid,                             false)
    ) AS t(org_slug, guc, fixed_user_id, optional)
  LOOP
    -- Reset per iteration: SELECT ... INTO assigns NULL when no row matches,
    -- but being explicit keeps a future edit from leaking state across rows.
    _org_id       := NULL;
    _user_id      := NULL;
    _existing_key := NULL;
    _key_enabled  := NULL;

    -- A row with no key GUC is a token-only service: org and member, no key.
    IF _svc.guc IS NOT NULL THEN
    _raw_key := current_setting(_svc.guc, true);
    IF (_raw_key IS NULL OR _raw_key = '') AND _svc.optional THEN
      -- An emptied key revokes the one issued before.
      UPDATE "apikey" SET enabled = false, updated_at = now()
       WHERE enabled AND user_id IN (
         SELECT m.user_id FROM "member" m JOIN "organization" o ON o.id = m.organization_id
          WHERE o.slug = _svc.org_slug AND m.role = 'service');
      CONTINUE;
    END IF;
    IF _raw_key IS NULL OR _raw_key = '' THEN
      RAISE EXCEPTION '% is not set (psql variable missing)', _svc.guc;
    END IF;
    IF length(_raw_key) < 32 THEN
      RAISE EXCEPTION '% is too short (% chars); need >= 32', _svc.guc, length(_raw_key);
    END IF;

    _hashed := translate(
      rtrim(encode(digest(_raw_key, 'sha256'), 'base64'), '='),
      '+/', '-_'
    );
    END IF;

    -- 1. organization (match by slug)
    SELECT id INTO _org_id FROM "organization" WHERE slug = _svc.org_slug;
    IF _org_id IS NULL THEN
      _org_id := 'org_' || gen_random_uuid();
      INSERT INTO "organization" (id, slug, name, type, created_at)
      VALUES (_org_id, _svc.org_slug, _svc.org_slug || ' (network service)', 'network_service', now());
    END IF;

    -- 2. account: the org's service member. Without one, create the account
    -- with a uuid v7 id (48-bit Unix ms time, version 7, variant 10, random
    -- rest; Postgres 17 has no uuidv7()).
    SELECT user_id INTO _user_id FROM "member"
     WHERE organization_id = _org_id AND role = 'service'
     ORDER BY created_at, id
     LIMIT 1;
    -- A fixed id is what another service is configured with (search's
    -- EXCHANGE_ADAPTER_USER_ID): an account under any other id would break it silently.
    IF _user_id IS NOT NULL AND _svc.fixed_user_id IS NOT NULL AND _user_id <> _svc.fixed_user_id THEN
      RAISE EXCEPTION '% service account is % but must be % (search''s EXCHANGE_ADAPTER_USER_ID); fix the member row or the configured id',
        _svc.org_slug, _user_id, _svc.fixed_user_id;
    END IF;
    IF _user_id IS NULL THEN
      IF _svc.fixed_user_id IS NOT NULL THEN
        _user_id := _svc.fixed_user_id;
      ELSE
        _id_bytes := overlay(gen_random_bytes(16) placing
          substring(int8send(floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint) FROM 3)
          FROM 1 FOR 6);
        _id_bytes := set_byte(_id_bytes, 6, (get_byte(_id_bytes, 6) & 15) | 112);
        _id_bytes := set_byte(_id_bytes, 8, (get_byte(_id_bytes, 8) & 63) | 128);
        _user_id  := encode(_id_bytes, 'hex')::uuid;
      END IF;

      -- A fixed id may already have its users row from an earlier, partial run.
      INSERT INTO "users" (id, account_type, created_by, updated_by)
      VALUES (_user_id, 'service', _actor, _actor)
      ON CONFLICT (id) DO NOTHING;
      INSERT INTO "user_identities" (provider, subject, user_id, created_by)
      VALUES ('keycloak', _user_id::text, _user_id, _actor)
      ON CONFLICT DO NOTHING;
      INSERT INTO "member" (id, user_id, organization_id, role, created_at)
      VALUES ('mem_' || gen_random_uuid(), _user_id, _org_id, 'service', now());
    END IF;

    IF _svc.guc IS NULL THEN
      CONTINUE;
    END IF;

    -- 3. apikey (one per service account). Rotation = hash differs → UPDATE in place.
    SELECT key, enabled INTO _existing_key, _key_enabled FROM "apikey" WHERE user_id = _user_id LIMIT 1;
    IF _existing_key IS NULL THEN
      INSERT INTO "apikey" (
        id, config_id, name, start, reference_id, prefix, key, user_id,
        enabled, rate_limit_enabled, created_at, updated_at
      )
      VALUES (
        'key_' || gen_random_uuid(),
        'default',
        _svc.org_slug,
        substring(_raw_key from 1 for 6),
        _user_id::text,
        _key_prefix,
        _hashed,
        _user_id,
        true,
        false,
        now(),
        now()
      );
    ELSIF _existing_key <> _hashed OR NOT _key_enabled THEN
      UPDATE "apikey"
         SET key = _hashed,
             start = substring(_raw_key from 1 for 6),
             prefix = _key_prefix,
             enabled = true,
             updated_at = now()
       WHERE user_id = _user_id;
    END IF;
  END LOOP;
END
$$;
