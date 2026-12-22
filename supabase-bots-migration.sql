
-- La Nuit: optional bot support for an EXISTING v2 database.
-- Run once in Supabase SQL Editor. Do not rerun the original schema file.

ALTER TABLE public.ln_players
  ADD COLUMN IF NOT EXISTS is_bot boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.ln_set_bots(c text, t text, wanted integer)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  p public.ln_players;
  g public.ln_games;
  humans integer;
  current_bots integer;
  max_bots integer;
  i integer;
BEGIN
  p := public.ln_me(c,t);
  SELECT * INTO g FROM public.ln_games WHERE id=p.game_id;
  IF NOT p.is_host THEN RAISE EXCEPTION 'Only the host can manage bots'; END IF;
  IF g.status <> 'lobby' THEN RAISE EXCEPTION 'Bots can only be changed before the game starts'; END IF;
  IF wanted < 0 THEN RAISE EXCEPTION 'Bot count cannot be negative'; END IF;

  SELECT count(*) INTO humans FROM public.ln_players
    WHERE game_id=g.id AND is_bot=false;
  max_bots := (g.settings->>'max_players')::integer - humans;
  IF wanted > max_bots THEN
    RAISE EXCEPTION 'The room only has space for % more bots', max_bots;
  END IF;

  SELECT count(*) INTO current_bots FROM public.ln_players
    WHERE game_id=g.id AND is_bot=true;

  IF wanted < current_bots THEN
    DELETE FROM public.ln_players
    WHERE id IN (
      SELECT id FROM public.ln_players
      WHERE game_id=g.id AND is_bot=true
      ORDER BY joined_at DESC
      LIMIT (current_bots-wanted)
    );
  ELSIF wanted > current_bots THEN
    FOR i IN 1..(wanted-current_bots) LOOP
      INSERT INTO public.ln_players(game_id, token_hash, nickname, is_host, is_bot)
      VALUES (
        g.id,
        encode(extensions.digest(encode(extensions.gen_random_bytes(32),'hex'),'sha256'),'hex'),
        'Bot-' || upper(substr(encode(extensions.gen_random_bytes(4),'hex'),1,4)),
        false,
        true
      );
    END LOOP;
  END IF;

  RETURN jsonb_build_object('ok',true,'bots',wanted);
END;
$$;

REVOKE ALL ON FUNCTION public.ln_set_bots(text,text,integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.ln_set_bots(text,text,integer) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.ln_state(c text,t text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE
  p public.ln_players;
  g public.ln_games;
  ppl jsonb;
  acts jsonb;
  ev jsonb;
  wolfnames jsonb;
BEGIN
  p:=public.ln_me(c,t);
  SELECT * INTO g FROM public.ln_games WHERE id=p.game_id;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',id,'name',nickname,'alive',alive,'host',is_host,'bot',is_bot
  ) ORDER BY joined_at),'[]') INTO ppl
  FROM public.ln_players WHERE game_id=g.id;

  SELECT coalesce(jsonb_agg(jsonb_build_object('action',action,'target',target_id)),'[]')
  INTO acts FROM public.ln_actions
  WHERE game_id=g.id AND round_no=g.round_no AND player_id=p.id;

  SELECT coalesce(jsonb_agg(message ORDER BY id DESC),'[]') INTO ev
  FROM (SELECT id,message FROM public.ln_events WHERE game_id=g.id ORDER BY id DESC LIMIT 10) q;

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'name',nickname)),'[]')
  INTO wolfnames FROM public.ln_players
  WHERE game_id=g.id AND role='werewolf' AND alive
    AND p.role IN ('werewolf','little_girl');

  RETURN jsonb_build_object(
    'code',g.code,'status',g.status,'phase',g.phase,'round',g.round_no,'settings',g.settings,
    'players',ppl,
    'me',jsonb_build_object('id',p.id,'name',p.nickname,'host',p.is_host,'alive',p.alive,'role',p.role,'heal',p.heal_left,'poison',p.poison_left),
    'my_actions',acts,'wolves',wolfnames,'events',ev
  );
END;
$$;
REVOKE ALL ON FUNCTION public.ln_state(text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.ln_state(text,text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.ln_advance(c text,t text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE
  p public.ln_players;
  g public.ln_games;
  victim uuid;
  protect_id uuid;
  heal_id uuid;
  poison_id uuid;
  lovers uuid[];
  evil integer;
  good integer;
  maxv integer;
  bot_wolf_target uuid;
BEGIN
  p:=public.ln_me(c,t);
  SELECT * INTO g FROM public.ln_games WHERE id=p.game_id;
  IF NOT p.is_host THEN RAISE EXCEPTION 'Only host can advance phases'; END IF;

  IF g.phase='night' THEN
    -- Bot wolves coordinate on an existing human wolf choice, or choose one target.
    SELECT target_id INTO bot_wolf_target
    FROM public.ln_actions
    WHERE game_id=g.id AND round_no=g.round_no AND action='wolf'
    ORDER BY player_id LIMIT 1;

    IF bot_wolf_target IS NULL THEN
      SELECT id INTO bot_wolf_target FROM public.ln_players
      WHERE game_id=g.id AND alive=true AND role<>'werewolf'
      ORDER BY random() LIMIT 1;
    END IF;

    IF bot_wolf_target IS NOT NULL THEN
      INSERT INTO public.ln_actions(game_id,round_no,player_id,action,target_id)
      SELECT g.id,g.round_no,b.id,'wolf',bot_wolf_target
      FROM public.ln_players b
      WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true AND b.role='werewolf'
        AND NOT EXISTS (
          SELECT 1 FROM public.ln_actions a
          WHERE a.game_id=g.id AND a.round_no=g.round_no AND a.player_id=b.id AND a.action='wolf'
        )
      ON CONFLICT(game_id,round_no,player_id,action) DO NOTHING;
    END IF;

    -- Seer and guardian bots choose a random eligible living player.
    INSERT INTO public.ln_actions(game_id,round_no,player_id,action,target_id)
    SELECT g.id,g.round_no,b.id,'inspect',target.id
    FROM public.ln_players b
    CROSS JOIN LATERAL (
      SELECT id FROM public.ln_players
      WHERE game_id=g.id AND alive=true AND id<>b.id
      ORDER BY random() LIMIT 1
    ) target
    WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true AND b.role='seer'
      AND NOT EXISTS (SELECT 1 FROM public.ln_actions a WHERE a.game_id=g.id AND a.round_no=g.round_no AND a.player_id=b.id AND a.action='inspect')
    ON CONFLICT(game_id,round_no,player_id,action) DO NOTHING;

    INSERT INTO public.ln_actions(game_id,round_no,player_id,action,target_id)
    SELECT g.id,g.round_no,b.id,'protect',target.id
    FROM public.ln_players b
    CROSS JOIN LATERAL (
      SELECT id FROM public.ln_players
      WHERE game_id=g.id AND alive=true AND id<>b.id
      ORDER BY random() LIMIT 1
    ) target
    WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true AND b.role='guardian'
      AND NOT EXISTS (SELECT 1 FROM public.ln_actions a WHERE a.game_id=g.id AND a.round_no=g.round_no AND a.player_id=b.id AND a.action='protect')
    ON CONFLICT(game_id,round_no,player_id,action) DO NOTHING;

    -- Witch bots sometimes heal the pack's selected victim and rarely poison someone.
    SELECT target_id INTO victim FROM public.ln_actions
    WHERE game_id=g.id AND round_no=g.round_no AND action='wolf'
    GROUP BY target_id ORDER BY count(*) DESC LIMIT 1;

    IF victim IS NOT NULL AND random()<0.65 THEN
      INSERT INTO public.ln_actions(game_id,round_no,player_id,action,target_id)
      SELECT g.id,g.round_no,b.id,'heal',victim
      FROM public.ln_players b
      WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true AND b.role='witch' AND b.heal_left=true
        AND NOT EXISTS (SELECT 1 FROM public.ln_actions a WHERE a.game_id=g.id AND a.round_no=g.round_no AND a.player_id=b.id AND a.action='heal')
      ON CONFLICT(game_id,round_no,player_id,action) DO NOTHING;
    END IF;

    INSERT INTO public.ln_actions(game_id,round_no,player_id,action,target_id)
    SELECT g.id,g.round_no,b.id,'poison',target.id
    FROM public.ln_players b
    CROSS JOIN LATERAL (
      SELECT id FROM public.ln_players
      WHERE game_id=g.id AND alive=true AND id<>b.id
      ORDER BY random() LIMIT 1
    ) target
    WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true AND b.role='witch' AND b.poison_left=true
      AND random()<0.10
      AND NOT EXISTS (SELECT 1 FROM public.ln_actions a WHERE a.game_id=g.id AND a.round_no=g.round_no AND a.player_id=b.id AND a.action='poison')
    ON CONFLICT(game_id,round_no,player_id,action) DO NOTHING;

    SELECT target_id INTO victim FROM public.ln_actions
      WHERE game_id=g.id AND round_no=g.round_no AND action='wolf'
      GROUP BY target_id ORDER BY count(*) DESC LIMIT 1;
    SELECT target_id INTO protect_id FROM public.ln_actions WHERE game_id=g.id AND round_no=g.round_no AND action='protect' LIMIT 1;
    SELECT target_id INTO heal_id FROM public.ln_actions WHERE game_id=g.id AND round_no=g.round_no AND action='heal' LIMIT 1;
    SELECT target_id INTO poison_id FROM public.ln_actions WHERE game_id=g.id AND round_no=g.round_no AND action='poison' LIMIT 1;

    IF victim IS NOT NULL AND (protect_id IS NULL OR victim<>protect_id) AND (heal_id IS NULL OR victim<>heal_id) THEN
      UPDATE public.ln_players SET alive=false WHERE id=victim;
    END IF;
    IF poison_id IS NOT NULL THEN UPDATE public.ln_players SET alive=false WHERE id=poison_id; END IF;

    SELECT array_agg(target_id) INTO lovers FROM public.ln_actions
      WHERE game_id=g.id AND round_no=0 AND action='love';
    IF array_length(lovers,1)=2 AND (
      EXISTS(SELECT 1 FROM public.ln_players WHERE id=lovers[1] AND NOT alive) OR
      EXISTS(SELECT 1 FROM public.ln_players WHERE id=lovers[2] AND NOT alive)
    ) THEN
      UPDATE public.ln_players SET alive=false WHERE id=ANY(lovers);
    END IF;

    INSERT INTO public.ln_events(game_id,message) VALUES(g.id,'Night actions resolved. The village wakes up.');
    UPDATE public.ln_games SET phase='day' WHERE id=g.id;

  ELSIF g.phase='day' THEN
    UPDATE public.ln_games SET phase='vote' WHERE id=g.id;

  ELSIF g.phase='vote' THEN
    -- Living bots cast one automatic vote each.
    INSERT INTO public.ln_votes(game_id,round_no,voter_id,target_id)
    SELECT g.id,g.round_no,b.id,target.id
    FROM public.ln_players b
    CROSS JOIN LATERAL (
      SELECT candidate.id
      FROM public.ln_players candidate
      WHERE candidate.game_id=g.id AND candidate.alive=true AND candidate.id<>b.id
      ORDER BY
        CASE
          WHEN b.role<>'werewolf' AND candidate.role='werewolf' THEN 0
          WHEN b.role='werewolf' AND candidate.role<>'werewolf' THEN 0
          ELSE 1
        END,
        random()
      LIMIT 1
    ) target
    WHERE b.game_id=g.id AND b.is_bot=true AND b.alive=true
      AND NOT EXISTS (SELECT 1 FROM public.ln_votes v WHERE v.game_id=g.id AND v.round_no=g.round_no AND v.voter_id=b.id)
    ON CONFLICT(game_id,round_no,voter_id) DO NOTHING;

    SELECT target_id,count(*) INTO victim,maxv FROM public.ln_votes
      WHERE game_id=g.id AND round_no=g.round_no
      GROUP BY target_id ORDER BY count(*) DESC LIMIT 1;

    IF victim IS NOT NULL AND maxv > (
      SELECT coalesce(max(vote_count),0) FROM (
        SELECT count(*) AS vote_count FROM public.ln_votes
        WHERE game_id=g.id AND round_no=g.round_no AND target_id<>victim
        GROUP BY target_id
      ) q
    ) THEN
      UPDATE public.ln_players SET alive=false WHERE id=victim;
    ELSE
      victim:=NULL;
    END IF;

    INSERT INTO public.ln_events(game_id,message)
    VALUES(g.id,CASE WHEN victim IS NULL THEN 'The vote ended in a tie.' ELSE 'The village has voted. An elimination has taken place.' END);
    UPDATE public.ln_games SET phase='night',round_no=round_no+1 WHERE id=g.id;
  END IF;

  SELECT count(*) INTO evil FROM public.ln_players WHERE game_id=g.id AND alive AND role='werewolf';
  SELECT count(*) INTO good FROM public.ln_players WHERE game_id=g.id AND alive AND role<>'werewolf';

  IF evil=0 THEN
    UPDATE public.ln_games SET status='finished',phase='finished',settings=jsonb_set(settings,'{winner}','"village"') WHERE id=g.id;
  ELSIF evil>=good THEN
    UPDATE public.ln_games SET status='finished',phase='finished',settings=jsonb_set(settings,'{winner}','"werewolves"') WHERE id=g.id;
  END IF;

  RETURN jsonb_build_object('ok',true);
END;
$$;

REVOKE ALL ON FUNCTION public.ln_advance(text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.ln_advance(text,text) TO anon, authenticated;
