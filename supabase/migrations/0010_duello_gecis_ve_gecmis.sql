-- ============================================================================
-- PsikoVaka — 0010: Düello Tur Sayısı, 60 sn / Ortak "Sıradaki" Tur Geçişi & Maç Geçmişi
-- ============================================================================
-- 1. game_config:
--      * default_intermission_sec = 60 (tur bittiğinde herkes "Sıradaki" basmazsa 1 dk sonra otomatik geçer).
-- 2. room_players.ready_next_round:
--      * Oyuncunun hangi turun sonucunda "Sıradaki Tur"a bastığını tutar.
-- 3. create_room & update_room_settings:
--      * Hem 'rounds' hem 'hp' (Canlı Düello) biçiminde host'un seçtiği p_round_count (1-15) geçerlidir.
-- 4. ready_next_round(p_room_id) RPC:
--      * Tur sonucu (round_result) ekranında oyuncuyu hazır işaretler; hayattaki tüm aktif oyuncular
--        hazır olunca bir sonraki turu anında başlatır.
-- 5. get_room_state(p_room_id):
--      * Oyuncu nesnesine ready_next_round ekler; ayrıca kapanmış turların case_id listesini ('rounds') döner.
-- 6. get_my_match_history(p_limit) RPC:
--      * Kullanıcının bitmiş online maçlarını, rakiplerini ve her turdaki vaka (case_id) sonuçlarını döner.
-- ============================================================================

-- 1. Tur arası otomatik geçiş süresi: 60 saniye (1 dakika)
update public.game_config
   set value = 60,
       note = 'Tur sonucu ekranı otomatik geçiş süresi (sn); herkes Sıradaki basarsa anında geçer'
 where key = 'default_intermission_sec';

-- 2. room_players.ready_next_round sütunu
alter table public.room_players
  add column if not exists ready_next_round integer not null default 0;

-- 3. create_room: hp biçiminde de p_round_count (1-15) desteklenir
create or replace function public.create_room(
  p_mode text,
  p_format text default null,
  p_target_type text default 'diagnosis',
  p_capacity integer default null,
  p_round_count integer default null,
  p_visibility text default 'private',
  p_round_time_limit_sec integer default null,
  p_bracket_seeding text default 'random',
  p_tek_hak boolean default false,
  p_kategori_gizli boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._uid();
  v_room public.rooms;
  v_format text;
  v_capacity integer;
  v_rounds integer;
  v_limit integer;
  v_attempt integer := 0;
begin
  perform public._require_player(v_uid);

  if p_mode is null or p_mode not in ('duel', 'ffa', 'tournament') then
    perform public._raise('INVALID_SETTINGS', 'mode');
  end if;
  if coalesce(p_target_type, '') not in ('diagnosis', 'therapy', 'pharmacology', 'combo') then
    perform public._raise('INVALID_SETTINGS', 'target_type');
  end if;
  if coalesce(p_visibility, '') not in ('private', 'public') then
    perform public._raise('INVALID_SETTINGS', 'visibility');
  end if;
  if coalesce(p_bracket_seeding, '') not in ('random', 'ranked') then
    perform public._raise('INVALID_SETTINGS', 'bracket_seeding');
  end if;

  v_format := coalesce(p_format, case p_mode when 'tournament' then 'battle' else 'rounds' end);
  v_capacity := coalesce(p_capacity, case p_mode when 'duel' then 2 else 4 end);

  if not ((p_mode = 'duel' and v_format in ('rounds', 'hp'))
       or (p_mode = 'ffa' and v_format = 'rounds')
       or (p_mode = 'tournament' and v_format in ('battle', 'bracket'))) then
    perform public._raise('INVALID_SETTINGS', 'format');
  end if;
  if not ((p_mode = 'duel' and v_capacity = 2)
       or (p_mode = 'ffa' and v_capacity between 2 and 8)
       or (p_mode = 'tournament' and v_capacity in (4, 8))) then
    perform public._raise('INVALID_SETTINGS', 'capacity');
  end if;

  v_rounds := case v_format
                when 'hp' then coalesce(p_round_count, public._cfg('hp_max_rounds')::integer)
                when 'battle' then v_capacity - 1
                when 'bracket' then case v_capacity when 4 then 2 else 3 end
                else coalesce(p_round_count, public._cfg('default_round_count')::integer) end;
  if v_rounds not between 1 and 15 and v_format in ('rounds', 'hp') then
    perform public._raise('INVALID_SETTINGS', 'round_count');
  end if;
  if v_rounds > (select count(*) from public.cases_answer_key where is_active) then
    perform public._raise('NOT_ENOUGH_CASES');
  end if;

  v_limit := coalesce(p_round_time_limit_sec,
                      case when p_target_type = 'combo'
                           then public._cfg('default_combo_time_limit_sec')
                           else public._cfg('default_round_time_limit_sec') end::integer);
  if v_limit not between 30 and 900 then
    perform public._raise('INVALID_SETTINGS', 'round_time_limit_sec');
  end if;

  perform public._close_stale_rooms();
  perform public._leave_other_rooms(v_uid, null);

  loop
    begin
      insert into public.rooms (code, host_id, mode, format, target_type, visibility, capacity,
                                round_count, round_time_limit_sec, intermission_sec, bracket_seeding,
                                player_count, tek_hak, kategori_gizli)
      values (public._gen_room_code(), v_uid, p_mode::public.room_mode, v_format::public.room_format,
              p_target_type::public.target_type, p_visibility::public.room_visibility, v_capacity,
              v_rounds, v_limit, public._cfg('default_intermission_sec')::integer,
              p_bracket_seeding::public.bracket_seeding, 1,
              coalesce(p_tek_hak, false), coalesce(p_kategori_gizli, false))
      returning * into v_room;
      exit;
    exception when unique_violation then
      v_attempt := v_attempt + 1;
      if v_attempt >= 8 then perform public._raise('CODE_GENERATION_FAILED'); end if;
    end;
  end loop;

  insert into public.room_players (room_id, user_id) values (v_room.id, v_uid);
  perform public._touch_heartbeat(v_room.id, v_uid);
  return to_jsonb(v_room);
end $$;

-- 4. update_room_settings: hp biçiminde de p_round_count güncellenebilir
create or replace function public.update_room_settings(
  p_room_id uuid,
  p_target_type text default null,
  p_round_count integer default null,
  p_visibility text default null,
  p_capacity integer default null,
  p_round_time_limit_sec integer default null,
  p_tek_hak boolean default null,
  p_kategori_gizli boolean default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._uid();
  v_room public.rooms;
  v_target text;
  v_vis text;
  v_cap integer;
  v_rounds integer;
  v_limit integer;
  v_tek boolean;
  v_giz boolean;
  v_changed boolean;
begin
  select * into v_room from public.rooms where id = p_room_id for update;
  if not found then perform public._raise('ROOM_NOT_FOUND'); end if;
  if v_room.host_id <> v_uid then perform public._raise('NOT_HOST'); end if;
  if v_room.status <> 'lobby' then perform public._raise('ALREADY_STARTED'); end if;
  if v_room.is_quick then perform public._raise('INVALID_SETTINGS', 'quick'); end if;

  v_target := coalesce(p_target_type, v_room.target_type::text);
  v_vis    := coalesce(p_visibility, v_room.visibility::text);
  v_cap    := coalesce(p_capacity, v_room.capacity);
  v_tek    := coalesce(p_tek_hak, v_room.tek_hak);
  v_giz    := coalesce(p_kategori_gizli, v_room.kategori_gizli);

  if v_target not in ('diagnosis', 'therapy', 'pharmacology', 'combo') then
    perform public._raise('INVALID_SETTINGS', 'target_type');
  end if;
  if v_vis not in ('private', 'public') then
    perform public._raise('INVALID_SETTINGS', 'visibility');
  end if;
  if not ((v_room.mode = 'duel' and v_cap = 2)
       or (v_room.mode = 'ffa' and v_cap between 2 and 8)
       or (v_room.mode = 'tournament' and v_cap in (4, 8))) then
    perform public._raise('INVALID_SETTINGS', 'capacity');
  end if;
  if v_cap < v_room.player_count then
    perform public._raise('INVALID_SETTINGS', 'capacity_below_players');
  end if;

  v_rounds := case v_room.format
                when 'hp' then coalesce(p_round_count, v_room.round_count)
                when 'battle' then v_cap - 1
                when 'bracket' then case v_cap when 4 then 2 else 3 end
                else coalesce(p_round_count, v_room.round_count) end;
  if v_rounds not between 1 and 15 and v_room.format in ('rounds', 'hp') then
    perform public._raise('INVALID_SETTINGS', 'round_count');
  end if;
  if v_rounds > (select count(*) from public.cases_answer_key where is_active) then
    perform public._raise('NOT_ENOUGH_CASES');
  end if;

  v_limit := case
    when p_round_time_limit_sec is not null then p_round_time_limit_sec
    when v_target <> v_room.target_type::text then
      case when v_target = 'combo'
           then public._cfg('default_combo_time_limit_sec')
           else public._cfg('default_round_time_limit_sec') end::integer
    else v_room.round_time_limit_sec end;
  if v_limit not between 30 and 900 then
    perform public._raise('INVALID_SETTINGS', 'round_time_limit_sec');
  end if;

  v_changed := (v_target <> v_room.target_type::text
             or v_vis <> v_room.visibility::text
             or v_cap <> v_room.capacity
             or v_rounds <> v_room.round_count
             or v_limit <> v_room.round_time_limit_sec
             or v_tek <> v_room.tek_hak
             or v_giz <> v_room.kategori_gizli);

  if v_changed then
    update public.rooms
       set target_type = v_target::public.target_type,
           visibility = v_vis::public.room_visibility,
           capacity = v_cap,
           round_count = v_rounds,
           round_time_limit_sec = v_limit,
           tek_hak = v_tek,
           kategori_gizli = v_giz
     where id = p_room_id
     returning * into v_room;

    update public.room_players
       set is_ready = false
     where room_id = p_room_id and left_at is null and user_id <> v_room.host_id;
  end if;

  return jsonb_build_object('changed', v_changed, 'room', to_jsonb(v_room));
end $$;

-- 5. _progress_room: round_result'ta herkes hazır olduysa (ör. biri ayrılınca) da anında geç
create or replace function public._progress_room(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms;
  v_round public.room_rounds;
  v_n integer;
  v_unfinished integer;
  v_alive integer;
  v_ready integer;
begin
  select * into v_room from public.rooms where id = p_room_id for update;
  if not found then return; end if;

  if v_room.status = 'lobby' then
    update public.room_players rp
       set left_at = now(), is_current = false, is_ready = false
      from public.room_heartbeats h
     where rp.room_id = p_room_id and rp.left_at is null
       and h.room_id = rp.room_id and h.user_id = rp.user_id
       and h.last_seen_at < now() - (public._cfg('lobby_absent_grace_sec')::float8 * interval '1 second');
    get diagnostics v_n = row_count;
    if v_n > 0 then
      perform public._sync_player_count(p_room_id);
      perform public._fix_host_or_abandon(p_room_id);
    end if;
    return;
  end if;

  if v_room.status = 'in_round' then
    select * into v_round from public.room_rounds
     where room_id = p_room_id and round_no = v_room.current_round;

    if now() >= v_round.starts_at then
      update public.round_players r
         set finished = true, won = false, points = 0, finished_at = now(),
             elapsed_sec = least(v_room.round_time_limit_sec,
                                 greatest(0, floor(extract(epoch from now() - v_round.starts_at))::integer)),
             finish_reason = case when p.left_at is not null then 'left'::public.finish_reason
                                  else 'absent'::public.finish_reason end
        from public.room_players p
        left join public.room_heartbeats h on h.room_id = p.room_id and h.user_id = p.user_id
       where r.room_id = p_room_id and r.round_no = v_round.round_no and not r.finished
         and p.room_id = r.room_id and p.user_id = r.user_id
         and (p.left_at is not null
              or h.last_seen_at is null
              or h.last_seen_at < now() - (public._cfg('round_absent_grace_sec')::float8 * interval '1 second'));

      if now() >= v_round.deadline_at then
        update public.round_players
           set finished = true, won = false, points = 0, finished_at = now(),
               elapsed_sec = v_room.round_time_limit_sec, finish_reason = 'timeout'
         where room_id = p_room_id and round_no = v_round.round_no and not finished;
      end if;
    end if;

    if public._alive_count(p_room_id) <= 1 then
      perform public._close_round(p_room_id, 'match_ended');
      return;
    end if;

    select count(*) into v_unfinished from public.round_players
     where room_id = p_room_id and round_no = v_round.round_no and not finished;
    if v_unfinished = 0 then
      perform public._close_round(p_room_id,
        case when now() >= v_round.deadline_at then 'timeout' else 'all_finished' end);
    end if;
    return;
  end if;

  if v_room.status = 'round_result' and public._alive_count(p_room_id) <= 1 then
    perform public._finish_match(p_room_id, p_ended_early => v_room.current_round < v_room.round_count);
    return;
  end if;

  if v_room.status = 'round_result' then
    select count(*) filter (where left_at is null and played and eliminated_round is null),
           count(*) filter (where left_at is null and played and eliminated_round is null and ready_next_round >= v_room.current_round)
      into v_alive, v_ready
      from public.room_players
     where room_id = p_room_id;

    if now() >= v_room.next_round_at or (v_alive > 0 and v_ready >= v_alive) then
      perform public._start_round(p_room_id, (v_room.current_round + 1)::smallint);
    end if;
  end if;
end $$;

-- 6. ready_next_round(p_room_id) RPC
create or replace function public.ready_next_round(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._uid();
  v_room public.rooms;
  v_alive integer := 0;
  v_ready integer := 0;
  v_started boolean := false;
begin
  select * into v_room from public.rooms where id = p_room_id for update;
  if not found then perform public._raise('ROOM_NOT_FOUND'); end if;
  if not exists (select 1 from public.room_players where room_id = p_room_id and user_id = v_uid and left_at is null) then
    perform public._raise('NOT_MEMBER');
  end if;
  if v_room.status <> 'round_result' then
    return jsonb_build_object('ready', 0, 'total', 0, 'started', v_room.status = 'in_round');
  end if;

  update public.room_players
     set ready_next_round = v_room.current_round
   where room_id = p_room_id and user_id = v_uid and left_at is null;

  perform public._touch_heartbeat(p_room_id, v_uid);

  select count(*) filter (where left_at is null and played and eliminated_round is null),
         count(*) filter (where left_at is null and played and eliminated_round is null and ready_next_round >= v_room.current_round)
    into v_alive, v_ready
    from public.room_players
   where room_id = p_room_id;

  if (v_alive > 0 and v_ready >= v_alive) or now() >= v_room.next_round_at then
    perform public._start_round(p_room_id, (v_room.current_round + 1)::smallint);
    v_started := true;
  end if;

  return jsonb_build_object('ready', v_ready, 'total', v_alive, 'started', v_started);
end $$;

-- 7. get_room_state: ready_next_round ve kapanmış turların vaka listesi ('rounds') eklendi
create or replace function public.get_room_state(p_room_id uuid)
returns jsonb
language plpgsql stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._uid();
  v_room public.rooms;
begin
  if not public.is_room_member(p_room_id) then perform public._raise('NOT_MEMBER'); end if;
  select * into v_room from public.rooms where id = p_room_id;
  return jsonb_build_object(
    'server_time', now(),
    'room', to_jsonb(v_room),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
                   'user_id', p.user_id,
                   'username', case when pr.needs_rename and p.user_id <> v_uid then 'Oyuncu' else pr.username end,
                   'display_name', case when pr.needs_rename and p.user_id <> v_uid then 'Oyuncu' else pr.display_name end,
                   'avatar', pr.avatar, 'ranked_points', pr.ranked_points,
                   'is_host', p.user_id = v_room.host_id, 'is_ready', p.is_ready,
                   'ready_next_round', p.ready_next_round,
                   'joined_at', p.joined_at, 'left_at', p.left_at, 'played', p.played,
                   'total_score', p.total_score, 'eliminated_round', p.eliminated_round,
                   'hp', p.hp, 'team', p.team) order by p.joined_at), '[]'::jsonb)
                  from public.room_players p join public.profiles pr on pr.id = p.user_id
                 where p.room_id = p_room_id),
    'round', (select to_jsonb(rr) from public.room_rounds rr
               where rr.room_id = p_room_id and rr.round_no = v_room.current_round),
    'rounds', (select coalesce(jsonb_agg(jsonb_build_object(
                   'round_no', rr.round_no, 'case_id', rr.case_id, 'closed_at', rr.closed_at
                 ) order by rr.round_no), '[]'::jsonb)
                 from public.room_rounds rr
                where rr.room_id = p_room_id and (rr.closed_at is not null or v_room.status = 'finished')),
    'round_players', (select coalesce(jsonb_agg(to_jsonb(r) order by r.user_id), '[]'::jsonb)
                        from public.round_players r
                       where r.room_id = p_room_id and r.round_no = v_room.current_round),
    'my_guesses', (select coalesce(jsonb_agg(jsonb_build_object(
                      'stage', g.stage, 'guess_no', g.guess_no, 'item_id', g.item_id,
                      'is_correct', g.is_correct, 'same_group', g.same_group) order by g.id), '[]'::jsonb)
                     from public.round_guesses g
                    where g.room_id = p_room_id and g.round_no = v_room.current_round and g.user_id = v_uid),
    'pairings', (select coalesce(jsonb_agg(to_jsonb(m) order by m.bracket_round, m.slot), '[]'::jsonb)
                   from public.match_pairings m where m.room_id = p_room_id),
    'results', (select coalesce(jsonb_agg(to_jsonb(x) order by x.final_rank), '[]'::jsonb)
                  from public.match_results x where x.room_id = p_room_id));
end $$;

-- 8. get_my_match_history(p_limit): oyuncunun son online maçları + her turun case_id ve sonucu
create or replace function public.get_my_match_history(p_limit integer default 15)
returns jsonb
language plpgsql stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := public._uid();
  v_lim integer := greatest(1, least(coalesce(p_limit, 15), 40));
begin
  return coalesce((
    select jsonb_agg(row_obj order by finished_at desc)
    from (
      select
        r.finished_at,
        jsonb_build_object(
          'room_id', r.id,
          'mode', r.mode,
          'format', r.format,
          'target_type', r.target_type,
          'round_count', r.round_count,
          'tek_hak', r.tek_hak,
          'kategori_gizli', r.kategori_gizli,
          'final_rank', mr.final_rank,
          'total_score', mr.total_score,
          'rp_delta', mr.rp_delta,
          'finished_at', r.finished_at,
          'opponents', coalesce((
            select jsonb_agg(jsonb_build_object(
              'username', case when pr.needs_rename then 'Oyuncu' else pr.username end,
              'avatar', pr.avatar,
              'final_rank', omr.final_rank,
              'total_score', omr.total_score
            ) order by omr.final_rank)
            from public.match_results omr
            join public.profiles pr on pr.id = omr.user_id
            where omr.room_id = r.id and omr.user_id <> v_uid
          ), '[]'::jsonb),
          'rounds', coalesce((
            select jsonb_agg(jsonb_build_object(
              'round_no', rr.round_no,
              'case_id', rr.case_id,
              'won', coalesce(rp.won, false),
              'guess_count', coalesce(rp.guess_count, 0),
              'ek_ipucu', coalesce(rp.ek_ipucu, 0),
              'points', coalesce(rp.points, 0),
              'elapsed_sec', rp.elapsed_sec,
              'finish_reason', rp.finish_reason
            ) order by rr.round_no)
            from public.room_rounds rr
            left join public.round_players rp
              on rp.room_id = rr.room_id and rp.round_no = rr.round_no and rp.user_id = v_uid
            where rr.room_id = r.id and rr.closed_at is not null
          ), '[]'::jsonb)
        ) as row_obj
      from public.match_results mr
      join public.rooms r on r.id = mr.room_id
      where mr.user_id = v_uid and r.status = 'finished'
      order by r.finished_at desc nulls last
      limit v_lim
    ) sub
  ), '[]'::jsonb);
end $$;

revoke all on function public.ready_next_round(uuid) from public;
grant execute on function public.ready_next_round(uuid) to authenticated;

revoke all on function public.get_my_match_history(integer) from public;
grant execute on function public.get_my_match_history(integer) to authenticated;

revoke all on function public.get_room_state(uuid) from public;
grant execute on function public.get_room_state(uuid) to authenticated;

revoke all on function public.create_room(text, text, text, integer, integer, text, integer, text, boolean, boolean) from public;
grant execute on function public.create_room(text, text, text, integer, integer, text, integer, text, boolean, boolean) to authenticated;

revoke all on function public.update_room_settings(uuid, text, integer, text, integer, integer, boolean, boolean) from public;
grant execute on function public.update_room_settings(uuid, text, integer, text, integer, integer, boolean, boolean) to authenticated;
