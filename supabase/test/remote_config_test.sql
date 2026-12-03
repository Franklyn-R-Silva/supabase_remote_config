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
-- The rule function before p_depth, the priority constraint before it was
-- deferrable, and no check on the rule, with a rule that check would refuse.
create function public.remote_config_rule_matches(p_rule jsonb, p_context jsonb) returns boolean
  language sql as 'select false';
alter table public.remote_config_conditions
  drop constraint remote_config_conditions_priority_key,
  add constraint remote_config_conditions_priority_key unique (priority),
  drop constraint remote_config_conditions_rule_valid;
insert into public.remote_config_conditions (name, priority, rule) values ('legacy', 1, '{"region": {"in": ["BR"]}}');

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

do $$
begin
  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'remote\_config\_%') = 6,
         'six functions, no duplicates';
  assert (select bool_and(relrowsecurity) from pg_class
           where oid in ('public.remote_config_parameters'::regclass,
                         'public.remote_config_conditions'::regclass,
                         'public.remote_config_conditional_values'::regclass,
                         'public.remote_config_user_lists'::regclass)),
         'RLS on every table';
  assert (select count(*) from pg_policies where tablename like 'remote\_config\_%') = 0,
         'no policies';
  assert exists (select from pg_constraint where conname = 'remote_config_conditions_rule_valid'),
         'the rule check is installed';
  assert (select provolatile from pg_proc where proname = 'remote_config_rule_matches') = 's',
         'the rule function reads the clock and the JWT: stable, not immutable';
  assert (select count(*) from pg_policies where schemaname = 'realtime' and tablename = 'messages') = 1,
         'one policy on realtime.messages, however often the script runs';
  assert public.remote_config_fetch() = '{"values": {}}', 'no parameters yet: an empty values object';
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
  v_defaults jsonb := '{"values": {"welcome_text": "Hello", "max_items": 10, "new_ui": false, "theme": {"color": "blue"}}}';
begin
  assert public.remote_config_fetch('{"platform": "web"}') = v_defaults, 'web gets the defaults';
  assert public.remote_config_fetch() = v_defaults, 'no context gets the defaults';
  assert public.remote_config_fetch(null) = v_defaults, 'a null context gets the defaults';
  assert public.remote_config_fetch('"android"') = v_defaults, 'a context that is not an object gets the defaults';
  assert public.remote_config_fetch('{"platform": "Android"}') = v_defaults, 'platforms are compared exactly';
end
$$;

\echo '== the highest-priority matching condition with a value wins'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android"}')
           = '{"values": {"welcome_text": "Hello, Android", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}}',
         'android: its own condition beats mobile, and mobile still gives max_items';
  assert public.remote_config_fetch('{"platform": "ios"}')
           = '{"values": {"welcome_text": "Hello, mobile", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}}',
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
  assert public.remote_config_fetch('{"platform": "android", "app_version": "2.10.0"}')
           = '{"values": {"welcome_text": "Hello, v2", "max_items": 20, "new_ui": true, "theme": {"color": "blue"}}}',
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
    {"time": {"after": "2026-12-24T00:00:00Z"}}, {"time": {"before": "2027-01-02T00:00:00+02:00"}},
    {"time": {"after": "2026-12-24T00:00:00Z", "before": "2027-01-02T00:00:00Z"}}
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
    {"signed_in": "true"}, {"signed_in": 1}, {"signed_in": null},
    {"time": {}}, {"time": "2026-12-24T00:00:00Z"}, {"time": {"at": "2026-12-24T00:00:00Z"}},
    {"time": {"after": "2026-12-24T00:00:00Z", "x": 1}}, {"time": {"after": "2026-12-24"}},
    {"time": {"after": "2026-12-24T00:00:00"}}, {"time": {"after": "2026-12-32T00:00:00Z"}},
    {"time": {"after": "yesterday"}}, {"time": {"after": 1}}, {"time": {"after": null}},
    {"time": {"after": "2026-12-24T00:00:00Z", "before": "tomorrow"}}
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
    perform test.expect_error($q$select public.remote_config_rule_valid('{}')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_parse_version('1')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_parse_time('2000-01-01T00:00:00Z')$q$, '42501');
    assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
           format('%s fetches the resolved values', v_role);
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
  perform test.act_as('postgres');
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
