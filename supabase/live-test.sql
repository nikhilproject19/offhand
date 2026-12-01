-- Offhand live test: two people, one room, taking turns on a 30-second clock that the server runs.
--
-- What the database keeps: who is in a room, both first names, the opening question, whose turn it is
-- and when it started. Never what anyone says: messages travel between the two phones over Realtime
-- and are not written to any table. Ended rooms are deleted after a day.
--
-- Safe to run more than once. Paste it all into the Supabase SQL editor and press Run.

create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null,
  a uuid not null,                       -- the person who opened the room
  b uuid,                                -- the person who joined it
  a_name text not null,
  b_name text,
  question text,
  phase text not null default 'waiting' check (phase in ('waiting', 'opening', 'turns', 'ended')),
  turn uuid,                             -- whose turn it is, once the opening is answered
  turn_started timestamptz,              -- when the current turn (or the opening) began, by the server's clock
  msgs int not null default 0,           -- how many messages have been sent; each one gets the next number
  opened_a boolean not null default false,
  opened_b boolean not null default false,
  relax_a boolean not null default false,
  relax_b boolean not null default false,
  relaxed boolean not null default false,   -- both chose to drop the clock after ten minutes
  started_at timestamptz,
  ended_at timestamptz,
  ended_by uuid,
  ended_reason text check (ended_reason in ('ended', 'gone', 'quiet')),
  created_at timestamptz not null default now()
);

-- A code only has to be unique among rooms that are still open.
create unique index if not exists rooms_open_code on public.rooms (code) where phase <> 'ended';
create index if not exists rooms_a on public.rooms (a);
create index if not exists rooms_b on public.rooms (b);

-- People can read only the rooms they are in. Nobody can change a room directly:
-- every change goes through the functions below, which check the rules and the clock.
alter table public.rooms enable row level security;
drop policy if exists "people in a room can see it" on public.rooms;
create policy "people in a room can see it" on public.rooms
  for select to authenticated
  using ((select auth.uid()) = a or (select auth.uid()) = b);
revoke all on public.rooms from anon, authenticated;
grant select on public.rooms to authenticated;

-- Room updates are pushed to both phones as they happen.
do $$ begin
  alter publication supabase_realtime add table public.rooms;
exception when duplicate_object then null;
end $$;

-- The live channel for a room ('room:<id>') is open only to the two people in it.
drop policy if exists "room members can listen" on realtime.messages;
create policy "room members can listen" on realtime.messages
  for select to authenticated
  using (
    realtime.messages.extension in ('broadcast', 'presence')
    and exists (
      select 1 from public.rooms r
      where 'room:' || r.id::text = (select realtime.topic())
        and ((select auth.uid()) = r.a or (select auth.uid()) = r.b)
    )
  );
drop policy if exists "room members can send" on realtime.messages;
create policy "room members can send" on realtime.messages
  for insert to authenticated
  with check (
    realtime.messages.extension in ('broadcast', 'presence')
    and exists (
      select 1 from public.rooms r
      where 'room:' || r.id::text = (select realtime.topic())
        and ((select auth.uid()) = r.a or (select auth.uid()) = r.b)
    )
  );

-- Every function returns the room plus the server's time, so both phones show the same clock.
create or replace function public._room_json(r public.rooms)
returns jsonb language sql stable set search_path = '' as $$
  select to_jsonb(r) || jsonb_build_object('now', now())
$$;

-- Open a room and get a four-letter code to send to the other person.
create or replace function public.create_room(p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  nm text := left(btrim(coalesce(p_name, '')), 24);
  r public.rooms;
  c text;
  tries int := 0;
begin
  if me is null then raise exception 'Sign in first.'; end if;
  if length(nm) < 2 then raise exception 'Add your first name.'; end if;
  -- tidy up: rooms that ended over a day ago, and rooms nobody joined within an hour
  delete from public.rooms
    where ended_at < now() - interval '1 day'
       or (phase = 'waiting' and created_at < now() - interval '1 hour');
  -- one conversation at a time: anything this person still had open ends now
  update public.rooms set phase = 'ended', ended_at = now(), ended_by = me, ended_reason = 'ended'
    where phase <> 'ended' and (a = me or b = me);
  loop
    c := '';
    for i in 1..4 loop
      c := c || substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1);
    end loop;
    begin
      insert into public.rooms (code, a, a_name) values (c, me, nm) returning * into r;
      exit;
    exception when unique_violation then
      tries := tries + 1;
      if tries > 30 then raise exception 'Could not make a room code. Try again.'; end if;
    end;
  end loop;
  return public._room_json(r);
end $$;

-- Join a room by its code. The conversation starts at once with a random opening question.
create or replace function public.join_room(p_code text, p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  nm text := left(btrim(coalesce(p_name, '')), 24);
  r public.rooms;
  qs text[] := array[
    'What''s your most useless talent?',
    'What did you nearly buy this week?',
    'What''s your 2 am food-delivery confession?',
    'Chai, coffee, or neither? Defend yourself.',
    'What did you believe as a child that now seems ridiculous?',
    'What''s something small that made your week better?',
    'What''s the last thing that made you laugh until it hurt?',
    'Which film title describes your life right now?',
    'What''s a hill you''ll die on that doesn''t matter at all?',
    'What''s one small thing that makes you smile straight away?',
    'What''s the most dramatic thing an auto or cab driver has said to you?',
    'What was usually in your school tiffin?',
    'What''s your plan when the rain won''t stop?',
    'What''s a smell that takes you straight back to childhood?',
    'What are you looking forward to right now?',
    'Wrong answers only: why is the sky blue?',
    'Plot twist: your flight is cancelled and you have one free day in Goa. What happens?',
    'What''s something you''re weirdly competitive about?',
    'What''s the best thing you ate this week?',
    'What song have you had on repeat lately?',
    'What did you actually do last weekend?',
    'Mountains or the sea? Pick one, and say why.',
    'What''s the silliest thing you do when nobody''s watching?',
    'What''s a skill you''d love to learn this year?',
    'What''s the most spontaneous thing you''ve done this year?'
  ];
begin
  if me is null then raise exception 'Sign in first.'; end if;
  if length(nm) < 2 then raise exception 'Add your first name.'; end if;
  select * into r from public.rooms
    where code = upper(btrim(coalesce(p_code, ''))) and phase <> 'ended'
    for update;
  if not found then raise exception 'No open room with that code. Check the letters.'; end if;
  if r.a = me then raise exception 'That''s your own room. Send the code to the other person.'; end if;
  if r.b = me then return public._room_json(r); end if;
  if r.b is not null then raise exception 'Someone else is already in that room.'; end if;
  update public.rooms set phase = 'ended', ended_at = now(), ended_by = me, ended_reason = 'ended'
    where phase <> 'ended' and (a = me or b = me) and id <> r.id;
  update public.rooms set
      b = me, b_name = nm, phase = 'opening',
      question = qs[1 + floor(random() * array_length(qs, 1))::int],
      turn_started = now(), started_at = now()
    where id = r.id
    returning * into r;
  return public._room_json(r);
end $$;

-- Send a message. The server checks it's your turn and that the clock hasn't run out.
-- Phones send at 0:30. The server allows 48 seconds: the turn, plus 15 seconds of grace for a
-- lost signal or a call, plus a few seconds for the network.
create or replace function public.send_turn(p_room uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  r public.rooms;
  other uuid;
begin
  select * into r from public.rooms where id = p_room for update;
  if not found or (r.a is distinct from me and r.b is distinct from me) then
    raise exception 'This isn''t your conversation.';
  end if;
  other := case when me = r.a then r.b else r.a end;
  if r.phase = 'opening' then
    if now() > r.turn_started + interval '48 seconds' then raise exception 'Too late. The clock ran out.'; end if;
    if (me = r.a and r.opened_a) or (me = r.b and r.opened_b) then raise exception 'You''ve already answered.'; end if;
    update public.rooms set
        opened_a = opened_a or me = a,
        opened_b = opened_b or me = b,
        msgs = msgs + 1
      where id = r.id
      returning * into r;
    if r.opened_a and r.opened_b then
      -- both have answered: whoever answered first speaks next
      update public.rooms set phase = 'turns', turn = other, turn_started = now()
        where id = r.id returning * into r;
    end if;
  elsif r.phase = 'turns' then
    if r.turn is distinct from me then raise exception 'It''s not your turn.'; end if;
    if not r.relaxed and now() > r.turn_started + interval '48 seconds' then
      raise exception 'Too late. The clock ran out.';
    end if;
    update public.rooms set turn = other, turn_started = now(), msgs = msgs + 1
      where id = r.id returning * into r;
  else
    raise exception 'This conversation isn''t running.';
  end if;
  return public._room_json(r);
end $$;

-- If the other person's clock ran out long ago and their phone never sent anything, end the conversation.
create or replace function public.claim_timeout(p_room uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  r public.rooms;
begin
  select * into r from public.rooms where id = p_room for update;
  if not found or (r.a is distinct from me and r.b is distinct from me) then
    raise exception 'This isn''t your conversation.';
  end if;
  if r.phase = 'opening' and not (r.opened_a and r.opened_b)
     and now() > r.turn_started + interval '48 seconds' then
    update public.rooms set phase = 'ended', ended_at = now(), ended_reason = 'quiet',
        ended_by = case when not r.opened_a then r.a else r.b end
      where id = r.id returning * into r;
  elsif r.phase = 'turns' and not r.relaxed and now() > r.turn_started + interval '48 seconds' then
    update public.rooms set phase = 'ended', ended_at = now(), ended_reason = 'quiet', ended_by = r.turn
      where id = r.id returning * into r;
  end if;
  return public._room_json(r);
end $$;

-- End the conversation: 'ended' (you pressed End), 'gone' (the other person disappeared), 'quiet' (your turn ran out empty).
create or replace function public.end_room(p_room uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  r public.rooms;
begin
  select * into r from public.rooms where id = p_room for update;
  if not found or (r.a is distinct from me and r.b is distinct from me) then
    raise exception 'This isn''t your conversation.';
  end if;
  if r.phase <> 'ended' then
    update public.rooms set phase = 'ended', ended_at = now(), ended_by = me,
        ended_reason = case when p_reason in ('ended', 'gone', 'quiet') then p_reason else 'ended' end
      where id = r.id returning * into r;
  end if;
  return public._room_json(r);
end $$;

-- After ten minutes, both can choose to drop the clock. It only drops when both have chosen.
create or replace function public.relax(p_room uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  r public.rooms;
begin
  select * into r from public.rooms where id = p_room for update;
  if not found or (r.a is distinct from me and r.b is distinct from me) then
    raise exception 'This isn''t your conversation.';
  end if;
  if r.phase <> 'turns' or now() < r.started_at + interval '10 minutes' then
    raise exception 'The clock can be dropped after ten minutes.';
  end if;
  update public.rooms set
      relax_a = relax_a or me = a,
      relax_b = relax_b or me = b
    where id = r.id returning * into r;
  if r.relax_a and r.relax_b and not r.relaxed then
    update public.rooms set relaxed = true where id = r.id returning * into r;
  end if;
  return public._room_json(r);
end $$;

-- The room as it stands, for a phone that reconnects.
create or replace function public.room_state(p_room uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  r public.rooms;
begin
  select * into r from public.rooms where id = p_room;
  if not found or (r.a is distinct from me and r.b is distinct from me) then return null; end if;
  return public._room_json(r);
end $$;

-- Only signed-in people can call these, and nobody can call the internal helper.
revoke all on function public._room_json(public.rooms) from public, anon, authenticated;
revoke all on function public.create_room(text) from public, anon;
revoke all on function public.join_room(text, text) from public, anon;
revoke all on function public.send_turn(uuid) from public, anon;
revoke all on function public.claim_timeout(uuid) from public, anon;
revoke all on function public.end_room(uuid, text) from public, anon;
revoke all on function public.relax(uuid) from public, anon;
revoke all on function public.room_state(uuid) from public, anon;
grant execute on function public.create_room(text) to authenticated;
grant execute on function public.join_room(text, text) to authenticated;
grant execute on function public.send_turn(uuid) to authenticated;
grant execute on function public.claim_timeout(uuid) to authenticated;
grant execute on function public.end_room(uuid, text) to authenticated;
grant execute on function public.relax(uuid) to authenticated;
grant execute on function public.room_state(uuid) to authenticated;
