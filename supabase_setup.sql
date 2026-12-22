-- ============================================================================
-- NextToken – Vollständiges Supabase-Setup-Skript (PostgreSQL)
-- Datenschutzfreundlich, ohne E-Mail/Passwort-Accounts, mit serverseitiger
-- PIN-Prüfung, Fremd-Voting-Sperre, atomarer Punktevergabe & Komplett-Löschung.
--
-- Hinweis für bestehende Supabase-Datenbanken:
--   Alle Tabellen, Indizes, Constraints, Policies und Funktionen verwenden
--   das Präfix "nexttoken_". Bereits vorhandene Tabellen (z. B. participants,
--   pipelines, rooms) bleiben vollständig unberührt!
--
-- Anleitung:
--   1. Bestehendes Supabase-Projekt (EU-Region empfohlen) öffnen.
--   2. Im Dashboard auf "SQL Editor" -> "New query" klicken.
--   3. Dieses gesamte Skript einfügen und auf "Run" klicken.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- ----------------------------------------------------------------------------
-- 1. Tabellen (alle mit Präfix nexttoken_)
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.nexttoken_rooms (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (char_length(code) BETWEEN 3 AND 16),
  pin_hash text NOT NULL,
  scoring_basis text NOT NULL DEFAULT 'combined' CHECK (scoring_basis IN ('combined', 'votes_only')),
  hallucination_points boolean NOT NULL DEFAULT true,
  show_leaderboard boolean NOT NULL DEFAULT false,
  current_round_id uuid NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.nexttoken_participants (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_id uuid NOT NULL REFERENCES public.nexttoken_rooms(id) ON DELETE CASCADE,
  pseudonym text NOT NULL CHECK (char_length(pseudonym) BETWEEN 2 AND 28),
  avatar text NOT NULL DEFAULT 'parrot' CHECK (char_length(avatar) BETWEEN 1 AND 24),
  score integer NOT NULL DEFAULT 0,
  last_delta integer NOT NULL DEFAULT 0,
  last_seen timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (room_id, pseudonym)
);

CREATE TABLE IF NOT EXISTS public.nexttoken_rounds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_id uuid NOT NULL REFERENCES public.nexttoken_rooms(id) ON DELETE CASCADE,
  chain_id uuid NOT NULL DEFAULT gen_random_uuid(),
  round_number integer NOT NULL CHECK (round_number >= 1),
  step_number integer NOT NULL DEFAULT 1 CHECK (step_number >= 1),
  mode text NOT NULL CHECK (mode IN ('temp0', 'temp_high', 'hallucination')),
  prompt_prefix text NOT NULL CHECK (char_length(prompt_prefix) BETWEEN 1 AND 400),
  chosen_tokens jsonb NOT NULL DEFAULT '[]'::jsonb,
  continuation_mode text NOT NULL DEFAULT 'single' CHECK (continuation_mode IN ('single', 'chain')),
  status text NOT NULL DEFAULT 'collecting' CHECK (status IN ('collecting', 'voting', 'revealed', 'finished')),
  winning_word text NULL,
  winning_normalized text NULL,
  wheel_scope text NOT NULL DEFAULT 'top3' CHECK (wheel_scope IN ('top3', 'all')),
  wheel_result jsonb NULL,
  wheel_spin_id text NULL,
  hallucination_revealed boolean NOT NULL DEFAULT false,
  scored boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.nexttoken_submissions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  round_id uuid NOT NULL REFERENCES public.nexttoken_rounds(id) ON DELETE CASCADE,
  room_id uuid NOT NULL REFERENCES public.nexttoken_rooms(id) ON DELETE CASCADE,
  participant_id uuid NOT NULL REFERENCES public.nexttoken_participants(id) ON DELETE CASCADE,
  word text NOT NULL CHECK (char_length(word) BETWEEN 1 AND 30),
  normalized_word text NOT NULL CHECK (char_length(normalized_word) BETWEEN 1 AND 30),
  blocked boolean NOT NULL DEFAULT false,
  block_reason text NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (round_id, participant_id)
);

CREATE TABLE IF NOT EXISTS public.nexttoken_votes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  round_id uuid NOT NULL REFERENCES public.nexttoken_rounds(id) ON DELETE CASCADE,
  room_id uuid NOT NULL REFERENCES public.nexttoken_rooms(id) ON DELETE CASCADE,
  participant_id uuid NOT NULL REFERENCES public.nexttoken_participants(id) ON DELETE CASCADE,
  normalized_word text NOT NULL CHECK (char_length(normalized_word) BETWEEN 1 AND 30),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (round_id, participant_id)
);

-- Fremdschlüssel für current_round_id (idempotent)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'nexttoken_rooms_current_round_fk'
  ) THEN
    ALTER TABLE public.nexttoken_rooms
      ADD CONSTRAINT nexttoken_rooms_current_round_fk
      FOREIGN KEY (current_round_id) REFERENCES public.nexttoken_rounds(id) ON DELETE SET NULL;
  END IF;
END $$;

-- Indizes für schnelle 1,5s-Polling-Abfragen
CREATE INDEX IF NOT EXISTS idx_nexttoken_rooms_code ON public.nexttoken_rooms(code);
CREATE INDEX IF NOT EXISTS idx_nexttoken_participants_room_score ON public.nexttoken_participants(room_id, score DESC);
CREATE INDEX IF NOT EXISTS idx_nexttoken_rounds_room_num ON public.nexttoken_rounds(room_id, round_number DESC);
CREATE INDEX IF NOT EXISTS idx_nexttoken_submissions_round ON public.nexttoken_submissions(round_id);
CREATE INDEX IF NOT EXISTS idx_nexttoken_submissions_round_norm ON public.nexttoken_submissions(round_id, normalized_word);
CREATE INDEX IF NOT EXISTS idx_nexttoken_votes_round ON public.nexttoken_votes(round_id);
CREATE INDEX IF NOT EXISTS idx_nexttoken_votes_round_norm ON public.nexttoken_votes(round_id, normalized_word);

-- ----------------------------------------------------------------------------
-- 2. Hilfsfunktionen
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.nexttoken_normalize_token(p_raw text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v text;
BEGIN
  v := btrim(coalesce(p_raw, ''));
  -- End-Satzzeichen entfernen (z. B. .,!?;:"'„“»«…)] )
  v := regexp_replace(v, '[.,!?;:"''„“‚‘»«…)\]]+$', '', 'g');
  -- Führende Satzzeichen entfernen
  v := regexp_replace(v, '^["''„“‚‘»«(\[]+', '', 'g');
  RETURN lower(btrim(v));
END;
$$;

CREATE OR REPLACE FUNCTION public.nexttoken_clean_display_word(p_raw text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v text;
BEGIN
  v := btrim(coalesce(p_raw, ''));
  v := regexp_replace(v, '[.,!?;:"''„“‚‘»«…)\]]+$', '', 'g');
  v := regexp_replace(v, '^["''„“‚‘»«(\[]+', '', 'g');
  RETURN btrim(v);
END;
$$;

CREATE OR REPLACE FUNCTION public.nexttoken_require_teacher_room(p_code text, p_pin text)
RETURNS public.nexttoken_rooms
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_code text;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Raum nicht gefunden.' USING ERRCODE = 'P0002';
  END IF;
  IF coalesce(p_pin, '') = '' OR extensions.crypt(p_pin, v_room.pin_hash) <> v_room.pin_hash THEN
    RAISE EXCEPTION 'Ungültige Lehrkraft-PIN.' USING ERRCODE = '28000';
  END IF;
  RETURN v_room;
END;
$$;

-- Interne Funktion: Verteilungs-Aggregation einer Runde berechnen
CREATE OR REPLACE FUNCTION public.nexttoken_compute_round_options(
  p_round_id uuid,
  p_scoring_basis text
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH subs AS (
    SELECT
      s.normalized_word,
      COUNT(*)::integer AS submissions_count,
      -- Häufigste Schreibweise (bei Gleichstand: alphabetisch) als Anzeigewort
      (
        SELECT s2.word
        FROM public.nexttoken_submissions s2
        WHERE s2.round_id = p_round_id
          AND s2.blocked = false
          AND s2.normalized_word = s.normalized_word
        GROUP BY s2.word
        ORDER BY COUNT(*) DESC, s2.word ASC
        LIMIT 1
      ) AS display_word
    FROM public.nexttoken_submissions s
    WHERE s.round_id = p_round_id
      AND s.blocked = false
    GROUP BY s.normalized_word
  ),
  vts AS (
    SELECT
      v.normalized_word,
      COUNT(*)::integer AS votes_count
    FROM public.nexttoken_votes v
    WHERE v.round_id = p_round_id
    GROUP BY v.normalized_word
  ),
  combined AS (
    SELECT
      subs.normalized_word,
      subs.display_word,
      subs.submissions_count,
      coalesce(vts.votes_count, 0) AS votes_count,
      CASE
        WHEN p_scoring_basis = 'votes_only' THEN coalesce(vts.votes_count, 0)
        ELSE subs.submissions_count + coalesce(vts.votes_count, 0)
      END AS weight
    FROM subs
    LEFT JOIN vts ON vts.normalized_word = subs.normalized_word
  ),
  totals AS (
    SELECT GREATEST(coalesce(SUM(weight), 0), 0)::numeric AS total_weight
    FROM combined
  ),
  ordered AS (
    SELECT
      c.normalized_word,
      c.display_word,
      c.submissions_count,
      c.votes_count,
      c.weight,
      CASE
        WHEN t.total_weight > 0 THEN ROUND((c.weight::numeric / t.total_weight) * 100, 1)
        ELSE 0
      END AS percent
    FROM combined c
    CROSS JOIN totals t
    ORDER BY c.weight DESC, c.votes_count DESC, c.submissions_count DESC, c.display_word ASC
  )
  SELECT coalesce(jsonb_agg(to_jsonb(ordered)), '[]'::jsonb) FROM ordered;
$$;

-- ----------------------------------------------------------------------------
-- 3. Row Level Security (RLS) & Spaltenrechte
--    Hinweis: Alle Schreibzugriffe und gefilterten Lesezugriffe laufen sicher
--    über die definierten SECURITY-DEFINER-RPCs. `pin_hash` ist für `anon`
--    niemals direkt lesbar.
-- ----------------------------------------------------------------------------

ALTER TABLE public.nexttoken_rooms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nexttoken_participants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nexttoken_rounds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nexttoken_submissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nexttoken_votes ENABLE ROW LEVEL SECURITY;

-- Direkte Tabellenrechte für anon einschränken (Schutz von pin_hash & geheimen Abgaben)
REVOKE ALL ON public.nexttoken_rooms FROM anon, authenticated;
REVOKE ALL ON public.nexttoken_participants FROM anon, authenticated;
REVOKE ALL ON public.nexttoken_rounds FROM anon, authenticated;
REVOKE ALL ON public.nexttoken_submissions FROM anon, authenticated;
REVOKE ALL ON public.nexttoken_votes FROM anon, authenticated;

-- Minimale Lese-Policies (nur öffentliche Raum-Metadaten ohne pin_hash, falls direkt geprüft)
GRANT SELECT (id, code, scoring_basis, hallucination_points, show_leaderboard, current_round_id, created_at, updated_at)
  ON public.nexttoken_rooms TO anon, authenticated;

DROP POLICY IF EXISTS nexttoken_rooms_public_read ON public.nexttoken_rooms;
CREATE POLICY nexttoken_rooms_public_read ON public.nexttoken_rooms
  FOR SELECT TO anon, authenticated
  USING (true);

-- Direkte DELETE-/INSERT-/UPDATE-Policies werden bewusst über die PIN-geschützten
-- RPC-Funktionen abgewickelt, damit keine fremde Klasse Daten lesen oder löschen kann.
DROP POLICY IF EXISTS nexttoken_rooms_no_direct_write ON public.nexttoken_rooms;
CREATE POLICY nexttoken_rooms_no_direct_write ON public.nexttoken_rooms
  FOR ALL TO anon, authenticated
  USING (false)
  WITH CHECK (false);

DROP POLICY IF EXISTS nexttoken_participants_via_rpc_only ON public.nexttoken_participants;
CREATE POLICY nexttoken_participants_via_rpc_only ON public.nexttoken_participants
  FOR ALL TO anon, authenticated
  USING (false)
  WITH CHECK (false);

DROP POLICY IF EXISTS nexttoken_rounds_via_rpc_only ON public.nexttoken_rounds;
CREATE POLICY nexttoken_rounds_via_rpc_only ON public.nexttoken_rounds
  FOR ALL TO anon, authenticated
  USING (false)
  WITH CHECK (false);

DROP POLICY IF EXISTS nexttoken_submissions_via_rpc_only ON public.nexttoken_submissions;
CREATE POLICY nexttoken_submissions_via_rpc_only ON public.nexttoken_submissions
  FOR ALL TO anon, authenticated
  USING (false)
  WITH CHECK (false);

DROP POLICY IF EXISTS nexttoken_votes_via_rpc_only ON public.nexttoken_votes;
CREATE POLICY nexttoken_votes_via_rpc_only ON public.nexttoken_votes
  FOR ALL TO anon, authenticated
  USING (false)
  WITH CHECK (false);

-- ----------------------------------------------------------------------------
-- 4. RPC-Funktionen für NextToken (native fetch -> /rest/v1/rpc/nexttoken_...)
-- ----------------------------------------------------------------------------

-- 4.1 Raum erstellen (Lehrkraft)
CREATE OR REPLACE FUNCTION public.nexttoken_create_room(
  p_code text,
  p_pin text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_code text;
  v_pin text;
  v_room public.nexttoken_rooms;
BEGIN
  v_code := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9_-]', '', 'g'));
  v_pin := btrim(coalesce(p_pin, ''));

  IF char_length(v_code) < 3 OR char_length(v_code) > 16 THEN
    RAISE EXCEPTION 'Der Raumcode muss 3 bis 16 Zeichen lang sein (A-Z, 0-9).';
  END IF;
  IF char_length(v_pin) < 4 OR char_length(v_pin) > 32 THEN
    RAISE EXCEPTION 'Die Lehrkraft-PIN muss mindestens 4 Zeichen lang sein.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.nexttoken_rooms WHERE code = v_code) THEN
    RAISE EXCEPTION 'Dieser Raumcode ist bereits vergeben. Bitte wähle einen anderen oder melde dich als Lehrkraft an.';
  END IF;

  INSERT INTO public.nexttoken_rooms (code, pin_hash)
  VALUES (v_code, extensions.crypt(v_pin, extensions.gen_salt('bf')))
  RETURNING * INTO v_room;

  RETURN public.nexttoken_get_room_snapshot(v_code, NULL, v_pin);
END;
$$;

-- 4.2 Lehrkraft-PIN prüfen
CREATE OR REPLACE FUNCTION public.nexttoken_verify_teacher_pin(
  p_code text,
  p_pin text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_code text;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  IF coalesce(p_pin, '') = '' THEN
    RETURN false;
  END IF;
  RETURN extensions.crypt(p_pin, v_room.pin_hash) = v_room.pin_hash;
END;
$$;

-- 4.3 Schüler-Beitritt (inkl. Reload-Wiederaufnahme per participant_id)
CREATE OR REPLACE FUNCTION public.nexttoken_join_room(
  p_code text,
  p_pseudonym text,
  p_avatar text,
  p_participant_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_name text;
  v_avatar text;
  v_room public.nexttoken_rooms;
  v_participant public.nexttoken_participants;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  v_name := btrim(coalesce(p_pseudonym, ''));
  v_avatar := btrim(coalesce(p_avatar, 'parrot'));

  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Raum „%“ wurde nicht gefunden. Bitte prüfe den Raumcode.', v_code;
  END IF;

  -- Bestehende Session wiederherstellen (z. B. nach iPad-Reload)
  IF p_participant_id IS NOT NULL THEN
    SELECT * INTO v_participant
    FROM public.nexttoken_participants
    WHERE id = p_participant_id AND room_id = v_room.id;

    IF FOUND THEN
      UPDATE public.nexttoken_participants SET last_seen = now() WHERE id = v_participant.id;
      RETURN jsonb_build_object(
        'participant_id', v_participant.id,
        'room_code', v_room.code,
        'pseudonym', v_participant.pseudonym,
        'avatar', v_participant.avatar,
        'score', v_participant.score,
        'resumed', true
      );
    END IF;
  END IF;

  IF char_length(v_name) < 2 OR char_length(v_name) > 28 THEN
    RAISE EXCEPTION 'Das Pseudonym muss zwischen 2 und 28 Zeichen lang sein.';
  END IF;
  IF char_length(v_avatar) < 1 OR char_length(v_avatar) > 24 THEN
    v_avatar := 'parrot';
  END IF;

  -- Prüfen, ob Pseudonym im Raum schon vergeben ist
  IF EXISTS (
    SELECT 1 FROM public.nexttoken_participants
    WHERE room_id = v_room.id AND lower(pseudonym) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'Dieses Pseudonym ist im Raum schon vergeben. Bitte wähle ein anderes oder würfle eins.';
  END IF;

  INSERT INTO public.nexttoken_participants (room_id, pseudonym, avatar)
  VALUES (v_room.id, v_name, v_avatar)
  RETURNING * INTO v_participant;

  RETURN jsonb_build_object(
    'participant_id', v_participant.id,
    'room_code', v_room.code,
    'pseudonym', v_participant.pseudonym,
    'avatar', v_participant.avatar,
    'score', v_participant.score,
    'resumed', false
  );
END;
$$;

-- 4.4 Einziger Polling-Endpunkt (alle 1,5 Sekunden): liefert rollengerecht nur erlaubte Daten
CREATE OR REPLACE FUNCTION public.nexttoken_get_room_snapshot(
  p_code text,
  p_participant_id uuid DEFAULT NULL,
  p_teacher_pin text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_code text;
  v_room public.nexttoken_rooms;
  v_is_teacher boolean := false;
  v_round public.nexttoken_rounds;
  v_participant public.nexttoken_participants;
  v_participant_exists boolean := false;
  v_participant_count integer := 0;
  v_round_json jsonb := NULL;
  v_options jsonb := '[]'::jsonb;
  v_my_sub jsonb := NULL;
  v_my_vote text := NULL;
  v_moderation jsonb := '[]'::jsonb;
  v_winning_voters jsonb := '[]'::jsonb;
  v_sub_count integer := 0;
  v_blocked_count integer := 0;
  v_vote_count integer := 0;
  v_unique_option_count integer := 0;
  v_leaderboard jsonb := NULL;
  v_history jsonb := '[]'::jsonb;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('exists', false);
  END IF;

  IF coalesce(p_teacher_pin, '') <> '' THEN
    v_is_teacher := (extensions.crypt(p_teacher_pin, v_room.pin_hash) = v_room.pin_hash);
  END IF;

  IF p_participant_id IS NOT NULL THEN
    SELECT * INTO v_participant
    FROM public.nexttoken_participants
    WHERE id = p_participant_id AND room_id = v_room.id;
    IF FOUND THEN
      v_participant_exists := true;
      UPDATE public.nexttoken_participants SET last_seen = now() WHERE id = v_participant.id;
    END IF;
  END IF;

  SELECT COUNT(*)::integer INTO v_participant_count
  FROM public.nexttoken_participants WHERE room_id = v_room.id;

  IF v_room.current_round_id IS NOT NULL THEN
    SELECT * INTO v_round FROM public.nexttoken_rounds WHERE id = v_room.current_round_id;
  END IF;

  IF v_round.id IS NOT NULL THEN
    SELECT COUNT(*)::integer INTO v_sub_count
    FROM public.nexttoken_submissions WHERE round_id = v_round.id AND blocked = false;

    SELECT COUNT(*)::integer INTO v_blocked_count
    FROM public.nexttoken_submissions WHERE round_id = v_round.id AND blocked = true;

    SELECT COUNT(*)::integer INTO v_vote_count
    FROM public.nexttoken_votes WHERE round_id = v_round.id;

    SELECT COUNT(DISTINCT normalized_word)::integer INTO v_unique_option_count
    FROM public.nexttoken_submissions WHERE round_id = v_round.id AND blocked = false;

    IF v_participant_exists THEN
      SELECT jsonb_build_object(
        'id', s.id,
        'word', s.word,
        'normalized_word', s.normalized_word,
        'blocked', s.blocked,
        'block_reason', s.block_reason
      ) INTO v_my_sub
      FROM public.nexttoken_submissions s
      WHERE s.round_id = v_round.id AND s.participant_id = v_participant.id;

      SELECT v.normalized_word INTO v_my_vote
      FROM public.nexttoken_votes v
      WHERE v.round_id = v_round.id AND v.participant_id = v_participant.id;
    END IF;

    -- Andere Wörter dürfen SuS erst ab Phase 'voting' sehen!
    IF v_round.status IN ('voting', 'revealed', 'finished') THEN
      v_options := public.nexttoken_compute_round_options(v_round.id, v_room.scoring_basis);
    END IF;

    -- Moderationsliste sieht ausschließlich die Lehrkraft (PIN-geprüft)
    IF v_is_teacher THEN
      SELECT coalesce(jsonb_agg(
        jsonb_build_object(
          'id', s.id,
          'participant_id', s.participant_id,
          'pseudonym', p.pseudonym,
          'avatar', p.avatar,
          'word', s.word,
          'normalized_word', s.normalized_word,
          'blocked', s.blocked,
          'block_reason', s.block_reason,
          'created_at', s.created_at
        ) ORDER BY s.created_at DESC
      ), '[]'::jsonb) INTO v_moderation
      FROM public.nexttoken_submissions s
      JOIN public.nexttoken_participants p ON p.id = s.participant_id
      WHERE s.round_id = v_round.id;

      IF v_round.winning_normalized IS NOT NULL THEN
        SELECT coalesce(jsonb_agg(
          jsonb_build_object(
            'participant_id', p.id,
            'pseudonym', p.pseudonym,
            'avatar', p.avatar
          ) ORDER BY p.pseudonym ASC
        ), '[]'::jsonb) INTO v_winning_voters
        FROM public.nexttoken_votes v
        JOIN public.nexttoken_participants p ON p.id = v.participant_id
        WHERE v.round_id = v_round.id
          AND v.normalized_word = v_round.winning_normalized;
      END IF;
    END IF;

    v_round_json := jsonb_build_object(
      'id', v_round.id,
      'chain_id', v_round.chain_id,
      'round_number', v_round.round_number,
      'step_number', v_round.step_number,
      'mode', v_round.mode,
      'prompt_prefix', v_round.prompt_prefix,
      'chosen_tokens', v_round.chosen_tokens,
      'continuation_mode', v_round.continuation_mode,
      'status', v_round.status,
      'winning_word', v_round.winning_word,
      'winning_normalized', v_round.winning_normalized,
      'wheel_scope', v_round.wheel_scope,
      'wheel_result', v_round.wheel_result,
      'wheel_spin_id', v_round.wheel_spin_id,
      'hallucination_revealed', v_round.hallucination_revealed,
      'scored', v_round.scored,
      'submission_count', v_sub_count,
      'blocked_count', v_blocked_count,
      'vote_count', v_vote_count,
      'unique_option_count', v_unique_option_count,
      'only_one_option', (v_unique_option_count = 1),
      'options', v_options,
      'my_submission', v_my_sub,
      'my_vote', v_my_vote,
      'moderation_list', CASE WHEN v_is_teacher THEN v_moderation ELSE '[]'::jsonb END,
      'winning_voters', CASE WHEN v_is_teacher THEN v_winning_voters ELSE '[]'::jsonb END
    );
  END IF;

  -- Leaderboard nur an alle senden, wenn von der Lehrkraft freigeschaltet
  IF v_room.show_leaderboard OR v_is_teacher THEN
    SELECT coalesce(jsonb_agg(
      jsonb_build_object(
        'id', p.id,
        'pseudonym', p.pseudonym,
        'avatar', p.avatar,
        'score', p.score,
        'last_delta', p.last_delta
      ) ORDER BY p.score DESC, p.pseudonym ASC
    ), '[]'::jsonb) INTO v_leaderboard
    FROM public.nexttoken_participants p
    WHERE p.room_id = v_room.id;
  END IF;

  -- Runden-Historie (chronologisch, für Sicherung & Fachbegriffe)
  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'id', r.id,
      'chain_id', r.chain_id,
      'round_number', r.round_number,
      'step_number', r.step_number,
      'mode', r.mode,
      'prompt_prefix', r.prompt_prefix,
      'chosen_tokens', r.chosen_tokens,
      'winning_word', r.winning_word,
      'hallucination_revealed', r.hallucination_revealed,
      'status', r.status,
      'options', public.nexttoken_compute_round_options(r.id, v_room.scoring_basis),
      'created_at', r.created_at
    ) ORDER BY r.round_number ASC
  ), '[]'::jsonb) INTO v_history
  FROM public.nexttoken_rounds r
  WHERE r.room_id = v_room.id
    AND r.status IN ('revealed', 'finished')
    AND r.winning_word IS NOT NULL;

  RETURN jsonb_build_object(
    'exists', true,
    'is_teacher', v_is_teacher,
    'room', jsonb_build_object(
      'id', v_room.id,
      'code', v_room.code,
      'scoring_basis', v_room.scoring_basis,
      'hallucination_points', v_room.hallucination_points,
      'show_leaderboard', v_room.show_leaderboard,
      'current_round_id', v_room.current_round_id,
      'updated_at', v_room.updated_at
    ),
    'participant_count', v_participant_count,
    'me', CASE WHEN v_participant_exists THEN jsonb_build_object(
      'id', v_participant.id,
      'pseudonym', v_participant.pseudonym,
      'avatar', v_participant.avatar,
      'score', v_participant.score,
      'last_delta', v_participant.last_delta
    ) ELSE NULL END,
    'current_round', v_round_json,
    'leaderboard', v_leaderboard,
    'history', v_history
  );
END;
$$;

-- 4.5 Wort einreichen (Schüler)
CREATE OR REPLACE FUNCTION public.nexttoken_submit_word(
  p_code text,
  p_participant_id uuid,
  p_round_id uuid,
  p_word text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_room public.nexttoken_rooms;
  v_round public.nexttoken_rounds;
  v_clean text;
  v_norm text;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Raum nicht gefunden.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.nexttoken_participants WHERE id = p_participant_id AND room_id = v_room.id) THEN
    RAISE EXCEPTION 'Teilnehmer nicht im Raum registriert.';
  END IF;

  SELECT * INTO v_round FROM public.nexttoken_rounds WHERE id = p_round_id AND room_id = v_room.id;
  IF NOT FOUND OR v_round.status <> 'collecting' THEN
    RAISE EXCEPTION 'Die Eingabephase ist bereits beendet.';
  END IF;

  v_clean := public.nexttoken_clean_display_word(p_word);
  IF v_clean = '' THEN
    RAISE EXCEPTION 'Bitte gib ein Wort ein.';
  END IF;
  IF v_clean ~ '\s' THEN
    RAISE EXCEPTION 'Bitte gib genau EIN Wort ohne Leerzeichen ein.';
  END IF;
  IF char_length(v_clean) > 30 THEN
    RAISE EXCEPTION 'Das Wort darf höchstens 30 Zeichen lang sein.';
  END IF;

  v_norm := public.nexttoken_normalize_token(v_clean);
  IF v_norm = '' THEN
    RAISE EXCEPTION 'Bitte gib ein gültiges Wort ein.';
  END IF;

  INSERT INTO public.nexttoken_submissions (round_id, room_id, participant_id, word, normalized_word, blocked, block_reason)
  VALUES (v_round.id, v_room.id, p_participant_id, v_clean, v_norm, false, NULL)
  ON CONFLICT (round_id, participant_id)
  DO UPDATE SET
    word = EXCLUDED.word,
    normalized_word = EXCLUDED.normalized_word,
    blocked = false,
    block_reason = NULL,
    updated_at = now();

  RETURN jsonb_build_object('ok', true, 'word', v_clean, 'normalized_word', v_norm);
END;
$$;

-- 4.6 Stimme abgeben (mit strikter Fremd-Voting-Sperre!)
CREATE OR REPLACE FUNCTION public.nexttoken_cast_vote(
  p_code text,
  p_participant_id uuid,
  p_round_id uuid,
  p_normalized_word text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_code text;
  v_room public.nexttoken_rooms;
  v_round public.nexttoken_rounds;
  v_norm text;
  v_my_norm text;
  v_unique_count integer;
BEGIN
  v_code := upper(btrim(coalesce(p_code, '')));
  SELECT * INTO v_room FROM public.nexttoken_rooms WHERE code = v_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Raum nicht gefunden.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.nexttoken_participants WHERE id = p_participant_id AND room_id = v_room.id) THEN
    RAISE EXCEPTION 'Teilnehmer nicht im Raum registriert.';
  END IF;

  SELECT * INTO v_round FROM public.nexttoken_rounds WHERE id = p_round_id AND room_id = v_room.id;
  IF NOT FOUND OR v_round.status <> 'voting' THEN
    RAISE EXCEPTION 'Das Voting ist aktuell nicht geöffnet.';
  END IF;

  v_norm := public.nexttoken_normalize_token(p_normalized_word);
  IF NOT EXISTS (
    SELECT 1 FROM public.nexttoken_submissions
    WHERE round_id = v_round.id AND blocked = false AND normalized_word = v_norm
  ) THEN
    RAISE EXCEPTION 'Dieses Wort steht nicht zur Abstimmung.';
  END IF;

  SELECT COUNT(DISTINCT normalized_word)::integer INTO v_unique_count
  FROM public.nexttoken_submissions
  WHERE round_id = v_round.id AND blocked = false;

  SELECT normalized_word INTO v_my_norm
  FROM public.nexttoken_submissions
  WHERE round_id = v_round.id AND participant_id = p_participant_id AND blocked = false;

  -- Verbindliche Sperre für eigene Wörter (Ausnahme: nur 1 einziges Wort im Raum)
  IF v_my_norm IS NOT NULL AND v_my_norm = v_norm AND v_unique_count > 1 THEN
    RAISE EXCEPTION 'Dein eigenes Wort ist gesperrt – bitte stimme für ein anderes Wort!';
  END IF;

  INSERT INTO public.nexttoken_votes (round_id, room_id, participant_id, normalized_word)
  VALUES (v_round.id, v_room.id, p_participant_id, v_norm)
  ON CONFLICT (round_id, participant_id)
  DO UPDATE SET normalized_word = EXCLUDED.normalized_word, created_at = now();

  RETURN jsonb_build_object('ok', true, 'normalized_word', v_norm);
END;
$$;

-- 4.7 Raum-Einstellungen aktualisieren (Lehrkraft)
CREATE OR REPLACE FUNCTION public.nexttoken_update_room_settings(
  p_code text,
  p_pin text,
  p_scoring_basis text DEFAULT NULL,
  p_hallucination_points boolean DEFAULT NULL,
  p_show_leaderboard boolean DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  UPDATE public.nexttoken_rooms SET
    scoring_basis = CASE
      WHEN p_scoring_basis IN ('combined', 'votes_only') THEN p_scoring_basis
      ELSE scoring_basis
    END,
    hallucination_points = coalesce(p_hallucination_points, hallucination_points),
    show_leaderboard = coalesce(p_show_leaderboard, show_leaderboard),
    updated_at = now()
  WHERE id = v_room.id;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.8 Neue Runde oder nächsten Ketten-Schritt starten (Lehrkraft)
CREATE OR REPLACE FUNCTION public.nexttoken_start_round(
  p_code text,
  p_pin text,
  p_mode text,
  p_prompt_prefix text,
  p_continuation_mode text DEFAULT 'single',
  p_continue_from_round_id uuid DEFAULT NULL,
  p_wheel_scope text DEFAULT 'top3'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_prev public.nexttoken_rounds;
  v_next_num integer;
  v_chain_id uuid;
  v_step_num integer := 1;
  v_prompt text;
  v_tokens jsonb := '[]'::jsonb;
  v_new_round public.nexttoken_rounds;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  IF p_mode NOT IN ('temp0', 'temp_high', 'hallucination') THEN
    RAISE EXCEPTION 'Unbekannter Rundentyp.';
  END IF;
  IF p_continuation_mode NOT IN ('single', 'chain') THEN
    p_continuation_mode := 'single';
  END IF;
  IF p_wheel_scope NOT IN ('top3', 'all') THEN
    p_wheel_scope := 'top3';
  END IF;

  -- Vorherige noch offene Runde abschließen
  IF v_room.current_round_id IS NOT NULL THEN
    UPDATE public.nexttoken_rounds
    SET status = 'finished', updated_at = now()
    WHERE id = v_room.current_round_id AND status = 'revealed';
  END IF;

  SELECT coalesce(MAX(round_number), 0) + 1 INTO v_next_num
  FROM public.nexttoken_rounds WHERE room_id = v_room.id;

  IF p_continue_from_round_id IS NOT NULL THEN
    SELECT * INTO v_prev
    FROM public.nexttoken_rounds
    WHERE id = p_continue_from_round_id AND room_id = v_room.id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Vorherige Runde zum Fortsetzen wurde nicht gefunden.';
    END IF;
    v_chain_id := v_prev.chain_id;
    v_step_num := v_prev.step_number + 1;
    v_prompt := v_prev.prompt_prefix;
    v_tokens := coalesce(v_prev.chosen_tokens, '[]'::jsonb);
  ELSE
    v_chain_id := gen_random_uuid();
    v_prompt := btrim(coalesce(p_prompt_prefix, ''));
    -- Abschließendes "___" oder "..." sauber für die Anzeige entfernen
    v_prompt := regexp_replace(v_prompt, '\s*(\.\.\.|…|_+)\s*$', '', 'g');
    IF char_length(v_prompt) < 1 THEN
      RAISE EXCEPTION 'Bitte gib einen Satzanfang ein.';
    END IF;
  END IF;

  INSERT INTO public.nexttoken_rounds (
    room_id, chain_id, round_number, step_number, mode,
    prompt_prefix, chosen_tokens, continuation_mode, status, wheel_scope
  )
  VALUES (
    v_room.id, v_chain_id, v_next_num, v_step_num, p_mode,
    v_prompt, v_tokens, p_continuation_mode, 'collecting', p_wheel_scope
  )
  RETURNING * INTO v_new_round;

  UPDATE public.nexttoken_rooms
  SET current_round_id = v_new_round.id, updated_at = now()
  WHERE id = v_room.id;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.9 Wort schnellmoderieren (ausblenden / freigeben)
CREATE OR REPLACE FUNCTION public.nexttoken_moderate_submission(
  p_code text,
  p_pin text,
  p_submission_id uuid,
  p_blocked boolean,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_sub public.nexttoken_submissions;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  SELECT * INTO v_sub
  FROM public.nexttoken_submissions
  WHERE id = p_submission_id AND room_id = v_room.id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Einreichung nicht gefunden.';
  END IF;

  UPDATE public.nexttoken_submissions
  SET
    blocked = p_blocked,
    block_reason = CASE WHEN p_blocked THEN coalesce(nullif(btrim(p_reason), ''), 'Bitte gib ein anderes passendes Wort ein.') ELSE NULL END,
    updated_at = now()
  WHERE id = v_sub.id;

  -- Falls ein gesperrtes Wort schon Stimmen hatte, entfernen
  IF p_blocked THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.nexttoken_submissions
      WHERE round_id = v_sub.round_id AND blocked = false AND normalized_word = v_sub.normalized_word
    ) THEN
      DELETE FROM public.nexttoken_votes
      WHERE round_id = v_sub.round_id AND normalized_word = v_sub.normalized_word;
    END IF;
  END IF;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.10 Phase weiterschalten (collecting -> voting, revealed -> finished)
CREATE OR REPLACE FUNCTION public.nexttoken_set_round_status(
  p_code text,
  p_pin text,
  p_round_id uuid,
  p_status text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_round public.nexttoken_rounds;
  v_valid_subs integer;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  SELECT * INTO v_round FROM public.nexttoken_rounds WHERE id = p_round_id AND room_id = v_room.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Runde nicht gefunden.';
  END IF;

  IF p_status NOT IN ('collecting', 'voting', 'revealed', 'finished') THEN
    RAISE EXCEPTION 'Ungültiger Status.';
  END IF;

  IF p_status = 'voting' THEN
    SELECT COUNT(*)::integer INTO v_valid_subs
    FROM public.nexttoken_submissions WHERE round_id = v_round.id AND blocked = false;
    IF v_valid_subs < 1 THEN
      RAISE EXCEPTION 'Es muss mindestens ein freigegebenes Wort eingereicht sein.';
    END IF;
  END IF;

  UPDATE public.nexttoken_rounds
  SET status = p_status, updated_at = now()
  WHERE id = v_round.id;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.11 Zufallsrad-Bereich umschalten (Top 3 vs. Alle)
CREATE OR REPLACE FUNCTION public.nexttoken_set_wheel_scope(
  p_code text,
  p_pin text,
  p_round_id uuid,
  p_scope text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);
  IF p_scope NOT IN ('top3', 'all') THEN
    RAISE EXCEPTION 'Ungültiger Bereich.';
  END IF;
  UPDATE public.nexttoken_rounds
  SET wheel_scope = p_scope, updated_at = now()
  WHERE id = p_round_id AND room_id = v_room.id;
  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.12 Voting beenden, Sieger bestimmen (deterministisch oder Zufallsrad) & atomar punkten
CREATE OR REPLACE FUNCTION public.nexttoken_finalize_round_and_score(
  p_code text,
  p_pin text,
  p_round_id uuid,
  p_use_wheel boolean DEFAULT false,
  p_wheel_scope text DEFAULT 'top3'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_round public.nexttoken_rounds;
  v_options jsonb;
  v_pool jsonb;
  v_pool_count integer;
  v_total_weight numeric := 0;
  v_roll numeric;
  v_acc numeric := 0;
  v_item jsonb;
  v_winner jsonb;
  v_winner_word text;
  v_winner_norm text;
  v_wheel_result jsonb := NULL;
  v_spin_id text := NULL;
  v_submit_pts integer := 0;
  v_vote_pts integer := 0;
  v_new_tokens jsonb;
  v_stop_fraction numeric := 0.5;
  v_seg_start numeric := 0;
  v_seg_end numeric := 1;
  v_idx integer := 0;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  SELECT * INTO v_round
  FROM public.nexttoken_rounds
  WHERE id = p_round_id AND room_id = v_room.id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Runde nicht gefunden.';
  END IF;

  IF v_round.scored THEN
    RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
  END IF;

  v_options := public.nexttoken_compute_round_options(v_round.id, v_room.scoring_basis);
  IF jsonb_array_length(v_options) = 0 THEN
    RAISE EXCEPTION 'Keine freigegebenen Wörter zur Auswertung vorhanden.';
  END IF;

  IF p_use_wheel THEN
    IF p_wheel_scope = 'top3' THEN
      SELECT coalesce(jsonb_agg(elem), '[]'::jsonb) INTO v_pool
      FROM (
        SELECT elem FROM jsonb_array_elements(v_options) AS elem LIMIT 3
      ) s;
    ELSE
      v_pool := v_options;
    END IF;

    v_pool_count := jsonb_array_length(v_pool);
    FOR v_item IN SELECT * FROM jsonb_array_elements(v_pool) LOOP
      v_total_weight := v_total_weight + GREATEST((v_item->>'weight')::numeric, 0);
    END LOOP;

    -- Fallback falls alle Gewichte 0 sind (z. B. votes_only ohne Stimmen)
    IF v_total_weight <= 0 THEN
      v_total_weight := v_pool_count;
      v_roll := floor(random() * v_pool_count);
      v_winner := v_pool -> v_roll::integer;
      v_seg_start := v_roll / v_pool_count;
      v_seg_end := (v_roll + 1) / v_pool_count;
      v_stop_fraction := (v_seg_start + v_seg_end) / 2.0;
    ELSE
      v_roll := random() * v_total_weight;
      v_acc := 0;
      v_idx := 0;
      FOR v_item IN SELECT * FROM jsonb_array_elements(v_pool) LOOP
        v_seg_start := v_acc / v_total_weight;
        v_acc := v_acc + GREATEST((v_item->>'weight')::numeric, 0);
        v_seg_end := v_acc / v_total_weight;
        IF v_roll <= v_acc OR v_idx = v_pool_count - 1 THEN
          v_winner := v_item;
          -- Zielwinkel leicht innerhalb des Segments (20%–80%)
          v_stop_fraction := v_seg_start + (v_seg_end - v_seg_start) * (0.2 + random() * 0.6);
          EXIT;
        END IF;
        v_idx := v_idx + 1;
      END LOOP;
    END IF;

    v_spin_id := gen_random_uuid()::text;
    v_wheel_result := jsonb_build_object(
      'scope', p_wheel_scope,
      'pool', v_pool,
      'stop_fraction', v_stop_fraction,
      'winner_normalized', v_winner->>'normalized_word',
      'winner_word', v_winner->>'display_word',
      'spun_at', now()
    );
  ELSE
    v_winner := v_options -> 0;
  END IF;

  v_winner_word := v_winner->>'display_word';
  v_winner_norm := v_winner->>'normalized_word';

  -- Token an den aktuellen Satz anhängen
  v_new_tokens := coalesce(v_round.chosen_tokens, '[]'::jsonb) || jsonb_build_array(
    jsonb_build_object(
      'word', v_winner_word,
      'mode', v_round.mode,
      'step', v_round.step_number,
      'hallucination_revealed', false
    )
  );

  -- Punkteschema nach Modus
  IF v_round.mode = 'temp0' THEN
    v_submit_pts := 2;
    v_vote_pts := 1;
  ELSIF v_round.mode = 'temp_high' THEN
    v_submit_pts := 3;
    v_vote_pts := 1;
  ELSIF v_round.mode = 'hallucination' THEN
    IF v_room.hallucination_points THEN
      v_submit_pts := 2;
      v_vote_pts := 1;
    ELSE
      v_submit_pts := 0;
      v_vote_pts := 0;
    END IF;
  END IF;

  -- Atomare Punktevergabe (last_delta zurücksetzen, dann exakt berechnen)
  UPDATE public.nexttoken_participants SET last_delta = 0 WHERE room_id = v_room.id;

  IF v_submit_pts > 0 OR v_vote_pts > 0 THEN
    WITH deltas AS (
      SELECT
        p.id AS participant_id,
        (CASE WHEN EXISTS (
          SELECT 1 FROM public.nexttoken_submissions s
          WHERE s.round_id = v_round.id
            AND s.participant_id = p.id
            AND s.blocked = false
            AND s.normalized_word = v_winner_norm
        ) THEN v_submit_pts ELSE 0 END)
        +
        (CASE WHEN EXISTS (
          SELECT 1 FROM public.nexttoken_votes v
          WHERE v.round_id = v_round.id
            AND v.participant_id = p.id
            AND v.normalized_word = v_winner_norm
        ) THEN v_vote_pts ELSE 0 END) AS delta
      FROM public.nexttoken_participants p
      WHERE p.room_id = v_room.id
    )
    UPDATE public.nexttoken_participants p
    SET
      score = p.score + d.delta,
      last_delta = d.delta
    FROM deltas d
    WHERE p.id = d.participant_id AND d.delta > 0;
  END IF;

  UPDATE public.nexttoken_rounds
  SET
    status = 'revealed',
    winning_word = v_winner_word,
    winning_normalized = v_winner_norm,
    chosen_tokens = v_new_tokens,
    wheel_scope = p_wheel_scope,
    wheel_result = v_wheel_result,
    wheel_spin_id = v_spin_id,
    scored = true,
    updated_at = now()
  WHERE id = v_round.id;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.13 Halluzination aufdecken (Overlay-Steuerung)
CREATE OR REPLACE FUNCTION public.nexttoken_set_hallucination_revealed(
  p_code text,
  p_pin text,
  p_round_id uuid,
  p_revealed boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);
  UPDATE public.nexttoken_rounds
  SET hallucination_revealed = p_revealed, updated_at = now()
  WHERE id = p_round_id AND room_id = v_room.id;
  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.14 Einreichung endgültig löschen (Lehrkraft-Zwischenvorschau)
CREATE OR REPLACE FUNCTION public.nexttoken_delete_submission(
  p_code text,
  p_pin text,
  p_submission_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
  v_sub public.nexttoken_submissions;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);

  SELECT * INTO v_sub
  FROM public.nexttoken_submissions
  WHERE id = p_submission_id AND room_id = v_room.id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Einreichung nicht gefunden.';
  END IF;

  DELETE FROM public.nexttoken_submissions WHERE id = v_sub.id;

  -- Falls keine andere freigegebene Einreichung desselben Wortes mehr existiert, Stimmen dafür entfernen
  IF NOT EXISTS (
    SELECT 1 FROM public.nexttoken_submissions
    WHERE round_id = v_sub.round_id AND blocked = false AND normalized_word = v_sub.normalized_word
  ) THEN
    DELETE FROM public.nexttoken_votes
    WHERE round_id = v_sub.round_id AND normalized_word = v_sub.normalized_word;
  END IF;

  RETURN public.nexttoken_get_room_snapshot(v_room.code, NULL, p_pin);
END;
$$;

-- 4.15 Raum & alle Schülerdaten unwiderruflich löschen (DSGVO / Unterrichtsende)
CREATE OR REPLACE FUNCTION public.nexttoken_delete_room(
  p_code text,
  p_pin text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_room public.nexttoken_rooms;
BEGIN
  v_room := public.nexttoken_require_teacher_room(p_code, p_pin);
  DELETE FROM public.nexttoken_rooms WHERE id = v_room.id;
  RETURN jsonb_build_object('ok', true, 'deleted_code', v_room.code);
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. Ausführungsrechte für den öffentlichen `anon`-Key freigeben
-- ----------------------------------------------------------------------------

GRANT EXECUTE ON FUNCTION public.nexttoken_create_room(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_verify_teacher_pin(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_join_room(text, text, text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_get_room_snapshot(text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_submit_word(text, uuid, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_cast_vote(text, uuid, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_update_room_settings(text, text, text, boolean, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_start_round(text, text, text, text, text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_moderate_submission(text, text, uuid, boolean, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_delete_submission(text, text, uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_set_round_status(text, text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_set_wheel_scope(text, text, uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_finalize_round_and_score(text, text, uuid, boolean, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_set_hallucination_revealed(text, text, uuid, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.nexttoken_delete_room(text, text) TO anon, authenticated;
