-- Tests for supabase/remote_config.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- default_grants on, then off. The first part stands in for what a Supabase
-- project already has; it is not part of what users install.

set client_min_messages = warning;
\echo '== default grants:' :default_grants

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

-- Roles belong to the cluster: the second pass finds them already there.
select not exists (select from pg_roles where rolname = 'anon') as create_roles \gset
\if :create_roles
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
\endif

-- What an older Supabase project grants on new objects in public, so the
-- script's revokes are really exercised. New projects grant nothing, so the
-- pass without them exercises the script's own grants.
\if :default_grants
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
\endif

-- auth.uid() as Supabase has it: the "sub" of the request's JWT claims, which
-- PostgREST sets for the request. Unset or empty claims are no user.
create schema if not exists auth;
select not exists (select from pg_proc where pronamespace = 'auth'::regnamespace and proname = 'uid') as create_uid \gset
\if :create_uid
create function auth.uid() returns uuid language sql stable as $$
  select (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$$;
\endif

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- Acts as p_role until the transaction ends.
create function test.act_as(p_role text) returns void language sql as $$
  select set_config('role', p_role, true)
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- {"platform": {"in": ["android"]}} inside p_levels nested all.
create function test.nested_rule(p_levels integer) returns jsonb language sql as $$
  select (repeat('{"all": [', p_levels) || '{"platform": {"in": ["android"]}}' || repeat(']}', p_levels))::jsonb
$$;

-- The config version now, remembered as p_name (plpgsql: the tables do not
-- exist yet), and read back by marked. Session settings, so that do blocks
-- can use what an earlier statement saw.
create function test.mark(p_name text) returns void language plpgsql as $$
begin
  perform set_config('test.' || p_name, (select version::text from public.remote_config_settings), false);
end
$$;
create function test.marked(p_name text) returns bigint language sql as $$
  select current_setting('test.' || p_name)::bigint
$$;

-- Every row of the four tables, in a fixed order.
create function test.snapshot() returns jsonb language plpgsql as $$
begin
  return jsonb_build_object(
    'parameters', (select jsonb_agg(to_jsonb(p) order by key) from public.remote_config_parameters p),
    'conditions', (select jsonb_agg(to_jsonb(c) order by name) from public.remote_config_conditions c),
    'values', (select jsonb_agg(to_jsonb(v) order by parameter_key, condition_name)
                 from public.remote_config_conditional_values v),
    'user_lists', (select jsonb_agg(to_jsonb(u) order by list, user_id) from public.remote_config_user_lists u));
end
$$;

-- Sets the claims of the request's JWT until the transaction ends, like
-- PostgREST does: {"sub": "<user id>"}, or none with null.
create function test.jwt(p_claims jsonb) returns void language sql as $$
  select set_config('request.jwt.claims', coalesce(p_claims::text, ''), true)
$$;

-- p_cases is [[rule, context, matches], ...]: fails on the first case where
-- remote_config_rule_matches(rule, context) is not what it says.
create procedure test.rules(p_cases jsonb) language plpgsql as $$
declare
  c jsonb;
begin
  for c in select * from jsonb_array_elements(p_cases) loop
    if public.remote_config_rule_matches(c -> 0, c -> 1) is distinct from (c ->> 2)::boolean then
      raise exception 'rule % with context % should give %', c -> 0, c -> 1, c ->> 2;
    end if;
  end loop;
end
$$;

-- Records a table of one's own the way the header says: both triggers.
create procedure test.record(p_table text) language plpgsql as $$
begin
  execute format('create trigger remote_config_lock before insert or update or delete on public.%I
                    for each statement execute function public.remote_config_record_history()', p_table);
  execute format('create trigger remote_config_history after insert or update or delete on public.%I
                    for each row execute function public.remote_config_record_history()', p_table);
end
$$;

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then again over what an older install left'
\ir ../remote_config.sql

-- Without the realtime schema, as on plain Postgres, nothing about live
-- updates is installed.
do $$
begin
  assert to_regclass('realtime.messages') is null, 'the test starts without realtime';
  assert to_regprocedure('public.remote_config_notify_changed()') is null, 'no trigger function without realtime';
  assert not exists (select from pg_trigger where tgname = 'remote_config_changed'), 'no triggers without realtime';
end
$$;

\echo '== the header shows the answer of fetch the way jsonb prints it'
-- Read from the copy tool/test_sql.sh puts in the container.
do $$
declare
  v_example text := substring(pg_read_file('/work/remote_config.sql') from '-- (\{"values": [^\n]*\})\n');
begin
  assert v_example is not null, 'the header has an example of the answer';
  assert v_example = v_example::jsonb::text, format('jsonb prints it as %s', v_example::jsonb::text);
end
$$;

\echo '== an older Realtime has messages and topic() but not send: live updates stay off, and the config can be written'
create schema realtime;
create table realtime.messages (
  id        bigint generated always as identity primary key,
  topic     text not null,
  extension text not null,
  payload   jsonb,
  event     text,
  private   boolean not null default false
);
create function realtime.topic() returns text language sql stable as $$
  select nullif(current_setting('realtime.topic', true), '')
$$;
\ir ../remote_config.sql
-- Rolled back, so that the versions below stay what they are.
begin;
insert into public.remote_config_parameters (key, value_type, default_value) values ('no_send', 'string', '"a"');
update public.remote_config_parameters set description = 'd' where key = 'no_send';
delete from public.remote_config_parameters where key = 'no_send';
rollback;
do $$
begin
  assert to_regprocedure('public.remote_config_notify_changed()') is null, 'no trigger function without realtime.send';
  assert not exists (select from pg_trigger where tgname = 'remote_config_changed'), 'no triggers without realtime.send';
  assert not exists (select from pg_policies where schemaname = 'realtime'), 'no policy without realtime.send';
end
$$;
drop schema realtime cascade;

-- Supabase's realtime schema, cut down to what the script touches. Like
-- there, anon and authenticated hold every privilege on messages and RLS is
-- on, so only the policies decide; service_role holds none, so a write by it
-- only sends the signal because the trigger function is security definer.
create schema realtime;
grant usage on schema realtime to anon, authenticated, service_role;
create table realtime.messages (
  id        bigint generated always as identity primary key,
  topic     text not null,
  extension text not null,
  payload   jsonb,
  event     text,
  private   boolean not null default false
);
alter table realtime.messages enable row level security;
grant all on realtime.messages to anon, authenticated;
-- The topic the channel joined, which Realtime sets on the connection.
create function realtime.topic() returns text language sql stable as $$
  select nullif(current_setting('realtime.topic', true), '')
$$;
create function realtime.send(payload jsonb, event text, topic text, private boolean default true)
  returns void language sql as $$
  insert into realtime.messages (topic, extension, payload, event, private)
  values (topic, 'broadcast', payload, event, private)
$$;
-- pg_cron's schema, cut down to what the script touches: its jobs, and schedule
-- and unschedule. schedule only inserts, so a script that ran twice without
-- replacing its job would leave two.
create schema cron;
create table cron.job (
  jobid    bigint generated always as identity primary key,
  schedule text not null,
  command  text not null,
  jobname  text
);
create function cron.schedule(job_name text, schedule text, command text) returns bigint language sql as $$
  insert into cron.job (jobname, schedule, command) values (job_name, schedule, command) returning jobid
$$;
create function cron.unschedule(job_id bigint) returns boolean language sql as $$
  delete from cron.job where jobid = job_id returning true
$$;
-- The rule function before p_depth, the priority constraint before it was
-- deferrable, and no check on the rule, with a rule that check would refuse.
create function public.remote_config_rule_matches(p_rule jsonb, p_context jsonb) returns boolean
  language sql as 'select false';
alter table public.remote_config_conditions
  drop constraint remote_config_conditions_priority_key,
  add constraint remote_config_conditions_priority_key unique (priority),
  drop constraint remote_config_conditions_rule_valid;
insert into public.remote_config_conditions (name, priority, rule) values ('legacy', 1, '{"region": {"in": ["BR"]}}');
-- Before experiments: no such column, and a parameter in the history without it.
alter table public.remote_config_parameters drop column experiment;
alter table public.remote_config_settings drop column exposures_keep_days;
insert into public.remote_config_history (version, table_name, operation, old_row, new_row, changed_by) values
  (0, 'remote_config_parameters', 'UPDATE',
   '{"key": "old", "value_type": "string", "default_value": "a", "description": ""}',
   '{"key": "old", "value_type": "string", "default_value": "b", "description": ""}', 'legacy');

\echo '== a rule this version refuses stops the script and installs nothing (the errors below are expected)'
\set ON_ERROR_STOP off
\ir ../remote_config.sql
\set ON_ERROR_STOP on
do $$
begin
  assert exists (select from pg_proc where proname = 'remote_config_rule_matches' and pronargs = 2),
         'rolled back: the old rule function is still there';
  assert not exists (select from pg_constraint where conname = 'remote_config_conditions_rule_valid'),
         'rolled back: no check yet';
  assert (select count(*) from public.remote_config_conditions) = 1, 'the condition is still there';
end
$$;
delete from public.remote_config_conditions where name = 'legacy';
\ir ../remote_config.sql
-- Once more, now that realtime and the policy are there.
\ir ../remote_config.sql

-- The history of a parameter from before experiments has no experiment key.
-- Rollback leaves that column out, so it takes its default, and the history
-- stays as it was. Undone with the transaction.
begin;
do $$
begin
  assert (select not old_row ? 'experiment' and not new_row ? 'experiment'
            from public.remote_config_history where changed_by = 'legacy'),
         'a parameter recorded before experiments stays as recorded';
  perform public.remote_config_rollback(-1);
  assert (select default_value = '"a"' and not experiment from public.remote_config_parameters where key = 'old'),
         'rolled back across the experiment column, which takes its default';
end
$$;
rollback;

do $$
begin
  delete from public.remote_config_history where changed_by = 'legacy';

  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'remote\_config\_%') = 13,
         'thirteen functions, no duplicates';
  assert public.remote_config_user_groups('anyone') = '{}', 'no groups until the app says so';
  assert (select count(*) from cron.job) = 1 and exists (select from cron.job
           where jobname = 'remote_config_prune_exposures' and command = 'select public.remote_config_prune_exposures()'),
         'one daily job, however often the script runs';
  assert (select exposures_keep_days from public.remote_config_settings) = 90,
         'an install from before exposures keeps them 90 days';
  assert (select bool_and(relrowsecurity) from pg_class
           where oid in ('public.remote_config_parameters'::regclass,
                         'public.remote_config_conditions'::regclass,
                         'public.remote_config_conditional_values'::regclass,
                         'public.remote_config_user_lists'::regclass,
                         'public.remote_config_settings'::regclass,
                         'public.remote_config_history'::regclass,
                         'public.remote_config_exposures'::regclass)),
         'RLS on every table';
  assert (select count(*) from pg_policies where tablename like 'remote\_config\_%') = 0,
         'no policies';
  assert (select count(*) from pg_trigger where tgname = 'remote_config_history' and not tgisinternal) = 4,
         'one history trigger on each config table, no duplicates';
  -- 30: before, for each statement, on insert, update and delete.
  assert (select count(*) from pg_trigger where tgname = 'remote_config_lock' and not tgisinternal and tgtype = 30) = 4,
         'one lock trigger on each config table, before any row is locked, no duplicates';
  assert exists (select from pg_constraint where conname = 'remote_config_conditions_rule_valid'),
         'the rule check is installed';
  assert (select provolatile from pg_proc where proname = 'remote_config_rule_matches') = 's',
         'the rule function reads the clock and the JWT: stable, not immutable';
  assert (select count(*) from pg_policies where schemaname = 'realtime' and tablename = 'messages') = 1,
         'one policy on realtime.messages, however often the script runs';
  -- Version 2: the legacy condition above went in, then out.
  assert public.remote_config_fetch() = '{"values": {}, "version": 2, "next_change_at": null, "experiments": []}',
         'no parameters yet: an empty values object, and the version of the last change';
  assert (select count(*) from public.remote_config_settings where history_keep = 100) = 1, 'one settings row, keeping 100';
end
$$;

-- =============================================================================
-- Data
-- =============================================================================

insert into public.remote_config_parameters (key, value_type, default_value, description) values
  ('welcome_text', 'string',  '"Hello"',           'Home screen title'),
  ('max_items',    'number',  '10',                'Items per page'),
  ('new_ui',       'boolean', 'false',             'The redesigned home'),
  ('theme',        'json',    '{"color": "blue"}', 'Colors');

insert into public.remote_config_conditions (name, priority, rule) values
  ('android', 10, '{"platform": {"in": ["android"]}}'),
  ('mobile',   5, '{"any": [{"platform": {"in": ["android"]}}, {"platform": {"in": ["ios"]}}]}'),
  -- The highest priority, on a context value the client may leave out.
  ('v2',      20, '{"app_version": {">=": "2.0.0"}}');

insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('welcome_text', 'android', 'string',  '"Hello, Android"'),
  ('welcome_text', 'mobile',  'string',  '"Hello, mobile"'),
  ('welcome_text', 'v2',      'string',  '"Hello, v2"'),
  ('max_items',    'mobile',  'number',  '20'),
  ('new_ui',       'v2',      'boolean', 'true');

-- =============================================================================
-- Fetch
-- =============================================================================

\echo '== nothing matches: every parameter gets its default'
do $$
declare
  v_defaults jsonb := '{"welcome_text": "Hello", "max_items": 10, "new_ui": false, "theme": {"color": "blue"}}';
begin
  assert public.remote_config_fetch('{"platform": "web"}') -> 'values' = v_defaults, 'web gets the defaults';
  assert public.remote_config_fetch() -> 'values' = v_defaults, 'no context gets the defaults';
  assert public.remote_config_fetch(null) -> 'values' = v_defaults, 'a null context gets the defaults';
  assert public.remote_config_fetch('"android"') -> 'values' = v_defaults, 'a context that is not an object gets the defaults';
  assert public.remote_config_fetch('{"platform": "Android"}') -> 'values' = v_defaults, 'platforms are compared exactly';
end
$$;

\echo '== the highest-priority matching condition with a value wins'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values'
           = '{"welcome_text": "Hello, Android", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}',
         'android: its own condition beats mobile, and mobile still gives max_items';
  assert public.remote_config_fetch('{"platform": "ios"}') -> 'values'
           = '{"welcome_text": "Hello, mobile", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}',
         'ios matches mobile only';

  -- A swap: priority is unique at the end of the statement, not row by row.
  update public.remote_config_conditions set priority = case name when 'android' then 5 else 10 end
   where name in ('android', 'mobile');
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, mobile',
         'swapped below mobile, android loses to it';
  update public.remote_config_conditions set priority = case name when 'android' then 10 else 5 end
   where name in ('android', 'mobile');
  perform test.expect_error($q$update public.remote_config_conditions set priority = 5 where name = 'android'$q$, '23505');
end
$$;

\echo '== a condition on the app version wins when it matches, and only then'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android", "app_version": "2.10.0"}') -> 'values'
           = '{"welcome_text": "Hello, v2", "max_items": 20, "new_ui": true, "theme": {"color": "blue"}}',
         '2.10.0 is above 2.0.0, and v2 beats android';
  assert public.remote_config_fetch('{"platform": "android", "app_version": "1.9.9"}') -> 'values' -> 'new_ui' = 'false',
         '1.9.9 is below: new_ui keeps its default';
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values' -> 'new_ui' = 'false',
         'no version: new_ui keeps its default';
  assert public.remote_config_fetch('{"platform": "android", "app_version": 3}') -> 'values' -> 'new_ui' = 'false',
         'a version that is not a string never matches';
end
$$;

-- =============================================================================
-- Rules
-- =============================================================================

\echo '== rules: all, any, platform in, and everything else is false'
do $$
declare
  v_ctx     jsonb := '{"platform": "android"}';
  v_android jsonb := '{"platform": {"in": ["android"]}}';
  v_ios     jsonb := '{"platform": {"in": ["ios"]}}';
  v_unknown jsonb := '{"region": {"in": ["BR"]}}';
begin
  assert public.remote_config_rule_matches(v_android, v_ctx), 'platform in';
  assert not public.remote_config_rule_matches(v_ios, v_ctx), 'platform not in';
  assert public.remote_config_rule_matches('{"platform": {"in": ["ios", "android"]}}', v_ctx), 'one of several';

  assert public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_android)), v_ctx),
         'all, every one matches';
  assert not public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_ios)), v_ctx),
         'all, one does not';
  assert public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_ios, v_android)), v_ctx),
         'any, one matches';
  assert not public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_ios, v_ios)), v_ctx),
         'any, none does';
  assert public.remote_config_rule_matches('{"all": []}', v_ctx), 'an empty all matches';
  assert not public.remote_config_rule_matches('{"any": []}', v_ctx), 'an empty any does not';
  assert public.remote_config_rule_matches(
           jsonb_build_object('all', jsonb_build_array(jsonb_build_object('any', jsonb_build_array(v_ios, v_android)))), v_ctx),
         'nested';

  -- Fails closed.
  assert not public.remote_config_rule_matches(v_unknown, v_ctx), 'an unknown operator';
  assert not public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_unknown)), v_ctx),
         'an unknown operator inside all';
  assert public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_unknown, v_android)), v_ctx),
         'an unknown operator inside any is one false branch';
  assert not public.remote_config_rule_matches('{"platform": {"not_in": ["ios"]}}', v_ctx), 'an unknown comparison';
  assert not public.remote_config_rule_matches('{"platform": {"in": ["android"], "x": 1}}', v_ctx), 'an extra comparison';
  assert not public.remote_config_rule_matches('{"platform": {"in": ["android"]}, "x": 1}', v_ctx), 'two operators';
  assert not public.remote_config_rule_matches('{"platform": {"in": "android"}}', v_ctx), 'in a string';
  assert not public.remote_config_rule_matches('{"platform": {"in": {"android": 1}}}', v_ctx), 'in an object';
  assert not public.remote_config_rule_matches('{"platform": ["android"]}', v_ctx), 'platform without in';
  assert not public.remote_config_rule_matches('{"all": {"platform": {"in": ["android"]}}}', v_ctx), 'all of an object';
  assert not public.remote_config_rule_matches('{}', v_ctx), 'an empty object';
  assert not public.remote_config_rule_matches('[]', v_ctx), 'an array';
  assert not public.remote_config_rule_matches('"android"', v_ctx), 'a string';
  assert not public.remote_config_rule_matches('null', v_ctx), 'json null';
  assert not public.remote_config_rule_matches(null, v_ctx), 'sql null';
  assert not public.remote_config_rule_matches(v_android, '{}'), 'no platform in the context';
  assert not public.remote_config_rule_matches(v_android, null), 'no context';
end
$$;

\echo '== a rule nested too deep is false, and the check refuses it'
do $$
declare
  v_ctx jsonb := '{"platform": "android"}';
begin
  assert public.remote_config_rule_matches(test.nested_rule(32), v_ctx), '32 levels';
  assert not public.remote_config_rule_matches(test.nested_rule(33), v_ctx), '33 levels';
  assert not public.remote_config_rule_matches(test.nested_rule(1000), v_ctx), '1000 levels, no stack overflow';
  assert public.remote_config_rule_valid(test.nested_rule(32)), '32 levels are valid';
  assert not public.remote_config_rule_valid(test.nested_rule(33)), '33 levels are not';
  assert not public.remote_config_rule_valid(test.nested_rule(1000)), '1000 levels, no stack overflow';

  insert into public.remote_config_conditions (name, priority, rule) values ('deep', 30, test.nested_rule(32));
  delete from public.remote_config_conditions where name = 'deep';
  perform test.expect_error(format($q$insert into public.remote_config_conditions (name, priority, rule)
                                      values ('deep', 30, %L)$q$, test.nested_rule(33)), '23514');
  perform test.expect_error(format($q$insert into public.remote_config_conditions (name, priority, rule)
                                      values ('deep', 30, %L)$q$, test.nested_rule(1000)), '23514');
end
$$;

\echo '== platform: a context value that is not a string never matches, and an in list holds strings only'
call test.rules($j$[
  [{"platform": {"in": ["1"]}},           {"platform": 1},        false],
  [{"platform": {"in": ["true"]}},        {"platform": true},     false],
  [{"platform": {"in": ["null"]}},        {"platform": null},     false],
  [{"platform": {"in": ["[\"ios\"]"]}},   {"platform": ["ios"]},  false],
  [{"platform": {"in": [1]}},             {"platform": 1},        false],
  [{"platform": {"in": [1]}},             {"platform": "1"},      false],
  [{"platform": {"in": ["ios", null]}},   {"platform": "ios"},    false],
  [{"platform": {"in": ["ios", 1]}},      {"platform": "ios"},    false]
]$j$);

\echo '== app_version: numbers part by part'
call test.rules($j$[
  [{"app_version": {">=": "2.3.0"}}, {"app_version": "2.3.0"},  true],
  [{"app_version": {">=": "2.3.0"}}, {"app_version": "2.3.1"},  true],
  [{"app_version": {">=": "2.3.0"}}, {"app_version": "2.2.9"},  false],
  [{"app_version": {">":  "2.3.0"}}, {"app_version": "2.3.0"},  false],
  [{"app_version": {">":  "2.3.0"}}, {"app_version": "2.3.1"},  true],
  [{"app_version": {"<=": "2.3.0"}}, {"app_version": "2.3.0"},  true],
  [{"app_version": {"<=": "2.3.0"}}, {"app_version": "2.3.1"},  false],
  [{"app_version": {"<":  "2.3.0"}}, {"app_version": "2.3.0"},  false],
  [{"app_version": {"<":  "2.3.0"}}, {"app_version": "2.2.9"},  true],
  [{"app_version": {"=":  "2.3.0"}}, {"app_version": "2.3.0"},  true],
  [{"app_version": {"=":  "2.3.0"}}, {"app_version": "2.3.1"},  false],
  [{"app_version": {"!=": "2.3.0"}}, {"app_version": "2.3.0"},  false],
  [{"app_version": {"!=": "2.3.0"}}, {"app_version": "2.3.1"},  true],

  [{"app_version": {">": "2.9.0"}},  {"app_version": "2.10.0"}, true],
  [{"app_version": {">": "2.10.0"}}, {"app_version": "2.9.0"},  false],
  [{"app_version": {"<": "10.0.0"}}, {"app_version": "9.9.9"},  true],

  [{"app_version": {"=": "2.3.0"}},  {"app_version": "2.3"},    true],
  [{"app_version": {"=": "2.3"}},    {"app_version": "2.3.0"},  true],
  [{"app_version": {">=": "2.0.0"}}, {"app_version": "2"},      true],
  [{"app_version": {"<": "2.3.1"}},  {"app_version": "2.3"},    true],
  [{"app_version": {">": "2.3.0"}},  {"app_version": "2.3.0.1"}, true],
  [{"app_version": {"=": "2.3.0"}},  {"app_version": "2.3.0.0"}, true],

  [{"app_version": {"=": "2.3.0"}},  {"app_version": "2.3.0-beta.1"}, true],
  [{"app_version": {"=": "2.3.0"}},  {"app_version": "2.3.0+45"},     true],
  [{"app_version": {"=": "2.3.0-rc.1"}}, {"app_version": "2.3.0"},    true],
  [{"app_version": {"<": "2.3.0"}},  {"app_version": "2.3.0-beta.1"}, false],

  [{"app_version": {">=": "0.0.0"}}, {"app_version": ""},          false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "abc"},       false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "v2.3.0"},    false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "2.x"},       false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "2..3"},      false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": ".2"},        false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "2."},        false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "2.3.0.0.1"}, false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "1234567890.0"}, false],
  [{"app_version": {"!=": "2.3.0"}}, {"app_version": "abc"},       false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": " 2.3.0"},    false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": "2.3.0\n"},   false],

  [{"app_version": {">=": "0.0.0"}}, {"app_version": 2},           false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": 2.3},         false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": true},        false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": null},        false],
  [{"app_version": {">=": "0.0.0"}}, {"app_version": ["2.3.0"]},   false],
  [{"app_version": {">=": "0.0.0"}}, {"platform": "ios"},          false],
  [{"app_version": {">=": "0.0.0"}}, {},                           false],
  [{"app_version": {">=": "0.0.0"}}, null,                         false],

  [{"app_version": {">=": "x"}},               {"app_version": "2.3.0"}, false],
  [{"app_version": {">=": ""}},                {"app_version": "2.3.0"}, false],
  [{"app_version": {">=": 2}},                 {"app_version": "2.3.0"}, false],
  [{"app_version": {">=": ["2.0.0"]}},         {"app_version": "2.3.0"}, false],
  [{"app_version": {">=": null}},              {"app_version": "2.3.0"}, false],
  [{"app_version": {"~": "2.3.0"}},            {"app_version": "2.3.0"}, false],
  [{"app_version": {"in": ["2.3.0"]}},         {"app_version": "2.3.0"}, false],
  [{"app_version": {">=": "2.0.0", "<": "3.0.0"}}, {"app_version": "2.3.0"}, false],
  [{"app_version": {}},                        {"app_version": "2.3.0"}, false],
  [{"app_version": ">=2.3.0"},                 {"app_version": "2.3.0"}, false],
  [{"app_version": "2.3.0"},                   {"app_version": "2.3.0"}, false],
  [{"app_version": [">=", "2.3.0"]},           {"app_version": "2.3.0"}, false]
]$j$);

\echo '== locale: the full tag or its language, case ignored'
call test.rules($j$[
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "pt-BR"}, true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "pt-br"}, true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "PT-BR"}, true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "en"},    true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "en-US"}, true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "EN-gb"}, true],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "pt"},    false],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "pt-PT"}, false],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "es"},    false],
  [{"locale": {"in": ["pt-BR", "en"]}}, {"locale": "english"}, false],
  [{"locale": {"in": ["pt"]}},          {"locale": "pt-BR"}, true],
  [{"locale": {"in": ["PT"]}},          {"locale": "pt-BR"}, true],
  [{"locale": {"in": ["zh-Hant"]}},     {"locale": "zh-Hant-TW"}, false],
  [{"locale": {"in": ["zh"]}},          {"locale": "zh-Hant-TW"}, true],

  [{"locale": {"in": ["en"]}}, {"locale": 1},          false],
  [{"locale": {"in": ["en"]}}, {"locale": true},       false],
  [{"locale": {"in": ["en"]}}, {"locale": null},       false],
  [{"locale": {"in": ["en"]}}, {"locale": ["en"]},     false],
  [{"locale": {"in": ["en"]}}, {"locale": {"en": 1}},  false],
  [{"locale": {"in": ["en"]}}, {"platform": "ios"},    false],
  [{"locale": {"in": ["en"]}}, {},                     false],
  [{"locale": {"in": ["en"]}}, null,                   false],

  [{"locale": {"in": [1]}},            {"locale": "en"}, false],
  [{"locale": {"in": ["en", null]}},   {"locale": "en"}, false],
  [{"locale": {"in": "en"}},           {"locale": "en"}, false],
  [{"locale": ["en"]},                 {"locale": "en"}, false],
  [{"locale": {"not_in": ["en"]}},     {"locale": "en"}, false],
  [{"locale": {"in": ["en"], "x": 1}}, {"locale": "en"}, false]
]$j$);

\echo '== country: the region of the locale, case ignored'
call test.rules($j$[
  [{"country": {"in": ["BR"]}},       {"locale": "pt-BR"},      true],
  [{"country": {"in": ["BR"]}},       {"locale": "pt-br"},      true],
  [{"country": {"in": ["br"]}},       {"locale": "pt-BR"},      true],
  [{"country": {"in": ["PT", "BR"]}}, {"locale": "pt-BR"},      true],
  [{"country": {"in": ["BR"]}},       {"locale": "en-BR"},      true],
  [{"country": {"in": ["TW"]}},       {"locale": "zh-Hant-TW"}, true],
  [{"country": {"in": ["RS"]}},       {"locale": "sr-Latn-RS"}, true],
  [{"country": {"in": ["PH"]}},       {"locale": "fil-PH"},     true],
  [{"country": {"in": ["US"]}},       {"locale": "en-US-x-twain"}, true],
  [{"country": {"in": ["BR"]}},       {"locale": "pt-PT"},      false],
  [{"country": {"in": ["BR"]}},       {"locale": "pt"},         false],
  [{"country": {"in": ["BR"]}},       {"locale": "en"},         false],
  [{"country": {"in": ["PT"]}},       {"locale": "pt"},         false],
  [{"country": {"in": ["419"]}},      {"locale": "es-419"},     false],
  [{"country": {"in": ["BR"]}},       {"locale": ""},           false],

  [{"country": {"in": ["BR"]}}, {"locale": 1},            false],
  [{"country": {"in": ["BR"]}}, {"locale": null},         false],
  [{"country": {"in": ["BR"]}}, {"locale": ["pt-BR"]},    false],
  [{"country": {"in": ["BR"]}}, {"country": "BR"},        false],
  [{"country": {"in": ["BR"]}}, {"platform": "ios"},      false],
  [{"country": {"in": ["BR"]}}, {},                       false],
  [{"country": {"in": ["BR"]}}, null,                     false],

  [{"country": {"in": [1]}},            {"locale": "pt-BR"}, false],
  [{"country": {"in": ["BR", null]}},   {"locale": "pt-BR"}, false],
  [{"country": {"in": "BR"}},           {"locale": "pt-BR"}, false],
  [{"country": "BR"},                   {"locale": "pt-BR"}, false],
  [{"country": {"in": ["BR"], "x": 1}}, {"locale": "pt-BR"}, false]
]$j$);

\echo '== time: after is included, before is not, and either may be left out'
call test.rules($j$[
  [{"time": {"after": "2000-01-01T00:00:00Z"}},                          {}, true],
  [{"time": {"after": "2999-01-01T00:00:00Z"}},                          {}, false],
  [{"time": {"before": "2999-01-01T00:00:00Z"}},                         {}, true],
  [{"time": {"before": "2000-01-01T00:00:00Z"}},                         {}, false],
  [{"time": {"after": "2000-01-01T00:00:00Z", "before": "2999-01-01T00:00:00Z"}}, {}, true],
  [{"time": {"after": "2000-01-01T00:00:00Z", "before": "2001-01-01T00:00:00Z"}}, {}, false],
  [{"time": {"after": "2998-01-01T00:00:00Z", "before": "2999-01-01T00:00:00Z"}}, {}, false],
  [{"time": {"after": "2999-01-01T00:00:00Z", "before": "2000-01-01T00:00:00Z"}}, {}, false],

  [{"time": {"after": "2000-01-01T00:00:00.123Z"}},                       {}, true],
  [{"time": {"after": "2000-01-01 00:00:00+00"}},                        {}, true],
  [{"time": {"after": "2000-01-01T00:00Z"}},                             {}, true],
  [{"time": {"after": "2999-01-01T00:00:00-03:00"}},                     {}, false],
  [{"time": {"before": "2000-01-01T00:00:00+14:00"}},                    {}, false],

  [{"time": {"after": "2000-01-01T00:00:00Z"}},                          {"time": "2999-01-01T00:00:00Z"}, true],

  [{"time": {"after": "2000-01-01T00:00:00"}},        {}, false],
  [{"time": {"after": "2000-01-01"}},                 {}, false],
  [{"time": {"after": "2000-13-01T00:00:00Z"}},       {}, false],
  [{"time": {"after": "2000-02-30T00:00:00Z"}},       {}, false],
  [{"time": {"after": "2000-01-01T25:00:00Z"}},       {}, false],
  [{"time": {"after": "now"}},                        {}, false],
  [{"time": {"after": "yesterday"}},                  {}, false],
  [{"time": {"before": "infinity"}},                  {}, false],
  [{"time": {"after": "-infinity"}},                  {}, false],
  [{"time": {"after": ""}},                           {}, false],
  [{"time": {"after": 946684800}},                    {}, false],
  [{"time": {"after": true}},                         {}, false],
  [{"time": {"after": null}},                         {}, false],
  [{"time": {"after": ["2000-01-01T00:00:00Z"]}},     {}, false],
  [{"time": {"after": "2000-01-01T00:00:00Z", "before": "tomorrow"}}, {}, false],
  [{"time": {}},                                      {}, false],
  [{"time": {"at": "2000-01-01T00:00:00Z"}},          {}, false],
  [{"time": {"after": "2000-01-01T00:00:00Z", "x": 1}}, {}, false],
  [{"time": "2000-01-01T00:00:00Z"},                  {}, false],
  [{"time": ["2000-01-01T00:00:00Z"]},                {}, false]
]$j$);

do $$
begin
  -- The bounds are compared with now(), which does not change in a statement.
  assert public.remote_config_rule_matches(jsonb_build_object('time', jsonb_build_object('after', now())), '{}'),
         'after includes its own instant';
  assert not public.remote_config_rule_matches(jsonb_build_object('time', jsonb_build_object('before', now())), '{}'),
         'before excludes its own instant';
  assert public.remote_config_rule_matches(
           jsonb_build_object('time', jsonb_build_object('after', now() - interval '1 hour', 'before', now() + interval '1 hour')), '{}'),
         'inside a window around now';
  assert not public.remote_config_rule_matches(
           jsonb_build_object('time', jsonb_build_object('after', now() + interval '1 second')), '{}'),
         'a second from now is not yet';
  assert public.remote_config_rule_matches(
           jsonb_build_object('time', jsonb_build_object('after', (now() - interval '1 second') at time zone 'Asia/Tokyo' || '+09:00')), '{}'),
         'the offset, not the session time zone, places the instant';
end
$$;

\echo '== user, user_list and signed_in read the JWT, never the context'
insert into public.remote_config_user_lists (list, user_id) values
  ('beta_testers', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  ('staff',        'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb');

do $$
declare
  v_claims jsonb;
begin
  -- Signed out: no claims at all, and the anon key's, which have no sub. The
  -- context claims to be a user in every way a client could.
  foreach v_claims in array array[null, '{"role": "anon"}']::jsonb[] loop
    perform test.jwt(v_claims);
    call test.rules($j$[
      [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}}, {}, false],
      [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}},
       {"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "user_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "sub": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "uid": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}, false],
      [{"user_list": "beta_testers"}, {}, false],
      [{"user_list": "beta_testers"}, {"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}, false],
      [{"signed_in": true},  {}, false],
      [{"signed_in": true},  {"signed_in": true}, false],
      [{"signed_in": false}, {}, true],
      [{"signed_in": false}, null, true]
    ]$j$);
  end loop;

  -- u1 is in beta_testers, u2 in staff.
  perform test.jwt('{"sub": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}');
  call test.rules($j$[
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "cccccccc-cccc-cccc-cccc-cccccccccccc"]}}, {}, true],
    [{"user": {"in": ["AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"]}}, {}, true],
    [{"user": {"in": ["bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"]}},
     {"user": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", "sub": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"}, false],
    [{"user": {"in": []}}, {}, false],
    [{"user_list": "beta_testers"}, {}, true],
    [{"user_list": "staff"}, {}, false],
    [{"user_list": "nobody"}, {}, false],
    [{"signed_in": true},  {}, true],
    [{"signed_in": false}, {}, false],

    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "not-a-uuid"]}}, {}, false],
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", 1]}},            {}, false],
    [{"user": {"in": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}},                 {}, false],
    [{"user": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]},                        {}, false],
    [{"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"},                          {}, false],
    [{"user_list": 1},                         {}, false],
    [{"user_list": null},                      {}, false],
    [{"user_list": ["beta_testers"]},          {}, false],
    [{"user_list": {"in": ["beta_testers"]}},  {}, false],
    [{"signed_in": "true"},                    {}, false],
    [{"signed_in": 1},                         {}, false],
    [{"signed_in": null},                      {}, false]
  ]$j$);

  perform test.jwt('{"sub": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"}');
  call test.rules($j$[
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}},
     {"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}, false],
    [{"user": {"in": ["bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"]}}, {}, true],
    [{"user_list": "beta_testers"}, {"beta_testers": true}, false],
    [{"user_list": "staff"}, {}, true],
    [{"signed_in": true},  {}, true],
    [{"signed_in": false}, {}, false]
  ]$j$);
end
$$;
delete from public.remote_config_user_lists;

\echo '== group: what the app''s remote_config_user_groups says of the signed-in user, never the context'
create table test.members (user_id text, role text, branch_id integer);
insert into test.members values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Manager', 9),
  ('user_2abc', 'staff', 9),
  ('user_2abc', null, 10);
-- Left in place: the section that runs the script again checks that it stays.
create or replace function public.remote_config_user_groups(p_user_id text) returns text[]
  language sql stable set search_path = '' as $$
  select coalesce(array_agg('role:' || m.role) || array_agg('branch:' || m.branch_id), '{}')
    from test.members m
   where m.user_id = p_user_id
$$;
do $$
begin
  perform test.jwt('{"sub": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}');
  call test.rules($j$[
    [{"group": {"in": ["branch:9"]}}, {}, true],
    [{"group": {"in": ["branch:1", "branch:9"]}}, null, true],
    [{"group": {"in": ["ROLE:manager"]}}, {}, true],
    [{"group": {"in": ["branch:10"]}}, {"group": "branch:10", "groups": ["branch:10"], "sub": "user_2abc"}, false],
    [{"group": {"in": ["branch"]}}, {}, false],
    [{"group": {"in": []}}, {}, false],
    [{"all": [{"group": {"in": ["branch:9"]}}, {"group": {"in": ["role:manager"]}}]}, {}, true],
    [{"all": [{"group": {"in": ["branch:9"]}}, {"group": {"in": ["role:staff"]}}]}, {}, false],
    [{"any": [{"group": {"in": ["branch:1"]}}, {"group": {"in": ["role:manager"]}}]}, {}, true],
    [{"group": "branch:9"}, {}, false],
    [{"group": {"in": ["branch:9", 1]}}, {}, false]
  ]$j$);

  -- An id that is not a uuid, in two branches and with a null among its groups.
  perform test.jwt('{"sub": "user_2abc"}');
  call test.rules($j$[
    [{"group": {"in": ["branch:10"]}}, {}, true],
    [{"group": {"in": ["role:staff"]}}, {}, true],
    [{"group": {"in": ["role:manager"]}}, {}, false]
  ]$j$);

  perform test.jwt('{"sub": "nobody"}');
  call test.rules('[[{"group": {"in": ["branch:9", "role:staff"]}}, {}, false]]');
end
$$;

\echo '== group: signed out never matches, and an error in the function is a miss, not a failed fetch (the warnings below are expected)'
begin;
insert into public.remote_config_conditions (name, priority, rule) values ('in_branch', 90, '{"group": {"in": ["branch:9"]}}');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('welcome_text', 'in_branch', 'string', '"Hello, branch 9"');
do $$
begin
  -- As the apps are: the caller can read neither the function nor its table.
  perform test.jwt('{"sub": "user_2abc", "role": "authenticated"}');
  perform test.act_as('authenticated');
  assert public.remote_config_fetch('{"platform": "ios"}') -> 'values' ->> 'welcome_text' = 'Hello, branch 9', 'in the branch';
  perform test.act_as('postgres');

  alter table test.members rename column branch_id to store_id;
  perform test.act_as('authenticated');
  assert public.remote_config_fetch('{"platform": "ios"}') -> 'values'
           = '{"welcome_text": "Hello, mobile", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}',
         'a function that fails is a miss, and everything else comes back';
  perform test.act_as('postgres');

  create or replace function public.remote_config_user_groups(p_user_id text) returns text[]
    language sql stable as $f$ select array['branch:9'] $f$;
  assert public.remote_config_rule_matches('{"group": {"in": ["branch:9"]}}', '{}'), 'everyone signed in is in it';
  perform test.jwt('{"role": "anon"}');
  assert not public.remote_config_rule_matches('{"group": {"in": ["branch:9"]}}', '{"sub": "user_2abc"}'),
         'signed out, whatever the function returns';

  create or replace function public.remote_config_user_groups(p_user_id text) returns text[]
    language sql stable as $f$ select null::text[] $f$;
  perform test.jwt('{"sub": "user_2abc"}');
  assert not public.remote_config_rule_matches('{"group": {"in": ["branch:9"]}}', '{}'), 'null is no groups';
end
$$;
rollback;

\echo '== rollout: a stable bucket from the id, the same users when percent grows, other users for another salt'
do $$
declare
  v_claims jsonb;
  v_n      integer := 0;
  v_ids    record;
begin
  -- The buckets of these ids were worked out apart from the script (md5 of
  -- 'welcome:install-1', its first 8 hex digits as a number, mod 10000), so
  -- a change to the hash fails here: install-1 is in bucket 1709, install-3
  -- in 7325, and the user aaaaaaaa-... in 1976. The line is bucket < percent
  -- * 100: 17.09 leaves install-1 out and 17.1 lets it in. The id is case
  -- sensitive: Install-1 is in bucket 246.
  foreach v_claims in array array[null, '{"role": "anon"}']::jsonb[] loop
    perform test.jwt(v_claims);
    call test.rules($j$[
      [{"rollout": {"salt": "welcome", "percent": 17.09}}, {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "welcome", "percent": 17.1}},  {"install_id": "install-1"}, true],
      [{"rollout": {"salt": "welcome", "percent": 17.1}},  {"install_id": "install-1"}, true],
      [{"rollout": {"salt": "welcome", "percent": 100}},   {"install_id": "install-3"}, true],
      [{"rollout": {"salt": "welcome", "percent": 73.25}}, {"install_id": "install-3"}, false],
      [{"rollout": {"salt": "welcome", "percent": 73.26}}, {"install_id": "install-3"}, true],
      [{"rollout": {"salt": "welcome", "percent": 0}},     {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "other", "percent": 17.1}},    {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "welcome", "percent": 2.46}},  {"install_id": "Install-1"}, false],
      [{"rollout": {"salt": "welcome", "percent": 2.47}},  {"install_id": "Install-1"}, true],
      [{"rollout": {"salt": "welcome", "percent": 2.47}},  {"install_id": "install-1"}, false],

      [{"rollout": {"salt": "welcome", "percent": 100}}, {}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, null, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": null}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": ""}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": 1}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": true}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": ["install-1"]}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"install_id": {"id": "install-1"}}, false],
      [{"rollout": {"salt": "welcome", "percent": 100}}, {"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}, false],

      [{"rollout": {"salt": "welcome", "percent": 101}},             {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "welcome", "percent": "100"}},           {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "", "percent": 100}},                    {"install_id": "install-1"}, false],
      [{"rollout": {"percent": 100}},                                {"install_id": "install-1"}, false],
      [{"rollout": {"salt": "welcome", "percent": 100, "x": 1}},     {"install_id": "install-1"}, false],
      [{"all": [{"rollout": {"salt": "welcome", "percent": 100}}]},  {"install_id": "install-1"}, true]
    ]$j$);
  end loop;

  -- Signed in: the user's id, and what the context says about itself does not
  -- matter. install-1 would be in at 17.1, the user (bucket 1976) is not.
  perform test.jwt('{"sub": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}');
  call test.rules($j$[
    [{"rollout": {"salt": "welcome", "percent": 19.76}}, {}, false],
    [{"rollout": {"salt": "welcome", "percent": 19.77}}, {}, true],
    [{"rollout": {"salt": "welcome", "percent": 17.1}},  {"install_id": "install-1"}, false],
    [{"rollout": {"salt": "welcome", "percent": 19.77}}, {"install_id": "install-3"}, true],
    [{"rollout": {"salt": "welcome", "percent": 19.77}}, {"user": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"}, true],
    [{"rollout": {"salt": "welcome", "percent": 101}},   {}, false]
  ]$j$);

  -- Many users, one install_id for all of them: only the JWT can tell them apart.
  for i in 1..1000 loop
    perform test.jwt(jsonb_build_object('sub', md5('u' || i)::uuid));
    v_n := v_n + public.remote_config_rule_matches('{"rollout": {"salt": "a", "percent": 50}}', '{"install_id": "same"}')::integer;
  end loop;
  assert v_n between 450 and 550, format('%s of 1000 users in at 50 percent', v_n);
  perform test.jwt(null);

  -- 10,000 installs: about the share asked for, the same ones again, a larger
  -- share has all of them, and another salt is another 10%, so about 1% are in both.
  select count(*) filter (where a10) as a10,
         count(*) filter (where a10 <> a10_again) as unstable,
         count(*) filter (where a20) as a20,
         count(*) filter (where a10 and not a20) as lost,
         count(*) filter (where b10) as b10,
         count(*) filter (where a10 and b10) as both
    into v_ids
    from (select public.remote_config_rule_matches('{"rollout": {"salt": "a", "percent": 10}}', c) as a10,
                 public.remote_config_rule_matches('{"rollout": {"salt": "a", "percent": 10}}', c) as a10_again,
                 public.remote_config_rule_matches('{"rollout": {"salt": "a", "percent": 20}}', c) as a20,
                 public.remote_config_rule_matches('{"rollout": {"salt": "b", "percent": 10}}', c) as b10
            from (select jsonb_build_object('install_id', 'id-' || i) as c from generate_series(1, 10000) i) x) m;
  assert v_ids.a10 between 900 and 1100, format('%s of 10000 in at 10 percent', v_ids.a10);
  assert v_ids.unstable = 0, 'the same id and salt give the same answer';
  assert v_ids.a20 between 1800 and 2200, format('%s of 10000 in at 20 percent', v_ids.a20);
  assert v_ids.lost = 0, 'raising percent keeps everyone who was in';
  assert v_ids.b10 between 900 and 1100, format('%s of 10000 in at 10 percent, salt b', v_ids.b10);
  assert v_ids.both between 50 and 150, format('%s in both salts, about 100 if they are independent', v_ids.both);
end
$$;

-- End to end, as an app that is signed out calls it.
insert into public.remote_config_parameters (key, value_type, default_value) values ('rolled_out', 'boolean', 'false');
insert into public.remote_config_conditions (name, priority, rule)
  values ('e2e_rollout', 95, '{"rollout": {"salt": "welcome", "percent": 17.1}}');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('rolled_out', 'e2e_rollout', 'boolean', 'true');
do $$
begin
  assert public.remote_config_fetch('{"install_id": "install-1"}') -> 'values' ->> 'rolled_out' = 'true', 'install-1 is in';
  assert public.remote_config_fetch('{"install_id": "install-3"}') -> 'values' ->> 'rolled_out' = 'false', 'install-3 is out';
  assert public.remote_config_fetch('{}') -> 'values' ->> 'rolled_out' = 'false', 'no id is out';
end
$$;
delete from public.remote_config_conditions where name = 'e2e_rollout';
delete from public.remote_config_parameters where key = 'rolled_out';

\echo '== rollout slices: from and percent split the users, and no one is in two'
do $$
declare
  v_ids record;
begin
  perform test.jwt(null);
  -- install-1 is in bucket 1709 and install-3 in 7325 (see above): from is
  -- inclusive, percent is not, and from alone is the same as from 0.
  call test.rules($j$[
    [{"rollout": {"salt": "welcome", "from": 17.09, "percent": 100}},   {"install_id": "install-1"}, true],
    [{"rollout": {"salt": "welcome", "from": 17.1, "percent": 100}},    {"install_id": "install-1"}, false],
    [{"rollout": {"salt": "welcome", "from": 0, "percent": 17.1}},      {"install_id": "install-1"}, true],
    [{"rollout": {"salt": "welcome", "from": 17.09, "percent": 17.1}},  {"install_id": "install-1"}, true],
    [{"rollout": {"salt": "welcome", "from": 17.1, "percent": 17.1}},   {"install_id": "install-1"}, false],
    [{"rollout": {"salt": "welcome", "from": 17.1, "percent": 100}},    {"install_id": "install-3"}, true],
    [{"rollout": {"salt": "welcome", "from": 73.26, "percent": 100}},   {"install_id": "install-3"}, false],
    [{"rollout": {"salt": "welcome", "from": 50, "percent": 50}},       {"install_id": "install-3"}, false],
    [{"rollout": {"salt": "welcome", "from": 0, "percent": 100}},       {}, false],
    [{"rollout": {"salt": "welcome", "from": 60, "percent": 40}},       {"install_id": "install-3"}, false]
  ]$j$);

  -- 10,000 installs, two slices of one salt: each id is in exactly one, and
  -- the two are about half each.
  select count(*) filter (where a) as a,
         count(*) filter (where b) as b,
         count(*) filter (where a and b) as both,
         count(*) filter (where not a and not b) as neither
    into v_ids
    from (select public.remote_config_rule_matches('{"rollout": {"salt": "exp", "percent": 50}}', c) as a,
                 public.remote_config_rule_matches('{"rollout": {"salt": "exp", "from": 50, "percent": 100}}', c) as b
            from (select jsonb_build_object('install_id', 'id-' || i) as c from generate_series(1, 10000) i) x) m;
  assert v_ids.both = 0 and v_ids.neither = 0, 'every id is in exactly one slice';
  assert v_ids.a between 4700 and 5300, format('%s of 10000 in the first half', v_ids.a);
  assert v_ids.a + v_ids.b = 10000, 'the halves add up';
end
$$;

-- =============================================================================
-- The check on conditions.rule
-- =============================================================================

\echo '== the check accepts every kind of rule, and every one it accepts evaluates'
do $$
declare
  r jsonb;
begin
  for r in select * from jsonb_array_elements($j$[
    {"all": []}, {"any": []}, {"all": [{"any": [{"platform": {"in": ["ios"]}}]}]},
    {"platform": {"in": ["ios", "android"]}}, {"platform": {"in": []}},
    {"app_version": {"=": "2.3.0"}}, {"app_version": {"!=": "2.3.0"}},
    {"app_version": {"<": "2.3.0"}}, {"app_version": {"<=": "2.3.0"}},
    {"app_version": {">": "2.3.0"}}, {"app_version": {">=": "2.3.0"}},
    {"app_version": {">=": "2"}}, {"app_version": {">=": "2.3"}}, {"app_version": {">=": "2.3.0.1"}},
    {"app_version": {">=": "2.3.0-beta.1"}}, {"app_version": {">=": "2.3.0+45"}},
    {"locale": {"in": ["pt-BR", "en"]}}, {"country": {"in": ["BR"]}},
    {"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"]}},
    {"user_list": "beta_testers"}, {"signed_in": true}, {"signed_in": false},
    {"group": {"in": ["branch:9", "plan:pro"]}}, {"group": {"in": []}},
    {"time": {"after": "2026-12-24T00:00:00Z"}}, {"time": {"before": "2027-01-02T00:00:00+02:00"}},
    {"time": {"after": "2026-12-24T00:00:00Z", "before": "2027-01-02T00:00:00Z"}},
    {"rollout": {"salt": "new_ui", "percent": 10}}, {"rollout": {"salt": "x", "percent": 0}},
    {"rollout": {"salt": "x", "percent": 100}}, {"rollout": {"salt": "x", "percent": 12.5}},
    {"rollout": {"salt": "x", "from": 0, "percent": 50}}, {"rollout": {"salt": "x", "from": 50, "percent": 100}},
    {"rollout": {"salt": "x", "from": 12.5, "percent": 12.5}}, {"rollout": {"salt": "x", "from": 0, "percent": 0}}
  ]$j$) loop
    insert into public.remote_config_conditions (name, priority, rule) values ('valid', 999, r);
    assert public.remote_config_rule_valid(r), format('%s is valid', r);
    perform public.remote_config_rule_matches(r, '{}');
    delete from public.remote_config_conditions where name = 'valid';
  end loop;
end
$$;

\echo '== the check refuses every rule that is unknown or built wrong, on insert and on update'
do $$
declare
  r jsonb;
begin
  for r in select * from jsonb_array_elements($j$[
    null, true, 1, "platform", [], {}, [{"platform": {"in": ["ios"]}}],
    {"region": {"in": ["BR"]}}, {"platform": {"in": ["ios"]}, "country": {"in": ["BR"]}},
    {"all": {"platform": {"in": ["ios"]}}}, {"all": [1]}, {"all": [{}]}, {"any": [{"region": {"in": ["BR"]}}]},
    {"all": [{"platform": {"in": ["ios"]}}, {"any": [{"platform": {"in": [1]}}]}]},
    {"platform": ["ios"]}, {"platform": "ios"}, {"platform": {"in": "ios"}}, {"platform": {"in": {"ios": 1}}},
    {"platform": {"in": ["ios", 1]}}, {"platform": {"in": ["ios", null]}}, {"platform": {"in": [["ios"]]}},
    {"platform": {"not_in": ["ios"]}}, {"platform": {"in": ["ios"], "x": 1}}, {"platform": {}},
    {"app_version": {">=": "x"}}, {"app_version": {">=": ""}}, {"app_version": {">=": "2.3.0.0.1"}},
    {"app_version": {">=": 2}}, {"app_version": {">=": null}}, {"app_version": {">=": ["2.3.0"]}},
    {"app_version": {"~": "2.3.0"}}, {"app_version": {"in": ["2.3.0"]}},
    {"app_version": {">=": "2.0.0", "<": "3.0.0"}}, {"app_version": {}}, {"app_version": ">=2.3.0"},
    {"locale": {"in": [1]}}, {"locale": {"in": "en"}}, {"locale": "en"},
    {"country": {"in": [1]}}, {"country": {"in": "BR"}}, {"country": "BR"},
    {"user": {"in": ["not-a-uuid"]}}, {"user": {"in": [1]}}, {"user": {"in": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}},
    {"user_list": 1}, {"user_list": null}, {"user_list": ["beta_testers"]},
    {"group": "x"}, {"group": ["x"]}, {"group": {"in": "x"}}, {"group": {"in": ["x", 1]}}, {"group": {"in": ["x"], "y": 1}},
    {"signed_in": "true"}, {"signed_in": 1}, {"signed_in": null},
    {"time": {}}, {"time": "2026-12-24T00:00:00Z"}, {"time": {"at": "2026-12-24T00:00:00Z"}},
    {"time": {"after": "2026-12-24T00:00:00Z", "x": 1}}, {"time": {"after": "2026-12-24"}},
    {"time": {"after": "2026-12-24T00:00:00"}}, {"time": {"after": "2026-12-32T00:00:00Z"}},
    {"time": {"after": "yesterday"}}, {"time": {"after": 1}}, {"time": {"after": null}},
    {"time": {"after": "2026-12-24T00:00:00Z", "before": "tomorrow"}},
    {"rollout": {}}, {"rollout": 10}, {"rollout": "new_ui"}, {"rollout": ["new_ui", 10]}, {"rollout": null},
    {"rollout": {"salt": "x"}}, {"rollout": {"percent": 10}}, {"rollout": {"salt": "", "percent": 10}},
    {"rollout": {"salt": 1, "percent": 10}}, {"rollout": {"salt": null, "percent": 10}},
    {"rollout": {"salt": ["x"], "percent": 10}}, {"rollout": {"salt": "x", "percent": "10"}},
    {"rollout": {"salt": "x", "percent": null}}, {"rollout": {"salt": "x", "percent": true}},
    {"rollout": {"salt": "x", "percent": [10]}}, {"rollout": {"salt": "x", "percent": -1}},
    {"rollout": {"salt": "x", "percent": 100.01}}, {"rollout": {"salt": "x", "percent": 101}},
    {"rollout": {"salt": "x", "percent": 10, "x": 1}}, {"rollout": {"salt": "x", "pct": 10}},
    {"rollout": {"salt": "x", "percent": 10}, "platform": {"in": ["ios"]}},
    {"rollout": {"salt": "x", "from": 60, "percent": 40}}, {"rollout": {"salt": "x", "from": 10.01, "percent": 10}},
    {"rollout": {"salt": "x", "from": -1, "percent": 10}}, {"rollout": {"salt": "x", "from": 101, "percent": 100}},
    {"rollout": {"salt": "x", "from": "10", "percent": 50}}, {"rollout": {"salt": "x", "from": null, "percent": 50}},
    {"rollout": {"salt": "x", "from": true, "percent": 50}}, {"rollout": {"salt": "x", "from": [10], "percent": 50}},
    {"rollout": {"salt": "x", "from": {"a": 1}, "percent": 50}}, {"rollout": {"salt": "x", "from": 10}},
    {"rollout": {"salt": "x", "from": 10, "percent": "50"}}, {"rollout": {"salt": "x", "from": 10, "percent": null}},
    {"rollout": {"salt": "x", "from": 10, "percent": 50, "x": 1}}, {"rollout": {"salt": "x", "from": 10, "to": 50}},
    {"rollout": {"salt": "", "from": 10, "percent": 50}}, {"rollout": {"from": 10, "percent": 50}}
  ]$j$) loop
    perform test.expect_error(format($q$insert into public.remote_config_conditions (name, priority, rule)
                                         values ('invalid', 999, %L)$q$, r), '23514');
    perform test.expect_error(format($q$update public.remote_config_conditions set rule = %L where name = 'android'$q$, r), '23514');
  end loop;

  assert (select rule from public.remote_config_conditions where name = 'android') = '{"platform": {"in": ["android"]}}',
         'the refused updates left the rule alone';
  perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                               values ('invalid', 999, null)$q$, '23502');
end
$$;

\echo '== fetch: version, locale, country, user, list and time, end to end'
do $$
begin
  insert into public.remote_config_parameters (key, value_type, default_value) values ('plan', 'string', '"free"');
  insert into public.remote_config_conditions (name, priority, rule) values
    ('e2e_launched', 90,  '{"time": {"after": "2000-01-01T00:00:00Z"}}'),
    ('e2e_in',       91,  '{"signed_in": true}'),
    ('e2e_later',    92,  '{"time": {"after": "2999-01-01T00:00:00Z"}}'),
    ('e2e_brazil',   93,  '{"all": [{"country": {"in": ["BR"]}}, {"locale": {"in": ["pt"]}}, {"app_version": {">=": "2.3.0"}}]}'),
    ('e2e_beta',     94,  '{"any": [{"user_list": "beta_testers"}, {"user": {"in": ["bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"]}}]}');
  insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
    ('plan', 'e2e_launched', 'string', '"launched"'),
    ('plan', 'e2e_later',    'string', '"later"'),
    ('plan', 'e2e_brazil',   'string', '"brazil"'),
    ('plan', 'e2e_beta',     'string', '"beta"'),
    ('plan', 'e2e_in',       'string', '"in"');
  insert into public.remote_config_user_lists (list, user_id) values ('beta_testers', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

  -- Signed out: the time condition, and the context's own claims.
  assert public.remote_config_fetch('{}') -> 'values' ->> 'plan' = 'launched', 'after 2000, before 2999';
  assert public.remote_config_fetch('{"locale": "pt-BR", "app_version": "2.10.0"}') -> 'values' ->> 'plan' = 'brazil',
         'pt-BR on 2.10.0';
  assert public.remote_config_fetch('{"locale": "pt-BR", "app_version": "2.2.0"}') -> 'values' ->> 'plan' = 'launched',
         'pt-BR on an older version';
  assert public.remote_config_fetch('{"locale": "pt-PT", "app_version": "2.10.0"}') -> 'values' ->> 'plan' = 'launched',
         'pt-PT is another country';
  assert public.remote_config_fetch('{"locale": "pt-BR", "app_version": 2.10}') -> 'values' ->> 'plan' = 'launched',
         'a version that is not a string';
  assert public.remote_config_fetch('{"user": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "signed_in": true}') -> 'values' ->> 'plan' = 'launched',
         'a context cannot sign itself in';

  -- Signed in, as the apps are: anon and authenticated call fetch, and its
  -- owner reads the JWT of the call.
  perform test.act_as('authenticated');
  perform test.jwt('{"sub": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "role": "authenticated"}');
  assert public.remote_config_fetch('{}') -> 'values' ->> 'plan' = 'beta', 'u1 is in beta_testers';
  assert public.remote_config_fetch('{"locale": "pt-BR", "app_version": "2.10.0"}') -> 'values' ->> 'plan' = 'beta',
         'beta beats brazil';
  perform test.jwt('{"sub": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", "role": "authenticated"}');
  assert public.remote_config_fetch('{}') -> 'values' ->> 'plan' = 'beta', 'u2 is listed by id';
  perform test.jwt('{"sub": "cccccccc-cccc-cccc-cccc-cccccccccccc", "role": "authenticated"}');
  assert public.remote_config_fetch('{}') -> 'values' ->> 'plan' = 'in', 'u3 is signed in, and nothing more';
  perform test.act_as('anon');
  perform test.jwt('{"role": "anon"}');
  assert public.remote_config_fetch('{}') -> 'values' ->> 'plan' = 'launched', 'anon is signed out';
  perform test.act_as('postgres');

  delete from public.remote_config_user_lists;
  delete from public.remote_config_conditions where name like 'e2e\_%';
  delete from public.remote_config_parameters where key = 'plan';
end
$$;

\echo '== next_change_at: the nearest time bound after now, or null'
do $$
declare
  v_now    timestamptz := now();
  v_values jsonb := public.remote_config_fetch() -> 'values';
  v_soon   timestamptz := v_now + interval '2 hours';
begin
  -- No time rule: the key is there, and null.
  assert public.remote_config_fetch() -> 'next_change_at' = 'null'::jsonb, 'no time rule';

  -- An offset is read as the instant it is, and the answer is UTC with a Z
  -- whatever the session's time zone.
  perform set_config('timezone', 'Asia/Tokyo', true);
  insert into public.remote_config_conditions (name, priority, rule) values
    ('nc_far', 70, '{"time": {"after": "2999-01-01T02:00:00+02:00"}}');
  assert public.remote_config_fetch() ->> 'next_change_at' = '2999-01-01T00:00:00.000000Z', 'the instant, in UTC';

  -- Under any depth of all and any, in either bound: the nearest of them all
  -- wins, not the first condition or the first bound.
  insert into public.remote_config_conditions (name, priority, rule) values
    ('nc_window', 71, jsonb_build_object('time', jsonb_build_object(
       'after', v_now + interval '1 day', 'before', v_now + interval '5 days'))),
    ('nc_nested', 72, jsonb_build_object('all', jsonb_build_array(
       '{"platform": {"in": ["android"]}}'::jsonb,
       jsonb_build_object('any', jsonb_build_array(
         '{"signed_in": true}'::jsonb,
         jsonb_build_object('all', jsonb_build_array(
           jsonb_build_object('time', jsonb_build_object('before', v_soon)))))))));
  assert (public.remote_config_fetch() ->> 'next_change_at')::timestamptz = v_soon, 'the nearest bound, nested';
  assert public.remote_config_fetch() ->> 'next_change_at' = to_char(v_soon at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
         'ISO 8601, UTC';
  -- It does not depend on whether the condition matches this device.
  assert public.remote_config_fetch('{"platform": "ios"}') ->> 'next_change_at' = public.remote_config_fetch() ->> 'next_change_at',
         'the same for every context';

  -- A bound that has passed is no change to come, and now is not to come
  -- either: an "after" now is in effect, a "before" now is over.
  insert into public.remote_config_conditions (name, priority, rule) values
    ('nc_past',   73, jsonb_build_object('time', jsonb_build_object(
       'after', v_now - interval '1 hour', 'before', v_now - interval '1 second'))),
    ('nc_after',  74, jsonb_build_object('time', jsonb_build_object('after', v_now))),
    ('nc_before', 75, jsonb_build_object('time', jsonb_build_object('before', v_now)));
  assert (public.remote_config_fetch() ->> 'next_change_at')::timestamptz = v_soon, 'past bounds and now are ignored';

  -- A time rule changes nothing else that fetch returns.
  assert public.remote_config_fetch() -> 'values' = v_values, 'the values are the same';
  assert public.remote_config_fetch() -> 'version' = to_jsonb((select version from public.remote_config_settings)), 'the version';

  delete from public.remote_config_conditions where name in ('nc_nested', 'nc_window');
  assert public.remote_config_fetch() ->> 'next_change_at' = '2999-01-01T00:00:00.000000Z', 'the next one after it';
  delete from public.remote_config_conditions where name like 'nc\_%';
  assert public.remote_config_fetch() -> 'next_change_at' = 'null'::jsonb, 'back to none';
end
$$;

-- =============================================================================
-- Types
-- =============================================================================

\echo '== a value that does not fit the parameter''s type is refused'
do $$
begin
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'string', '1')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'number', '"1"')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'boolean', 'null')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'json', '"{}"')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'date', '"2026-01-01"')$q$, '23514');

  -- A conditional value with the parameter's type, but a value of another.
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'number', '"20"')$q$, '23514');
  -- A conditional value that claims another type than its parameter's.
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'string', '"20"')$q$, '23503');
  -- Changing a parameter's type cascades to its conditional values, which no longer fit.
  perform test.expect_error($q$update public.remote_config_parameters
                                  set value_type = 'number', default_value = '0' where key = 'welcome_text'$q$, '23514');
  perform test.expect_error($q$update public.remote_config_conditional_values
                                  set value = 'true' where parameter_key = 'max_items'$q$, '23514');

  insert into public.remote_config_parameters (key, value_type, default_value) values ('banner', 'json', '[1, 2]');
  update public.remote_config_parameters set value_type = 'string', default_value = '"on"' where key = 'banner';
  assert (select default_value from public.remote_config_parameters where key = 'banner') = '"on"',
         'a type change without conditional values goes through';
  delete from public.remote_config_parameters where key = 'banner';
end
$$;

-- =============================================================================
-- Experiments
-- =============================================================================

\echo '== fetch lists the keys of the experiments, sorted'
do $$
begin
  assert public.remote_config_fetch() -> 'experiments' = '[]', 'no experiments yet';
  assert not (select bool_or(experiment) from public.remote_config_parameters), 'a parameter is not an experiment by default';

  insert into public.remote_config_parameters (key, value_type, default_value, experiment) values
    ('exp_b', 'string', '"none"', true), ('exp_a', 'boolean', 'false', true), ('Exp_c', 'number', '0', true);
  assert public.remote_config_fetch() -> 'experiments' = '["Exp_c", "exp_a", "exp_b"]',
         'sorted by bytes, whatever the collation of the database';
  assert public.remote_config_fetch('{"platform": "ios"}') -> 'experiments' = public.remote_config_fetch() -> 'experiments',
         'the context does not change the list';

  update public.remote_config_parameters set experiment = false where key = 'exp_a';
  assert public.remote_config_fetch() -> 'experiments' = '["Exp_c", "exp_b"]', 'a parameter that stops being one is gone';
end
$$;

\echo '== two slices of one salt are the variants of an experiment'
do $$
declare
  v_seen record;
begin
  insert into public.remote_config_conditions (name, priority, rule) values
    ('exp_control',   91, '{"rollout": {"salt": "exp_b", "percent": 50}}'),
    ('exp_treatment', 92, '{"rollout": {"salt": "exp_b", "from": 50, "percent": 100}}');
  insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
    ('exp_b', 'exp_control', 'string', '"control"'), ('exp_b', 'exp_treatment', 'string', '"treatment"');

  select count(*) filter (where v = 'control') as control, count(*) filter (where v = 'treatment') as treatment
    into v_seen
    from (select public.remote_config_fetch(jsonb_build_object('install_id', 'id-' || i)) -> 'values' ->> 'exp_b' as v
            from generate_series(1, 1000) i) x;
  assert v_seen.control + v_seen.treatment = 1000, 'every install is in a variant';
  assert v_seen.control between 450 and 550, format('%s of 1000 in control', v_seen.control);
  assert public.remote_config_fetch('{}') -> 'values' ->> 'exp_b' = 'none', 'no id: the default';
end
$$;

\echo '== log_exposures keeps experiment keys only, once per unit, value and day'
do $$
declare
  v_user    text := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  v_version bigint;
  v_count   bigint;
begin
  perform test.act_as('anon');
  -- An experiment, a parameter that stopped being one, one that never was, and one that does not exist.
  perform public.remote_config_log_exposures(
    '{"exp_b": "control", "exp_a": false, "welcome_text": "Hello", "nope": 1}', 'install-1');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = 1, 'only the experiment is logged';
  assert (select parameter_key = 'exp_b' and value = '"control"' and unit = 'install-1'
                 and seen_on = (now() at time zone 'UTC')::date and seen_at = now()
            from public.remote_config_exposures),
         'the key, the value, the install id, the UTC day and the time';

  -- The same unit and value on the same day is one row; another value, another unit are two more.
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "control"}', 'install-1');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', 'install-1');
  perform public.remote_config_log_exposures('{"exp_b": "control"}', 'install-2');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = 3, 'once per unit, value and day';

  -- Several keys in one call, of different types.
  update public.remote_config_parameters set experiment = true where key = 'exp_a';
  v_version := (select version from public.remote_config_settings);
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_a": false, "Exp_c": 0}', 'install-3');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = 5, 'a batch of two';

  -- A value the parameter cannot have is not kept: not the default or a
  -- conditional value, another type, or the right text in the wrong type.
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "invented"}', 'install-3');
  perform public.remote_config_log_exposures('{"exp_b": null, "exp_a": true, "Exp_c": "0"}', 'install-3');
  perform public.remote_config_log_exposures('{"exp_b": {"a": 1}}', 'install-3');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = 5, 'invented values are dropped';
  -- jsonb compares numbers by value, so 0.0 is the default 0.
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"Exp_c": 0.0}', 'install-5');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'install-5') = 1, '0.0 is the value 0';
  delete from public.remote_config_exposures where unit = 'install-5';

  -- The next day, the same unit and value count again.
  update public.remote_config_exposures set seen_on = seen_on - 1;
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "control"}', 'install-1');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = 6, 'a new day, a new row';
  assert (select jsonb_agg(jsonb_build_array(value, units, exposures) order by value)
            from public.remote_config_experiment_results where parameter_key = 'exp_b')
           = '[["control", 2, 3], ["treatment", 1, 1]]',
         'the results: units and rows per value';

  -- Signed in: the user, not the install id, with or without one.
  perform test.jwt(jsonb_build_object('sub', v_user));
  perform test.act_as('authenticated');
  perform public.remote_config_log_exposures('{"exp_b": "control"}', 'install-9');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}');
  perform test.act_as('postgres');
  perform test.jwt(null);
  assert (select count(*) from public.remote_config_exposures where unit = v_user) = 2, 'the user, on each value';
  assert not exists (select from public.remote_config_exposures where unit = 'install-9'), 'the install id is not used';

  -- No user and no install id: no one to count.
  select count(*) into v_count from public.remote_config_exposures;
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', '');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', null);
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures) = v_count, 'nothing without a unit';

  -- At most 50 keys per call, and an object.
  perform public.remote_config_log_exposures((select jsonb_object_agg('k' || i, i) from generate_series(1, 50) i), 'install-1');
  perform test.expect_error($q$select public.remote_config_log_exposures(
    (select jsonb_object_agg('k' || i, i) from generate_series(1, 51) i), 'install-1')$q$, '54000');
  perform test.expect_error($q$select public.remote_config_log_exposures('[1]', 'install-1')$q$, '22023');
  perform test.expect_error($q$select public.remote_config_log_exposures('"exp_b"', 'install-1')$q$, '22023');
  perform test.expect_error($q$select public.remote_config_log_exposures('null', 'install-1')$q$, '22023');
  perform test.expect_error($q$select public.remote_config_log_exposures(null, 'install-1')$q$, '22023');
  assert (select count(*) from public.remote_config_exposures) = v_count, 'nothing from the refused calls';

  -- Not config: no version, no history.
  assert (select version from public.remote_config_settings) = v_version, 'exposures do not move the version';
  assert not exists (select from public.remote_config_history where table_name = 'remote_config_exposures'),
         'and are not in the history';
end
$$;

\echo '== a unit logs at most 100 rows a day: the rest are skipped, not refused'
do $$
declare
  v_today date := (now() at time zone 'UTC')::date;
begin
  -- A unit that already has 98 rows today, so there is room for two.
  insert into public.remote_config_exposures (parameter_key, value, unit)
  select 'filler', to_jsonb(i), 'install-cap' from generate_series(1, 98) i;
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "control", "exp_a": false, "Exp_c": 0}', 'install-cap');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'install-cap') = 100,
         'two of the three rows, and no error';

  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', 'install-cap');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', 'install-other');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'install-cap') = 100, 'a unit at the cap adds nothing';
  assert (select count(*) from public.remote_config_exposures where unit = 'install-other') = 1, 'another unit is not held back';

  -- The cap is a day's: yesterday's rows leave room today.
  update public.remote_config_exposures set seen_on = v_today - 1 where unit = 'install-cap';
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_b": "treatment"}', 'install-cap');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'install-cap' and seen_on = v_today) = 1,
         'a new day, room again';
  delete from public.remote_config_exposures where unit in ('install-cap', 'install-other');
end
$$;

\echo '== a row logged already does not use up the room that is left under the cap'
do $$
begin
  -- Each unit has 99 rows today, one of them the exposure a batch repeats, and
  -- room for exactly one more: the new row of the batch, whichever key sorts first.
  insert into public.remote_config_exposures (parameter_key, value, unit)
  select 'filler', to_jsonb(i), u from generate_series(1, 98) i, unnest(array['dup-a', 'dup-b']) u;
  insert into public.remote_config_exposures (parameter_key, value, unit) values
    ('exp_a', 'false', 'dup-a'), ('exp_b', '"control"', 'dup-b');
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"exp_a": false, "exp_b": "control"}', 'dup-a');
  perform public.remote_config_log_exposures('{"exp_a": false, "exp_b": "control"}', 'dup-b');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'dup-a') = 100
     and exists (select from public.remote_config_exposures where unit = 'dup-a' and parameter_key = 'exp_b'),
         'the new exp_b is logged, the repeated exp_a is not';
  assert (select count(*) from public.remote_config_exposures where unit = 'dup-b') = 100
     and exists (select from public.remote_config_exposures where unit = 'dup-b' and parameter_key = 'exp_a'),
         'the new exp_a is logged, the repeated exp_b is not';
  delete from public.remote_config_exposures where unit in ('dup-a', 'dup-b');
end
$$;

\echo '== a json value over 2.7 KB is logged, alone and in a batch, once a day'
do $$
declare
  -- 3.2 KB of hex does not compress, so it cannot fit a btree entry.
  v_big jsonb := jsonb_build_object('blob', (select string_agg(md5(i::text), '') from generate_series(1, 100) i));
begin
  insert into public.remote_config_parameters (key, value_type, default_value, experiment)
    values ('exp_big', 'json', v_big, true);
  perform test.act_as('anon');
  perform public.remote_config_log_exposures(jsonb_build_object('exp_big', v_big), 'big-1');
  perform public.remote_config_log_exposures(jsonb_build_object('exp_big', v_big, 'exp_b', 'control'), 'big-2');
  -- Again: still one row of each.
  perform public.remote_config_log_exposures(jsonb_build_object('exp_big', v_big), 'big-1');
  perform public.remote_config_log_exposures(jsonb_build_object('exp_big', v_big, 'exp_b', 'control'), 'big-2');
  -- 0 and 0.0 are one value, as jsonb sees it, and the filter keeps it one row.
  perform public.remote_config_log_exposures('{"Exp_c": 0}', 'num-1');
  perform public.remote_config_log_exposures('{"Exp_c": 0.0}', 'num-1');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit = 'big-1' and parameter_key = 'exp_big') = 1,
         'the big value alone is logged, once';
  assert (select array_agg(parameter_key order by parameter_key) from public.remote_config_exposures where unit = 'big-2')
           = array['exp_b', 'exp_big'],
         'in a batch with a small one, both are logged';
  assert (select count(*) from public.remote_config_exposures where unit = 'big-2' and value = v_big) = 1, 'it is the value';
  assert (select count(*) from public.remote_config_exposures where unit = 'num-1') = 1, '0 then 0.0 is one row';
  delete from public.remote_config_exposures where unit in ('big-1', 'big-2', 'num-1');
  delete from public.remote_config_parameters where key = 'exp_big';
end
$$;

\echo '== prune_exposures deletes the exposures older than exposures_keep_days, for service_role'
do $$
declare
  v_today date := (now() at time zone 'UTC')::date;
begin
  assert (select exposures_keep_days from public.remote_config_settings) = 90, 'ninety days by default';
  perform test.expect_error($q$update public.remote_config_settings set exposures_keep_days = 0$q$, '23514');

  insert into public.remote_config_exposures (parameter_key, value, unit, seen_on) values
    ('exp_b', '"control"', 'old-1', v_today - 91), ('exp_b', '"control"', 'old-2', v_today - 90),
    ('exp_b', '"control"', 'old-3', v_today - 3), ('exp_b', '"control"', 'old-4', v_today);
  perform test.act_as('service_role');
  assert public.remote_config_prune_exposures() = 1, 'only the day before the last 90 goes';
  update public.remote_config_settings set exposures_keep_days = 2;
  assert public.remote_config_prune_exposures() = 2, 'with 2 days kept, the 90 and the 3 go';
  assert public.remote_config_prune_exposures() = 0, 'and nothing is left to delete';
  update public.remote_config_settings set exposures_keep_days = 90;
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where unit like 'old-%') = 1, 'the recent row stays';
  delete from public.remote_config_exposures where unit like 'old-%';
end
$$;

\echo '== deleting an experiment keeps its results, and stops new ones'
do $$
declare
  v_count bigint := (select count(*) from public.remote_config_exposures where parameter_key = 'Exp_c');
begin
  assert v_count = 1, 'one exposure of Exp_c';
  delete from public.remote_config_parameters where key = 'Exp_c';
  perform public.remote_config_log_exposures('{"Exp_c": 0}', 'install-4');
  assert (select count(*) from public.remote_config_exposures where parameter_key = 'Exp_c') = v_count,
         'the result stays and nothing is added';

  delete from public.remote_config_conditions where name in ('exp_control', 'exp_treatment');
  delete from public.remote_config_parameters where key in ('exp_a', 'exp_b');
  delete from public.remote_config_exposures;
  assert public.remote_config_fetch() -> 'experiments' = '[]', 'no experiments left';
end
$$;

-- =============================================================================
-- History
-- =============================================================================

\echo '== one transaction is one version, with a history row for each changed row'
select test.mark('a') \gset
begin;
insert into public.remote_config_parameters (key, value_type, default_value) values ('h_param', 'string', '"a"');
insert into public.remote_config_conditions (name, priority, rule) values ('h_cond', 77, '{"all": []}');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('h_param', 'h_cond', 'string', '"b"');
commit;
do $$
declare
  v_version bigint := test.marked('a') + 1;
begin
  assert (select version from public.remote_config_settings) = v_version, 'three inserts, one transaction: one version';
  assert (select array_agg(table_name order by id) from public.remote_config_history where version = v_version)
           = array['remote_config_parameters', 'remote_config_conditions', 'remote_config_conditional_values'],
         'a history row for each inserted row, in order';
  assert (select bool_and(operation = 'INSERT' and old_row is null and changed_by = 'postgres' and changed_at is not null)
            from public.remote_config_history where version = v_version),
         'inserts: no old row, the login role as author, a time';
  assert (select new_row from public.remote_config_history where version = v_version and table_name = 'remote_config_conditions')
           = (select to_jsonb(c) from public.remote_config_conditions c where name = 'h_cond'),
         'the new row, as jsonb';
  assert public.remote_config_fetch() -> 'version' = to_jsonb(v_version), 'fetch returns the version';
end
$$;

\echo '== a bulk change updates the version row once, not once per row'
begin;
do $$
declare
  -- Counts earlier transactions of the session too, so compare.
  v_before bigint := pg_stat_get_xact_tuples_updated('public.remote_config_settings'::regclass);
begin
  insert into public.remote_config_user_lists select 'bulk', gen_random_uuid() from generate_series(1, 50);
  assert pg_stat_get_xact_tuples_updated('public.remote_config_settings'::regclass) - v_before = 1, 'one update of the version row';
  assert (select count(*) from public.remote_config_history h join public.remote_config_settings s on h.version = s.version) = 50,
         'every row is in the history, under the new version';
end
$$;
rollback;

\echo '== updates and deletes, one version each; an update that changes nothing is none'
select test.mark('a') \gset
update public.remote_config_parameters set default_value = '"a2"', description = 'd' where key = 'h_param';
update public.remote_config_parameters set default_value = '"a2"' where key = 'h_param';
update public.remote_config_conditions set rule = '{"any": []}' where name = 'h_cond';
update public.remote_config_conditional_values set value = '"b2"' where parameter_key = 'h_param';
delete from public.remote_config_parameters where key = 'h_param';
delete from public.remote_config_conditions where name = 'h_cond';
do $$
declare
  v_a bigint := test.marked('a');
begin
  assert (select version from public.remote_config_settings) = v_a + 5, 'five changing transactions, the no-op is none';

  assert (select operation = 'UPDATE' and table_name = 'remote_config_parameters'
                 and old_row -> 'default_value' = '"a"' and new_row -> 'default_value' = '"a2"'
                 and old_row ->> 'description' = '' and new_row ->> 'description' = 'd'
                 and old_row - 'default_value' - 'description' = new_row - 'default_value' - 'description'
            from public.remote_config_history where version = v_a + 1),
         'an update keeps both rows, and changes only what changed';
  assert (select count(*) from public.remote_config_history where version = v_a + 2 and table_name = 'remote_config_conditions') = 1
     and (select count(*) from public.remote_config_history where version = v_a + 3 and table_name = 'remote_config_conditional_values') = 1,
         'one history row for each of the other updates';
  assert (select array_agg(table_name order by table_name) from public.remote_config_history where version = v_a + 4)
           = array['remote_config_conditional_values', 'remote_config_parameters'],
         'deleting a parameter records the conditional value that went with it, in the same version';
  assert (select bool_and(operation = 'DELETE' and new_row is null and old_row is not null)
            from public.remote_config_history where version >= v_a + 4),
         'deletes: the old row and no new one';
  assert (select old_row ->> 'name' from public.remote_config_history where version = v_a + 5) = 'h_cond', 'the deleted condition';
end
$$;

\echo '== a refused change leaves no version and no history'
select test.mark('a') \gset
do $$
begin
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'string', '"x"')$q$, '23503');
  perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                               values ('dup', 10, '{"all": []}')$q$, '23505');
end
$$;
do $$
begin
  assert (select version from public.remote_config_settings) = test.marked('a'), 'the version did not move';
  assert not exists (select from public.remote_config_history where version > test.marked('a')), 'no history rows';
end
$$;

\echo '== fetch returns the version and the next change beside the values, and nothing else'
do $$
declare
  v_fetch jsonb := public.remote_config_fetch('{"platform": "android"}');
begin
  assert (select array_agg(k order by k) from jsonb_object_keys(v_fetch) k)
           = array['experiments', 'next_change_at', 'values', 'version'],
         'values, version, next_change_at and experiments';
  assert v_fetch -> 'version' = to_jsonb((select version from public.remote_config_settings)), 'the current version';
end
$$;

-- =============================================================================
-- Rollback
-- =============================================================================

\echo '== rollback restores parameters, conditions, conditional values and user lists exactly'
-- A parameter with a conditional value, for the type change below.
insert into public.remote_config_parameters (key, value_type, default_value) values ('mode', 'string', '"a"');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('mode', 'mobile', 'string', '"b"');
select test.mark('s1'), set_config('test.snap1', test.snapshot()::text, false) as snap1 \gset

-- Parameters: change, add, delete (with its conditional values).
update public.remote_config_parameters set default_value = '"Howdy"', description = 'Changed' where key = 'welcome_text';
insert into public.remote_config_parameters (key, value_type, default_value) values ('extra', 'json', '[1, 2]');
delete from public.remote_config_parameters where key = 'max_items';
-- Conditions: swap two priorities, change a rule, add, delete (with its
-- conditional values), rename (the conditional values follow).
update public.remote_config_conditions set priority = case name when 'android' then 5 else 10 end
 where name in ('android', 'mobile');
update public.remote_config_conditions set rule = '{"all": []}' where name = 'mobile';
insert into public.remote_config_conditions (name, priority, rule) values ('ios', 7, '{"platform": {"in": ["ios"]}}');
delete from public.remote_config_conditions where name = 'future';
update public.remote_config_conditions set name = 'droid' where name = 'android';
-- Conditional values: add, change.
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('welcome_text', 'ios', 'string', '"Hello, iPhone"');
update public.remote_config_conditional_values set value = '"Hello, droid"' where condition_name = 'droid';
-- User lists: add.
insert into public.remote_config_user_lists (list, user_id) values ('beta', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
-- A parameter changes type with its conditional value, in one transaction.
begin;
delete from public.remote_config_conditional_values where parameter_key = 'mode';
update public.remote_config_parameters set value_type = 'number', default_value = '0' where key = 'mode';
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('mode', 'mobile', 'number', '5');
commit;
select test.mark('s2'), set_config('test.snap2', test.snapshot()::text, false) as snap2 \gset

do $$
declare
  v_rows bigint := (select count(*) from public.remote_config_history);
  v_new  bigint;
begin
  assert test.snapshot() <> current_setting('test.snap1')::jsonb, 'the config did change';
  perform test.act_as('service_role');
  v_new := public.remote_config_rollback(test.marked('s1'));
  perform test.act_as('postgres');

  assert test.snapshot() = current_setting('test.snap1')::jsonb, 'every table is as it was at the version';
  assert v_new = test.marked('s2') + 1 and v_new = (select version from public.remote_config_settings),
         'the rollback is a new version';
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
         'and it fetches as it did';
  assert (select count(*) from public.remote_config_history where version <= test.marked('s2')) = v_rows,
         'history is never rewritten';
  assert (select count(*) > 0 and bool_and(changed_by = 'service_role')
            from public.remote_config_history where version = v_new),
         'the rollback is in the history, by whoever called it';
end
$$;

\echo '== rolling back to the version before the rollback undoes it'
do $$
declare
  v_new bigint;
begin
  perform test.act_as('service_role');
  v_new := public.remote_config_rollback(test.marked('s2'));
  perform test.act_as('postgres');

  assert test.snapshot() = current_setting('test.snap2')::jsonb, 'every table is as it was before the rollback';
  assert v_new = test.marked('s2') + 2, 'a version of its own';
  assert (select value_type from public.remote_config_parameters where key = 'mode') = 'number', 'the type change is back';
end
$$;

\echo '== nothing to undo is not a version; versions that do not exist are refused'
select test.mark('a') \gset
do $$
declare
  v_now bigint := test.marked('a');
begin
  perform test.act_as('service_role');
  assert public.remote_config_rollback(v_now) = v_now, 'rolling back to the current version returns it';
  perform test.expect_error(format('select public.remote_config_rollback(%s)', v_now + 1), '22023');
  perform test.expect_error('select public.remote_config_rollback(-1)', '22023');
  perform test.expect_error('select public.remote_config_rollback(null)', '22023');
  perform test.act_as('postgres');
  assert (select version from public.remote_config_settings) = v_now, 'no new version';
end
$$;

\echo '== version 0, before any change, is an empty config, and it comes back'
do $$
declare
  v_before jsonb := test.snapshot();
  v_now    bigint := (select version from public.remote_config_settings);
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(0);
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_parameters) + (select count(*) from public.remote_config_conditions)
         + (select count(*) from public.remote_config_conditional_values)
         + (select count(*) from public.remote_config_user_lists) = 0, 'every table is empty';
  assert public.remote_config_fetch()
           = jsonb_build_object('values', '{}'::jsonb, 'version', v_now + 1, 'next_change_at', null, 'experiments', '[]'::jsonb),
         'fetch has no values';

  perform test.act_as('service_role');
  perform public.remote_config_rollback(v_now);
  perform test.act_as('postgres');
  assert test.snapshot() = v_before, 'and back';
end
$$;

\echo '== a rollback in a transaction that already changed the config is a version of its own'
select test.mark('a') \gset
begin;
update public.remote_config_parameters set description = 'before the rollback' where key = 'welcome_text';
select public.remote_config_rollback(test.marked('a')) as rolled \gset
commit;
do $$
begin
  assert (select description from public.remote_config_parameters where key = 'welcome_text') = 'Changed',
         'the change before it is undone too, back to what the version had';
  assert (select version from public.remote_config_settings) = test.marked('a') + 2, 'two versions: the change, then the rollback';
end
$$;

\echo '== a later table joins with one trigger, and rollback respects its foreign key'
-- No cascade: deleting a parameter needs its rows here gone first, and the
-- other way round when they come back.
create table public.remote_config_later (
  name          text primary key,
  parameter_key text not null references public.remote_config_parameters (key)
);
create trigger remote_config_history after insert or update or delete
  on public.remote_config_later for each row execute function public.remote_config_record_history();
insert into public.remote_config_parameters (key, value_type, default_value) values ('l_param', 'string', '"a"');
insert into public.remote_config_later values ('l1', 'l_param'), ('l2', 'welcome_text');
select test.mark('l'), set_config('test.snapl', (select jsonb_agg(to_jsonb(l) order by name)::text from public.remote_config_later l), false) as snapl \gset
delete from public.remote_config_later where name = 'l1';
delete from public.remote_config_parameters where key = 'l_param';
update public.remote_config_later set name = 'l2b' where name = 'l2';
insert into public.remote_config_parameters (key, value_type, default_value) values ('l_new', 'string', '"a"');
insert into public.remote_config_later values ('l3', 'l_new');
do $$
begin
  assert (select count(*) from public.remote_config_later) = 2, 'a delete, a rename and an insert later';
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('l'));
  perform test.act_as('postgres');
  assert (select jsonb_agg(to_jsonb(l) order by name) from public.remote_config_later l) = current_setting('test.snapl')::jsonb,
         'the child rows are back, after the parameter they reference';
  assert exists (select from public.remote_config_parameters where key = 'l_param')
     and not exists (select from public.remote_config_parameters where key = 'l_new'), 'and the parameters';
end
$$;
drop table public.remote_config_later;
delete from public.remote_config_parameters where key = 'l_param';

\echo '== a column added later: a rollback past it restores the other columns, and the new one takes its default or keeps its value'
-- Recorded with both triggers, as the header says. The second table makes the
-- first one referenced, so its rows are updated in place, not reinserted.
create table public.remote_config_schema (
  name  text primary key,
  label text not null
);
create trigger remote_config_lock before insert or update or delete
  on public.remote_config_schema for each statement execute function public.remote_config_record_history();
create trigger remote_config_history after insert or update or delete
  on public.remote_config_schema for each row execute function public.remote_config_record_history();
create table public.remote_config_schema_kid (
  id     text primary key,
  parent text not null references public.remote_config_schema (name)
);
insert into public.remote_config_schema values ('s1', 'a'), ('s2', 'b');
insert into public.remote_config_schema_kid values ('k1', 's1');
select test.mark('c0') \gset
-- s1 changes before the column came and again after it; s2 goes, s3 comes.
update public.remote_config_schema set label = 'a1' where name = 's1';
delete from public.remote_config_schema where name = 's2';
insert into public.remote_config_schema values ('s3', 'c');
alter table public.remote_config_schema
  add column enabled boolean not null default true,
  add column note text;
update public.remote_config_schema set label = 'a2', enabled = false, note = 'n' where name = 's1';
insert into public.remote_config_schema values ('s4', 'd', false, 'm');
select test.mark('c1'), set_config('test.snapc1', (select jsonb_agg(to_jsonb(t) order by name)::text from public.remote_config_schema t), false) as snapc1 \gset
do $$
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('c0'));
  perform test.act_as('postgres');
  assert (select jsonb_agg(to_jsonb(t) order by name) from public.remote_config_schema t)
           = '[{"name": "s1", "label": "a", "enabled": false, "note": "n"},
               {"name": "s2", "label": "b", "enabled": true, "note": null}]',
         'back past the column: s1 is updated in place and keeps its new columns, s2 comes back with their defaults';

  -- And forward again: the version before the rollback is one with the columns.
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('c1'));
  perform test.act_as('postgres');
  assert (select jsonb_agg(to_jsonb(t) order by name) from public.remote_config_schema t) = current_setting('test.snapc1')::jsonb,
         'the rollback undone, every column is as it was';
end
$$;
drop table public.remote_config_schema_kid;
drop table public.remote_config_schema;

\echo '== back to the first state: the history of a dropped table is skipped'
do $$
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('s1'));
  perform test.act_as('postgres');
  assert test.snapshot() = current_setting('test.snap1')::jsonb, 'every table is as it was at the version';
end
$$;

\echo '== identity and generated columns of a recorded table: rollback computes or restores them, and does not write them'
-- ident: an identity "always" key and a stored generated column, referenced by
-- ident_kid, so its rows are updated in place. ident_leaf: nothing references
-- it, so its rows are inserted again, with a second identity column that is
-- not the key.
create table public.remote_config_ident (
  id   bigint generated always as identity primary key,
  name text not null,
  size int generated always as (length(name)) stored
);
create table public.remote_config_ident_kid (
  id     int primary key,
  parent bigint not null references public.remote_config_ident (id)
);
create table public.remote_config_ident_leaf (
  name text primary key,
  seq  bigint generated always as identity
);
call test.record('remote_config_ident');
call test.record('remote_config_ident_leaf');
insert into public.remote_config_ident (name) values ('a'), ('bbb'), ('cc');
insert into public.remote_config_ident_leaf (name) values ('x'), ('y');
select test.mark('i0'),
       set_config('test.snapi', (select jsonb_agg(to_jsonb(t) order by id) from public.remote_config_ident t)::text, false) as snapi,
       set_config('test.snapl', (select jsonb_agg(to_jsonb(t) order by name) from public.remote_config_ident_leaf t)::text, false) as snapl \gset
delete from public.remote_config_ident where name = 'a';
update public.remote_config_ident set name = 'bbbb' where name = 'bbb';
insert into public.remote_config_ident (name) values ('new');
update public.remote_config_ident_leaf set name = 'z' where name = 'y';
delete from public.remote_config_ident_leaf where name = 'x';
do $$
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('i0'));
  perform test.act_as('postgres');
  assert (select jsonb_agg(to_jsonb(t) order by id) from public.remote_config_ident t) = current_setting('test.snapi')::jsonb,
         'the rows are back with their ids, and the generated size is computed again';
  assert (select jsonb_agg(to_jsonb(t) order by name) from public.remote_config_ident_leaf t) = current_setting('test.snapl')::jsonb,
         'the identity column that is not the key has its old values';
end
$$;
drop table public.remote_config_ident_kid;
drop table public.remote_config_ident;
drop table public.remote_config_ident_leaf;

\echo '== a recorded table with a timestamptz column: the sessions'' time zones do not matter to rollback'
create table public.remote_config_tz (
  id int primary key,
  at timestamptz not null,
  n  int not null
);
call test.record('remote_config_tz');
select test.mark('z0') \gset
set timezone = 'UTC';
insert into public.remote_config_tz values (1, '2026-01-01 10:00:00+00', 0);
select test.mark('z1') \gset
update public.remote_config_tz set n = 1;
set timezone = 'America/Sao_Paulo';
update public.remote_config_tz set n = 2;
reset timezone;
do $$
begin
  perform public.remote_config_rollback(test.marked('z1'));
  assert (select n from public.remote_config_tz) = 0, 'back to the row as the first session wrote it';
  perform public.remote_config_rollback(test.marked('z0'));
  assert not exists (select from public.remote_config_tz), 'and back to before it existed';
end
$$;
drop table public.remote_config_tz;

-- =============================================================================
-- Retention
-- =============================================================================

\echo '== the history keeps the last history_keep versions'
do $$
begin
  perform test.act_as('service_role');
  update public.remote_config_settings set history_keep = 3;
  perform test.act_as('postgres');
end
$$;
select test.mark('r') \gset
update public.remote_config_parameters set description = 'r1' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r2' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r3' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r4' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r5' where key = 'welcome_text';
do $$
declare
  v_r bigint := test.marked('r');
begin
  assert (select array_agg(distinct version order by version) from public.remote_config_history)
           = array[v_r + 3, v_r + 4, v_r + 5], 'only the last three versions are left';

  perform test.act_as('service_role');
  perform test.expect_error(format('select public.remote_config_rollback(%s)', v_r + 1), '22023');
  -- The oldest version still there is the one before the oldest kept.
  perform public.remote_config_rollback(v_r + 2);
  perform test.act_as('postgres');
  assert (select description from public.remote_config_parameters where key = 'welcome_text') = 'r2',
         'the oldest version kept can be restored';
end
$$;

\echo '== prune on demand applies a lower setting'
select test.mark('r') \gset
update public.remote_config_parameters set description = 'p1' where key = 'welcome_text';
do $$
declare
  v_rows  bigint := (select count(*) from public.remote_config_history);
  v_gone  bigint;
begin
  perform test.act_as('service_role');
  update public.remote_config_settings set history_keep = 1;
  assert (select count(*) from public.remote_config_history) = v_rows, 'lowering the setting alone prunes nothing';
  v_gone := public.remote_config_prune_history();
  assert v_gone > 0 and v_gone = v_rows - (select count(*) from public.remote_config_history), 'prune says how many it deleted';
  assert (select array_agg(distinct version) from public.remote_config_history) = array[test.marked('r') + 1],
         'only the last version is left';
  assert public.remote_config_prune_history() = 0, 'nothing more to prune';
  perform test.expect_error('update public.remote_config_settings set history_keep = 0', '23514');
  update public.remote_config_settings set history_keep = 100;
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Who changed it
-- =============================================================================

\echo '== auth.uid() when there is one, else the role that called'
-- An admin function, security definer, like an RPC an app would write.
create function test.admin_set(p_description text) returns void language sql security definer as $$
  update public.remote_config_parameters set description = p_description where key = 'welcome_text'
$$;
do $$
begin
  perform test.act_as('authenticated');
  perform test.jwt('{"sub": "11111111-1111-1111-1111-111111111111"}');
  perform test.admin_set('by user');
  perform test.jwt(null);
  perform test.admin_set('by role');
  perform test.act_as('postgres');
  assert (select array_agg(changed_by order by id) from (select * from public.remote_config_history order by id desc limit 2) h)
           = array['11111111-1111-1111-1111-111111111111', 'authenticated'],
         'the user, else the role, even through a security definer function';
end
$$;

\echo '== a JWT whose sub is not a uuid, on a database without the auth schema: no rule, fetch or write raises'
-- The ids of Clerk, Auth0 or Firebase. Rolled back, with the auth schema.
begin;
drop schema auth cascade;
insert into public.remote_config_user_lists (list, user_id) values ('beta_testers', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
insert into public.remote_config_parameters (key, value_type, default_value) values ('np_plan', 'string', '"free"');
insert into public.remote_config_conditions (name, priority, rule) values
  ('np_user',    94, '{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}}'),
  ('np_list',    93, '{"user_list": "beta_testers"}'),
  -- user_2abc is in bucket 6924 for the salt welcome: out at 69.24, in at 69.25.
  ('np_rollout', 92, '{"rollout": {"salt": "welcome", "percent": 69.24}}'),
  ('np_in',      91, '{"signed_in": true}');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('np_plan', 'np_user',    'string', '"user"'),
  ('np_plan', 'np_list',    'string', '"list"'),
  ('np_plan', 'np_rollout', 'string', '"rollout"'),
  ('np_plan', 'np_in',      'string', '"in"');
do $$
begin
  perform test.jwt('{"sub": "user_2abc", "role": "authenticated"}');
  assert public.remote_config_user_id() = 'user_2abc', 'the sub, as text';
  call test.rules($j$[
    [{"signed_in": true},  {}, true],
    [{"signed_in": false}, {}, false],
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}}, {}, false],
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}}, {"user": "user_2abc"}, false],
    [{"user_list": "beta_testers"}, {}, false],
    [{"user_list": "nobody"}, {}, false],
    [{"rollout": {"salt": "welcome", "percent": 69.24}}, {}, false],
    [{"rollout": {"salt": "welcome", "percent": 69.25}}, {}, true],
    [{"rollout": {"salt": "welcome", "percent": 69.25}}, {"install_id": "install-1"}, true],
    [{"rollout": {"salt": "welcome", "percent": 17.1}},  {"install_id": "install-1"}, false],
    [{"all": [{"signed_in": true}, {"platform": {"in": ["ios"]}}]}, {"platform": "ios"}, true]
  ]$j$);

  -- A uuid in capitals is still that user.
  perform test.jwt('{"sub": "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"}');
  call test.rules($j$[
    [{"user_list": "beta_testers"}, {}, true],
    [{"user": {"in": ["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]}}, {}, true]
  ]$j$);

  -- Through fetch, as an app calls it: every condition is evaluated.
  perform test.jwt('{"sub": "user_2abc", "role": "authenticated"}');
  perform test.act_as('authenticated');
  assert public.remote_config_fetch() -> 'values' ->> 'np_plan' = 'in', 'signed in, and nothing more';
  perform test.act_as('postgres');
  update public.remote_config_conditions set rule = '{"rollout": {"salt": "welcome", "percent": 69.25}}' where name = 'np_rollout';
  perform test.act_as('authenticated');
  assert public.remote_config_fetch() -> 'values' ->> 'np_plan' = 'rollout', 'in the rollout';
  perform test.act_as('postgres');

  -- A config write is recorded with that id, and with the role without one.
  perform test.act_as('authenticated');
  perform test.admin_set('by a third-party user');
  perform test.act_as('postgres');
  assert (select changed_by from public.remote_config_history order by id desc limit 1) = 'user_2abc',
         'the history has the id';
  perform test.jwt('{"role": "authenticated"}');
  perform test.act_as('authenticated');
  perform test.admin_set('by role');
  perform test.act_as('postgres');
  assert (select changed_by from public.remote_config_history order by id desc limit 1) = 'authenticated',
         'no sub, the role';

  -- An exposure is logged with that id as its unit, not the install id.
  insert into public.remote_config_parameters (key, value_type, default_value, experiment)
    values ('np_exp', 'string', '"control"', true);
  perform test.jwt('{"sub": "user_2abc", "role": "authenticated"}');
  perform test.act_as('authenticated');
  perform public.remote_config_log_exposures('{"np_exp": "control"}', 'install-1');
  perform test.act_as('postgres');
  assert (select unit from public.remote_config_exposures where parameter_key = 'np_exp') = 'user_2abc',
         'the unit is the user';
end
$$;
rollback;

\echo '== the user id: the claims first, the legacy setting next, and never an error'
do $$
declare
  v_claims text;
begin
  foreach v_claims in array array['', 'not json', '{"sub": ', '[1]', '"user_2abc"', '1', 'null', '{}',
                                  '{"sub": null}', '{"sub": ""}', '{"role": "anon"}'] loop
    perform set_config('request.jwt.claims', v_claims, true);
    assert public.remote_config_user_id() is null, format('claims %L are no one', v_claims);
    assert public.remote_config_rule_matches('{"signed_in": false}', '{}'), format('claims %L: signed out', v_claims);
    assert public.remote_config_fetch() is not null, format('claims %L: fetch works', v_claims);
  end loop;

  perform set_config('request.jwt.claims', '{"sub": 42}', true);
  assert public.remote_config_user_id() = '42', 'a number is its text';

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', 'legacy_1', true);
  assert public.remote_config_user_id() = 'legacy_1', 'the legacy setting, with no claims';
  perform set_config('request.jwt.claims', '{"role": "anon"}', true);
  assert public.remote_config_user_id() = 'legacy_1', 'the legacy setting, with claims that have no sub';
  perform set_config('request.jwt.claims', '{"sub": "user_2abc"}', true);
  assert public.remote_config_user_id() = 'user_2abc', 'the claims first';
  perform set_config('request.jwt.claim.sub', '', true);
  assert public.remote_config_user_id() = 'user_2abc', 'an empty legacy setting is none';
  perform test.jwt(null);
end
$$;

-- =============================================================================
-- Concurrent writers
-- =============================================================================

\echo '== two transactions that change the same rows in another order take turns, and both commit'
-- A second session through dblink, which the Postgres image ships. The first
-- changes cw_a, then waits for the other to be waiting, then changes cw_b. The
-- other changes cw_b alone. With the version row locked after the row, the
-- other one holds cw_b and waits for the version row while the first waits
-- for cw_b: a deadlock.
create extension dblink;
insert into public.remote_config_parameters (key, value_type, default_value)
  values ('cw_a', 'string', '"x"'), ('cw_b', 'string', '"y"');
select test.mark('cw') \gset
do $$
begin
  perform dblink_connect('cw', format('dbname=%s user=postgres application_name=cw', current_database()));
end
$$;
begin;
update public.remote_config_parameters set description = 'one' where key = 'cw_a';
do $$
begin
  perform dblink_send_query('cw', $q$update public.remote_config_parameters set description = 'two' where key = 'cw_b'$q$);
  for i in 1..200 loop
    exit when exists (select from pg_stat_activity where application_name = 'cw' and wait_event_type = 'Lock');
    perform pg_sleep(0.05);
  end loop;
  assert exists (select from pg_stat_activity where application_name = 'cw' and wait_event_type = 'Lock'),
         'the other session waits for us';
end
$$;
update public.remote_config_parameters set description = 'one b' where key = 'cw_b';
commit;
do $$
declare
  v_status text;
begin
  select status into v_status from dblink_get_result('cw') as r(status text);
  assert v_status = 'UPDATE 1', 'the other session committed its change';
  perform from dblink_get_result('cw') as r(status text);
  perform dblink_disconnect('cw');

  assert (select array_agg(description order by key) from public.remote_config_parameters where key like 'cw\_%')
           = array['one', 'two'], 'cw_a is the first one''s, cw_b the second one''s, which ran last';
  assert (select version from public.remote_config_settings) = test.marked('cw') + 2, 'two transactions, two versions';
  assert (select array_agg(version order by id) from public.remote_config_history where version > test.marked('cw'))
           = array[test.marked('cw') + 1, test.marked('cw') + 1, test.marked('cw') + 2],
         'the first one''s two changes share a version, the second one''s comes after';
  assert (select old_row ->> 'description' from public.remote_config_history where version = test.marked('cw') + 2) = 'one b',
         'the second one changed what the first left';
end
$$;
drop extension dblink;
delete from public.remote_config_parameters where key like 'cw\_%';

-- =============================================================================
-- Who may do what
-- =============================================================================

\echo '== anon and authenticated only fetch: the tables and the rule function are closed to them'
do $$
declare
  v_role text;
begin
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role);
    perform test.expect_error($q$select * from public.remote_config_parameters$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_conditions$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_conditional_values$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_user_lists$q$, '42501');
    perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                                 values ('all', 99, '{"all": []}')$q$, '42501');
    perform test.expect_error($q$update public.remote_config_parameters set default_value = '"x"'$q$, '42501');
    perform test.expect_error($q$delete from public.remote_config_conditional_values$q$, '42501');
    perform test.expect_error($q$insert into public.remote_config_user_lists (list, user_id)
                                 values ('beta_testers', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_rule_matches('{}', '{}')$q$, '42501');
    -- The history, the version and what undoes or trims it.
    perform test.expect_error($q$select * from public.remote_config_history$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_settings$q$, '42501');
    perform test.expect_error($q$update public.remote_config_settings set history_keep = 1$q$, '42501');
    perform test.expect_error($q$delete from public.remote_config_history$q$, '42501');
    perform test.expect_error($q$select nextval('public.remote_config_history_id_seq')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_rollback(0)$q$, '42501');
    perform test.expect_error($q$select public.remote_config_prune_history()$q$, '42501');
    perform test.expect_error($q$select public.remote_config_record_history()$q$, '42501');
    perform test.expect_error($q$select public.remote_config_user_id()$q$, '42501');
    perform test.expect_error($q$select public.remote_config_user_groups('user_2abc')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_rule_valid('{}')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_parse_version('1')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_parse_time('2000-01-01T00:00:00Z')$q$, '42501');
    -- Exposures: written through the function, never read or touched.
    perform test.expect_error($q$select * from public.remote_config_exposures$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_experiment_results$q$, '42501');
    perform test.expect_error($q$insert into public.remote_config_exposures (parameter_key, value, unit)
                                 values ('exp_b', '"x"', 'me')$q$, '42501');
    perform test.expect_error($q$delete from public.remote_config_exposures$q$, '42501');
    perform test.expect_error($q$select nextval('public.remote_config_exposures_id_seq')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_prune_exposures()$q$, '42501');
    perform test.expect_error($q$update public.remote_config_settings set exposures_keep_days = 1$q$, '42501');
    perform public.remote_config_log_exposures('{}', 'install-1');
    assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
           format('%s fetches the resolved values', v_role);
    assert public.remote_config_fetch() ->> 'version' is not null, format('%s fetches the version', v_role);
    perform test.act_as('postgres');
  end loop;
end
$$;

\echo '== service_role reads and writes the tables, and fetches'
do $$
begin
  perform test.act_as('service_role');
  perform from public.remote_config_parameters, public.remote_config_conditions,
               public.remote_config_conditional_values, public.remote_config_user_lists;
  insert into public.remote_config_user_lists (list, user_id) values ('server', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
  update public.remote_config_user_lists set list = 'servers';
  delete from public.remote_config_user_lists;
  insert into public.remote_config_parameters (key, value_type, default_value) values ('server', 'string', '"a"');
  -- The rule check runs as service_role: it needs the check's functions.
  insert into public.remote_config_conditions (name, priority, rule) values ('server', 99, '{"all": []}');
  perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                               values ('bad', 98, '{"region": {"in": ["BR"]}}')$q$, '23514');
  insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
    values ('server', 'server', 'string', '"b"');
  update public.remote_config_parameters set description = 'Server' where key = 'server';
  update public.remote_config_conditions set priority = 98 where name = 'server';
  update public.remote_config_conditional_values set value = '"c"' where condition_name = 'server';
  assert public.remote_config_fetch() -> 'values' ->> 'server' = 'c', 'service_role fetches';
  delete from public.remote_config_conditional_values where condition_name = 'server';
  delete from public.remote_config_conditions where name = 'server';
  delete from public.remote_config_parameters where key = 'server';

  -- The triggers write the history for a role that cannot touch it.
  assert (select bool_and(changed_by = 'service_role') from (select * from public.remote_config_history order by id desc limit 9) h),
         'its nine changes are in the history, by service_role';
  perform from public.remote_config_history, public.remote_config_settings;
  -- Exposures: read the results and delete old rows, but not write them.
  perform from public.remote_config_exposures, public.remote_config_experiment_results;
  delete from public.remote_config_exposures;
  perform public.remote_config_log_exposures('{}', 'install-1');
  perform test.expect_error($q$insert into public.remote_config_exposures (parameter_key, value, unit)
                               values ('exp_b', '"x"', 'me')$q$, '42501');
  perform test.expect_error($q$update public.remote_config_exposures set unit = 'me'$q$, '42501');
  perform test.expect_error($q$insert into public.remote_config_history (version, table_name, operation, changed_by)
                               values (1, 'x', 'INSERT', 'me')$q$, '42501');
  perform test.expect_error($q$update public.remote_config_history set changed_by = 'me'$q$, '42501');
  perform test.expect_error($q$delete from public.remote_config_history$q$, '42501');
  perform test.expect_error($q$update public.remote_config_settings set version = 0$q$, '42501');
  perform test.expect_error($q$insert into public.remote_config_settings (singleton) values (false)$q$, '42501');

  -- Only the database calls these (fetch, the triggers), with the default
  -- grants of an older project or without.
  perform test.expect_error($q$select public.remote_config_rule_matches('{}', '{}')$q$, '42501');
  perform test.expect_error($q$select public.remote_config_user_id()$q$, '42501');
  perform test.expect_error($q$select public.remote_config_user_groups('user_2abc')$q$, '42501');
  perform test.expect_error($q$select public.remote_config_record_history()$q$, '42501');
  perform test.expect_error($q$select public.remote_config_notify_changed()$q$, '42501');
  perform test.act_as('postgres');
  assert (select array_agg(proname::text order by proname) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'remote\_config\_%'
             and has_function_privilege('service_role', oid, 'execute'))
       = array['remote_config_fetch', 'remote_config_log_exposures', 'remote_config_parse_time',
               'remote_config_parse_version', 'remote_config_prune_exposures', 'remote_config_prune_history',
               'remote_config_rollback', 'remote_config_rule_valid'],
         'service_role executes what it needs, and nothing that only the database calls';
end
$$;

\echo '== running the script again over a populated install changes nothing'
create function test.footprint() returns jsonb language sql as $$
  select jsonb_build_object(
    'rows', test.snapshot() || jsonb_build_object(
      'settings', (select to_jsonb(s) from public.remote_config_settings s),
      'history', (select jsonb_agg(to_jsonb(h) order by id) from public.remote_config_history h),
      'exposures', (select jsonb_agg(to_jsonb(e) order by id) from public.remote_config_exposures e)),
    'functions', (select jsonb_object_agg(p.oid::regprocedure::text, p.proacl::text) from pg_proc p
                   where p.pronamespace = 'public'::regnamespace and p.proname like 'remote\_config\_%'),
    'relations', (select jsonb_object_agg(c.relname, c.relacl::text) from pg_class c
                   where c.relnamespace = 'public'::regnamespace and c.relname like 'remote\_config\_%'
                     and c.relkind in ('r', 'v', 'S')),
    'triggers', (select jsonb_agg(t.tgrelid::regclass::text || '.' || t.tgname order by t.tgrelid::regclass::text, t.tgname)
                   from pg_trigger t where not t.tgisinternal and t.tgrelid::regclass::text like 'remote\_config\_%'),
    'fetch', public.remote_config_fetch('{"platform": "android", "install_id": "i1"}'))
$$;
-- With the exposures key as 0.1.0 had it, a unique constraint on the value
-- itself, and rows in the table.
drop index public.remote_config_exposures_once_idx;
alter table public.remote_config_exposures
  add constraint remote_config_exposures_parameter_key_value_unit_seen_on_key unique (parameter_key, value, unit, seen_on);
insert into public.remote_config_parameters (key, value_type, default_value, experiment) values ('mig', 'string', '"a"', true);
insert into public.remote_config_exposures (parameter_key, value, unit) values
  ('mig', '"a"', 'mig-1'), ('mig', '"a"', 'mig-2'), ('gone', '1', 'mig-1');
select set_config('test.footprint', test.footprint()::text, false) as footprint \gset
\ir ../remote_config.sql
do $$
declare
  v_big jsonb := jsonb_build_object('blob', (select string_agg(md5(i::text), '') from generate_series(1, 100) i));
begin
  assert test.footprint() = current_setting('test.footprint')::jsonb,
         'the rows, history, privileges, triggers and the answer of fetch are as they were';
  assert public.remote_config_user_groups('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') = array['role:Manager', 'branch:9'],
         'the app''s groups function is still there';
  assert not exists (select from pg_constraint where conname = 'remote_config_exposures_parameter_key_value_unit_seen_on_key'),
         'the key on the value itself is gone';
  assert (select count(*) from pg_index where indrelid = 'public.remote_config_exposures'::regclass and indisunique) = 2
     and exists (select from pg_indexes where indexname = 'remote_config_exposures_once_idx'),
         'the primary key, and the unique index on the md5 of the value in place of the old key';

  -- The key still holds: what is there is not logged again, a new unit is, and a big value fits.
  perform test.act_as('anon');
  perform public.remote_config_log_exposures('{"mig": "a"}', 'mig-1');
  perform public.remote_config_log_exposures('{"mig": "a"}', 'mig-3');
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_exposures where parameter_key = 'mig') = 3,
         'mig-1 once, mig-2 once, and mig-3 once';
  insert into public.remote_config_exposures (parameter_key, value, unit) values ('big', v_big, 'mig-1');
  insert into public.remote_config_exposures (parameter_key, value, unit) values ('big', v_big, 'mig-1') on conflict do nothing;
  assert (select count(*) from public.remote_config_exposures where parameter_key = 'big') = 1, 'a big value, once';
  perform test.expect_error(format('insert into public.remote_config_exposures (parameter_key, value, unit) values (%L, %L, %L)',
                                   'mig', '"a"', 'mig-2'), '23505');
  delete from public.remote_config_exposures where unit like 'mig-%' or parameter_key = 'big';
  delete from public.remote_config_parameters where key = 'mig';
end
$$;

-- =============================================================================
-- Live updates
-- =============================================================================

-- Rolled back, so the other sections' data stays what it was.
begin;

-- How many messages the statement sends.
create function test.messages_sent_by(p_sql text) returns bigint language plpgsql as $$
begin
  truncate realtime.messages;
  execute p_sql;
  return (select count(*) from realtime.messages);
end
$$;

\echo '== a statement that changes a config table sends one empty private broadcast'
do $$
begin
  assert (select array_agg(tgrelid::regclass::text order by tgrelid::regclass::text) from pg_trigger
           where tgname = 'remote_config_changed' and tgenabled = 'O')
       = array['remote_config_conditional_values', 'remote_config_conditions', 'remote_config_parameters',
               'remote_config_user_lists'],
         'a trigger on each config table';

  -- Two rows, one message.
  assert test.messages_sent_by($q$insert into public.remote_config_parameters (key, value_type, default_value)
                                  values ('p1', 'string', '"a"'), ('p2', 'string', '"b"')$q$) = 1, 'parameters: insert';
  assert (select jsonb_agg(to_jsonb(m) - 'id') from realtime.messages m)
       = '[{"topic": "remote_config", "extension": "broadcast", "payload": {}, "event": "changed", "private": true}]',
         'an empty private broadcast on remote_config';
  assert test.messages_sent_by($q$update public.remote_config_parameters set description = 'd'$q$) = 1, 'parameters: update';
  -- The cascade into the values is a statement of its own: one more message.
  assert test.messages_sent_by($q$delete from public.remote_config_parameters where key in ('p1', 'p2')$q$) = 2, 'parameters: delete';

  assert test.messages_sent_by($q$insert into public.remote_config_conditions (name, priority, rule)
                                  values ('c1', 90, '{"all": []}'), ('c2', 91, '{"all": []}')$q$) = 1, 'conditions: insert';
  assert test.messages_sent_by($q$update public.remote_config_conditions set priority = priority + 10$q$) = 1, 'conditions: update';
  assert test.messages_sent_by($q$delete from public.remote_config_conditions where name in ('c1', 'c2')$q$) = 2, 'conditions: delete';

  assert test.messages_sent_by($q$update public.remote_config_conditional_values set value = value$q$) = 1, 'values: update';
  assert test.messages_sent_by($q$truncate public.remote_config_conditional_values$q$) = 1, 'values: truncate';

  assert test.messages_sent_by($q$insert into public.remote_config_user_lists values ('beta', gen_random_uuid())$q$) = 1, 'user lists: insert';

  assert test.messages_sent_by($q$insert into public.remote_config_exposures (parameter_key, value, unit)
                                  values ('exp_b', '"x"', 'me')$q$) = 0, 'an exposure sends nothing';
  assert test.messages_sent_by($q$select public.remote_config_fetch()$q$) = 0, 'a fetch sends nothing';
  assert test.messages_sent_by($q$select * from public.remote_config_parameters$q$) = 0, 'a read sends nothing';
end
$$;

\echo '== anon and authenticated receive on remote_config only, and cannot send'
do $$
declare
  v_role text;
begin
  truncate realtime.messages;
  insert into public.remote_config_user_lists values ('signal', gen_random_uuid());
  -- Not a broadcast, so the policy does not cover it.
  insert into realtime.messages (topic, extension, payload, event, private)
    values ('remote_config', 'presence', '{}', 'sync', true);
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role);
    perform set_config('realtime.topic', 'remote_config', true);
    assert (select count(*) from realtime.messages) = 1, format('%s receives the broadcast on remote_config', v_role);
    perform set_config('realtime.topic', 'other', true);
    assert (select count(*) from realtime.messages) = 0, format('%s receives nothing on another topic', v_role);
    perform set_config('realtime.topic', '', true);
    assert (select count(*) from realtime.messages) = 0, format('%s receives nothing without a topic', v_role);
    perform test.expect_error($q$insert into realtime.messages (topic, extension, payload, event, private)
                                 values ('remote_config', 'broadcast', '{}', 'changed', true)$q$, '42501');
    perform test.act_as('postgres');
  end loop;
end
$$;

rollback;

\echo 'All SQL tests passed.'
