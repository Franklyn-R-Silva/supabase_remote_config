-- supabase_remote_config: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right. It runs in one
-- transaction: a failure leaves nothing half-installed, and no one can use
-- the new tables before they are locked down.
--
-- Parameters, conditions and conditional values live in the three tables
-- below, edited in Supabase Studio. anon and authenticated cannot read or
-- write them: the app calls remote_config_fetch(context), which evaluates the
-- conditions here and returns only the resolved values, so targeting rules
-- never reach the device. service_role (server code with the secret key) can
-- read and write them, and fetch.
--
-- How to use:
--   insert into remote_config_parameters (key, value_type, default_value, description)
--   values ('welcome_text', 'string', '"Hello"', 'Home screen title');
--   insert into remote_config_conditions (name, priority, rule)
--   values ('ios', 10, '{"platform": {"in": ["ios"]}}');
--   insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
--   values ('welcome_text', 'ios', 'string', '"Hello, iPhone"');
--
--   select remote_config_fetch('{"platform": "ios"}');
--   -- {"values": {"welcome_text": "Hello, iPhone"}}
--
-- Value types: 'string', 'number', 'boolean' (the jsonb of that type) and
-- 'json' (an object or an array).
--
-- A rule is a jsonb object with exactly one key:
--   {"all": [rule, ...]}           every rule matches (an empty list matches)
--   {"any": [rule, ...]}           at least one rule matches
--   {"platform": {"in": [...]}}    the context's "platform" is one of the strings
-- Anything else is false: a rule this version does not know never matches.
-- So is a rule inside more than 32 nested all/any: an over-deep rule makes
-- only its own condition false, instead of failing the whole fetch.
--
-- Live updates: where the realtime schema exists (Supabase projects have it),
-- every statement that changes one of these tables sends an empty private
-- broadcast, event 'changed' on topic 'remote_config'. Apps that listen fetch
-- again; no config travels over the socket. Clients can receive on that topic
-- and cannot send on it, so no one can fake the signal.

begin;

-- =============================================================================
-- Tables
-- =============================================================================

create table if not exists public.remote_config_parameters (
  key           text primary key,
  value_type    text not null check (value_type in ('string', 'number', 'boolean', 'json')),
  default_value jsonb not null,
  description   text not null default '',
  -- The target of the conditional values' foreign key.
  unique (key, value_type),
  check (jsonb_typeof(default_value) = value_type
         or (value_type = 'json' and jsonb_typeof(default_value) in ('object', 'array')))
);

-- Higher priority wins when several conditions match. Unique, so the order is
-- never a tie, and checked at the end of each statement, not row by row, so
-- one update can shift or swap priorities.
create table if not exists public.remote_config_conditions (
  name     text primary key,
  priority integer not null unique deferrable initially immediate,
  rule     jsonb not null
);

-- Installs from before it was deferrable keep their constraint above.
do $$
begin
  if exists (select from pg_constraint
              where conrelid = 'public.remote_config_conditions'::regclass
                and conname = 'remote_config_conditions_priority_key'
                and not condeferrable) then
    alter table public.remote_config_conditions
      drop constraint remote_config_conditions_priority_key,
      add constraint remote_config_conditions_priority_key unique (priority) deferrable initially immediate;
  end if;
end
$$;

-- value_type repeats the parameter's type so a plain check can see it. The
-- foreign key keeps the two equal, and cascades a type change of the
-- parameter here, where the check then refuses it if a value no longer fits.
create table if not exists public.remote_config_conditional_values (
  parameter_key  text not null,
  condition_name text not null
                 references public.remote_config_conditions (name) on update cascade on delete cascade,
  value_type     text not null,
  value          jsonb not null,
  primary key (parameter_key, condition_name),
  foreign key (parameter_key, value_type)
    references public.remote_config_parameters (key, value_type) on update cascade on delete cascade,
  check (jsonb_typeof(value) = value_type
         or (value_type = 'json' and jsonb_typeof(value) in ('object', 'array')))
);

-- No policies on purpose: only remote_config_fetch reads these tables.
alter table public.remote_config_parameters enable row level security;
alter table public.remote_config_conditions enable row level security;
alter table public.remote_config_conditional_values enable row level security;
revoke all on table public.remote_config_parameters from public, anon, authenticated;
revoke all on table public.remote_config_conditions from public, anon, authenticated;
revoke all on table public.remote_config_conditional_values from public, anon, authenticated;
-- Newer Supabase projects grant nothing on new tables by default.
grant select, insert, update, delete
  on table public.remote_config_parameters, public.remote_config_conditions, public.remote_config_conditional_values
  to service_role;

-- =============================================================================
-- Rules
-- =============================================================================

-- Fails closed: a malformed rule, one with an operator not listed in the
-- header, or one nested too deep, is false. p_depth counts the all/any around
-- p_rule; callers leave it out.
--
-- Installs from before p_depth have a (jsonb, jsonb) version, which would
-- make every two-argument call ambiguous.
drop function if exists public.remote_config_rule_matches(jsonb, jsonb);
create or replace function public.remote_config_rule_matches(p_rule jsonb, p_context jsonb, p_depth integer default 0)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_op  text;
  v_arg jsonb;
begin
  -- Before any recursion: a deep enough rule would exceed the stack depth.
  if p_depth > 32
     or jsonb_typeof(p_rule) is distinct from 'object'
     or (select count(*) from jsonb_object_keys(p_rule)) <> 1 then
    return false;
  end if;
  select key, value into v_op, v_arg from jsonb_each(p_rule);

  if v_op in ('all', 'any') then
    if jsonb_typeof(v_arg) is distinct from 'array' then
      return false;
    end if;
    return (select case v_op when 'all' then coalesce(bool_and(m), true) else coalesce(bool_or(m), false) end
              from (select public.remote_config_rule_matches(r, p_context, p_depth + 1) as m
                      from jsonb_array_elements(v_arg) r) s);
  end if;

  if v_op = 'platform' then
    return v_arg = jsonb_build_object('in', v_arg -> 'in')
       and jsonb_typeof(v_arg -> 'in') = 'array'
       and coalesce((v_arg -> 'in') ? (p_context ->> 'platform'), false);
  end if;

  return false;
end;
$$;

-- =============================================================================
-- Fetch
-- =============================================================================

-- {"values": {key: value, ...}} for every parameter: the value of the
-- highest-priority matching condition that has one, else the default
-- ({"values": {}} without parameters). The map is wrapped so fields added
-- next to "values" later never collide with a parameter key.
create or replace function public.remote_config_fetch(p_context jsonb default '{}')
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  -- Materialized: each condition is evaluated once, not once per parameter.
  with matched as materialized (
    select c.name, c.priority
      from public.remote_config_conditions c
     where public.remote_config_rule_matches(c.rule, p_context)
  )
  select jsonb_build_object('values', coalesce(jsonb_object_agg(p.key, coalesce(
           (select v.value
              from public.remote_config_conditional_values v
              join matched m on m.name = v.condition_name
             where v.parameter_key = p.key
             order by m.priority desc
             limit 1),
           p.default_value)), '{}'))
    from public.remote_config_parameters p;
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Supabase grants execute on new functions to anon and authenticated by
-- default, so revoking from public alone is not enough.
revoke all on function public.remote_config_rule_matches(jsonb, jsonb, integer) from public, anon, authenticated;
revoke all on function public.remote_config_fetch(jsonb) from public, anon, authenticated;

-- service_role by name too: without default grants, the revoke from public
-- takes away its only one.
grant execute on function public.remote_config_fetch(jsonb) to anon, authenticated, service_role;

-- =============================================================================
-- Live updates
-- =============================================================================

-- Only where Supabase Realtime is installed: plain Postgres has no realtime
-- schema. Run this script again after enabling it.
do $install$
declare
  v_table text;
begin
  if to_regclass('realtime.messages') is null then
    return;
  end if;

  -- security definer, so the signal does not depend on what the writer may do
  -- in the realtime schema. Statement level: a bulk edit sends one message.
  create or replace function public.remote_config_notify_changed()
  returns trigger
  language plpgsql
  security definer
  set search_path = ''
  as $fn$
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'remote_config', true);
    return null;
  end;
  $fn$;
  revoke all on function public.remote_config_notify_changed() from public, anon, authenticated;

  -- Never a table that apps write to, such as assignments or exposures: each
  -- of their rows would make every device fetch again.
  foreach v_table in array array['remote_config_parameters', 'remote_config_conditions',
                                 'remote_config_conditional_values', 'remote_config_user_lists'] loop
    if to_regclass('public.' || v_table) is not null then
      execute format('drop trigger if exists remote_config_changed on public.%I', v_table);
      execute format('create trigger remote_config_changed
                        after insert or update or delete or truncate on public.%I
                        for each statement execute function public.remote_config_notify_changed()', v_table);
    end if;
  end loop;

  -- Realtime Authorization: a private channel joins only if a policy lets
  -- the role select on its topic. No insert policy, so clients cannot send.
  drop policy if exists "remote_config: clients receive changes" on realtime.messages;
  create policy "remote_config: clients receive changes"
    on realtime.messages for select to anon, authenticated
    using ((select realtime.topic()) = 'remote_config' and realtime.messages.extension = 'broadcast');
end
$install$;

commit;
