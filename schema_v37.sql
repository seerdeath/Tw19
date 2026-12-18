CREATE TABLE IF NOT EXISTS public.player_bans (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 player_id uuid NOT NULL REFERENCES public.players(id),
 reason text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 expires_at timestamptz,
 revoked_at timestamptz,
 revoke_reason text
);
CREATE INDEX IF NOT EXISTS player_bans_lookup ON public.player_bans(player_id,created_at DESC);
ALTER TABLE public.player_bans ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.player_bans FROM anon, authenticated;
