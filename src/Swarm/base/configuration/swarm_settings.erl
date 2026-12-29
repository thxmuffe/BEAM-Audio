%% The Device's settings: one plain-text file a person can read and edit
%% (`user.device.config`, Erlang terms read with file:consult/1). Every change is
%% written soon after it happens: changes within ?DELAY ms share one write, and a
%% write replaces the file atomically, so after a crash the Device starts from
%% the last saved settings.
%%
%% BA_DEFAULT_SETTINGS names a master file of the same form (the builds copy the
%% repository's system.device.config) whose entries apply to every Device that has
%% not set them itself.
%%
%% Until 2026-12-28 both files were named device.config. A Device's own is moved to
%% the new name when it starts.
%%
%% It is also the single read path for launch configuration: environment
%% variables and ba_device application settings are read through env/1 and app/2,
%% and the file may override either ({environment,#{}} and {runtime,#{}}).
%% Identity seeds never enter the settings file.
-module(swarm_settings).
-behaviour(gen_server).
-export([component/1,set_device_apis/1]).
-export([start_link/0,get/2,put/2,update/3,flush/0,saved_file/1,configure/2,configured/3,rewrite/3,lookup/1,lookup_file/2]).
-export([env/1,env/2,app/1,app/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
%% Settings that apply at once.
-define(LIVE(K),(K=:=debug orelse K=:=bridge orelse K=:=reach)).
-define(TABLE,?MODULE).
-define(DEFAULTS,swarm_settings_defaults).
-define(DELAY,200).
%% Only from the launcher or Device context, never the settings file.
-define(SECRETS,["BA_IDENTITY_SEED"]).

start_link() -> swarm_device_scope:start_link(?MODULE).

%% A Device's own settings win; the master defaults (BA_DEFAULT_SETTINGS) fill in
%% what it has not set. Defaults are never written into the Device's file.
get(Key,Default) ->
    try ets:lookup(swarm_device_scope:table(?TABLE),Key) of
        [{_,V}] -> V;
        [] -> try ets:lookup(swarm_device_scope:table(?DEFAULTS),Key) of [{_,V}] -> V;[] -> Default catch error:badarg -> Default end
    catch error:badarg -> Default end.
%% Without a running settings owner (unit tests of single processes) a change
%% stays in the caller and is not saved.
put(Key,Value) -> case swarm_device_scope:where(?MODULE) of undefined -> ok;Pid -> gen_server:call(Pid,{put,Key,Value}) end.
%% Atomic read-modify-write for values shared by several writers.
update(Key,Fun,Default) ->
    case swarm_device_scope:where(?MODULE) of undefined -> Fun(Default);Pid -> gen_server:call(Pid,{update,Key,Fun,Default}) end.
%% `beamaudio config set`: one named setting from outside the Device.
%% ?LIVE names are plain settings; every other name goes into the {runtime,#{}} map.
%% Values are booleans, numbers or strings. Runtime keys are read when the
%% Device (or its engine) starts, so they need a restart; ?LIVE ones are not.
configure(Name,Value) ->
    case checked(Name,Value) of
        {ok,Key,V} -> gen_server:call(swarm_device_scope:ref(?MODULE),{configure,Key,V});
        Error -> Error
    end.
%% The value now in force ({ok,V}, or {ok,null} when nothing sets it), for `config get`.
lookup(Name) ->
    case checked_name(Name) of
        {ok,Key} when ?LIVE(Key) -> {ok,#{key => Key,value => get(Key,case Key of reach -> 0;_ -> false end)}};
        {ok,Key} -> {ok,#{key => Key,value => case app(Key) of {ok,V} -> json_value(V);_ -> null end}};
        Error -> Error
    end.
%% The value saved in a settings file of a Device that is not running.
lookup_file(Path,Name) ->
    case {checked_name(Name),read_all(Path)} of
        {{ok,Key},{ok,Terms}} when ?LIVE(Key) -> {ok,#{key => Key,value => proplists:get_value(Key,Terms,null)}};
        {{ok,Key},{ok,Terms}} ->
            Runtime=case lists:keyfind(runtime,1,Terms) of {_,M} when is_map(M) -> M;_ -> #{} end,
            {ok,#{key => Key,value => json_value(maps:get(runtime_key(Key,Runtime),Runtime,null))}};
        {{error,_}=E,_} -> E;
        {_,E} -> E
    end.
json_value(V) when is_boolean(V);is_number(V);V=:=null -> V;
json_value(V) when is_atom(V) -> atom_to_binary(V);
json_value(V) -> try unicode:characters_to_binary(V) catch _:_ -> iolist_to_binary(io_lib:format("~tp",[V])) end.
checked_name(Name) when is_binary(Name),byte_size(Name)>0,byte_size(Name)=<64 ->
    case re:run(Name,"^[a-z][a-z0-9_]*$",[{capture,none}]) of match -> {ok,setting_key(Name)};_ -> {error,invalid_setting_name} end;
checked_name(_) -> {error,invalid_setting_name}.
%% The same change applied to a list of settings terms.
configured(debug,V,Terms) -> lists:keystore(debug,1,Terms,{debug,V});
configured(Key,V,Terms) ->
    Own=case lists:keyfind(runtime,1,Terms) of {_,M} when is_map(M) -> M;_ -> #{} end,
    lists:keystore(runtime,1,Terms,{runtime,Own#{(runtime_key(Key,Own)) => V}}).
%% Change a settings file of a Device that is not running (e.g. the Mac app's).
rewrite(Path,Name,Value) ->
    case checked(Name,Value) of
        {ok,Key,V} ->
            case read_all(Path) of
                {ok,Terms} -> write(Path,configured(Key,V,Terms));
                Error -> Error
            end;
        Error -> Error
    end.
read_all(Path) ->
    case file:consult(Path) of
        {ok,Terms} -> {ok,[T || {K,_}=T <- Terms,is_atom(K)]};
        {error,enoent} -> {ok,[]};
        {error,Reason} -> {error,{unreadable,Reason}}
    end.
%% A configuration name must never allocate an atom. Preserve legacy atom
%% keys and keep new names readable even after their module is loaded.
setting_key(Name) ->
    try binary_to_existing_atom(Name) catch error:badarg -> Name end.

runtime_key(Key,Map) when is_atom(Key) ->
    Name=atom_to_binary(Key),
    case is_map_key(Name,Map) of true -> Name;false -> Key end;
runtime_key(Name,Map) ->
    case is_map_key(Name,Map) of true -> Name;false -> setting_key(Name) end.

checked(Name,Value) ->
    case checked_name(Name) of
        {ok,reach} when is_integer(Value),Value>=0,Value=<8 -> {ok,reach,Value};
        {ok,reach} -> {error,reach_must_be_0_to_8};
        {ok,K} when ?LIVE(K),is_boolean(Value) -> {ok,K,Value};
        {ok,debug} -> {error,debug_must_be_true_or_false};
        {ok,bridge} -> {error,bridge_must_be_true_or_false};
        {ok,K} when is_boolean(Value);is_number(Value) -> {ok,K,Value};
        {ok,K} when is_binary(Value) -> {ok,K,unicode:characters_to_list(Value)};
        {ok,_} -> {error,value_must_be_boolean_number_or_string};
        Error -> Error
    end.
%% Write now (for tests and orderly shutdown).
flush() -> gen_server:call(swarm_device_scope:ref(?MODULE),flush).

%% An environment variable, unless the file overrides it. Same return values as os:getenv/1,2.
env(Name) -> env(Name,false).
env(Name,Default) ->
    case swarm_device_scope:environment(Name) of
        {ok,Value} -> Value;
        undefined -> configured_env(Name,Default)
    end.
configured_env(Name,Default) ->
    case lists:member(Name,?SECRETS) of
        true -> os:getenv(Name,Default);
        false ->
            case maps:find(Name,get(environment,#{})) of
                {ok,V} when is_list(V) -> V;
                _ -> os:getenv(Name,Default)
            end
    end.
%% A ba_device application setting, unless the file overrides it.
app(Key) ->
    Runtime=get(runtime,#{}),
    case maps:find(runtime_key(Key,Runtime),Runtime) of
        {ok,V} -> {ok,V};
        error when is_atom(Key) -> application:get_env(ba_device,Key);
        error -> undefined
    end.
app(Key,Default) -> case app(Key) of {ok,V} -> V;undefined -> Default end.

%% A part the application environment names for a lower part to call, such as
%% gossip_owners or session_reports, so the lower part never names it. Loads
%% the application description when nothing has started it, as in tests.
component(Key) ->
    case swarm_device_scope:current() of
        default -> application_component(Key);
        {device,_,Index} -> ets:lookup_element(Index,{component,Key},2)
    end.

%% Runtime registration is never written to user.device.config.
set_device_apis(Providers) ->
    case swarm_device_scope:current() of
        default -> application:set_env(ba_device,device_apis,Providers);
        {device,_,Index} -> true=ets:insert(Index,{{component,device_apis},Providers}),ok
    end.

application_component(Key) ->
    case application:get_env(ba_device,Key) of
        {ok,V} -> V;
        undefined -> _=application:load(ba_device),{ok,V}=application:get_env(ba_device,Key),V
    end.

%% Device-wide, beside identity and other private state; none when the runtime is ephemeral.
path() ->
    case swarm_device_scope:environment("BA_STATE_DIR") of
        undefined -> settings_path(os:getenv("BA_STATE_DIR"));
        {ok,Dir} -> settings_path(Dir)
    end.
settings_path(Path) ->
    case Path of
        false -> undefined;
        "" -> undefined;
        Dir -> filename:join(Dir,"user.device.config")
    end.
%% The settings file in Dir of a Device that is not running: under its earlier
%% name until a build that knows the new one starts it.
saved_file(Dir) ->
    New=filename:join(Dir,"user.device.config"),Old=earlier(New),
    case not filelib:is_regular(New) andalso filelib:is_regular(Old) of true -> Old;false -> New end.
earlier(Path) -> filename:join(filename:dirname(Path),"device.config").

init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    process_flag(trap_exit,true),
    swarm_device_scope:new_table(?TABLE,[named_table,protected,set,{read_concurrency,true}]),
    swarm_device_scope:new_table(?DEFAULTS,[named_table,protected,set,{read_concurrency,true}]),
    ets:insert(swarm_device_scope:table(?DEFAULTS),defaults(os:getenv("BA_DEFAULT_SETTINGS"))),
    %% Headless releases override the shared master, never saved Device settings.
    case code:priv_dir(ba_device) of
        {error,bad_name} -> ok;
        Dir ->
            Profile=filename:join(Dir,"release.config"),
            case filelib:is_regular(Profile) of
                true -> ets:insert(swarm_device_scope:table(?DEFAULTS),defaults(Profile));
                false -> ok
            end
    end,
    move_earlier(path()),
    ets:insert(swarm_device_scope:table(?TABLE),read(path())),
    {ok,#{timer => undefined,revision => 0,saved => 0,writer => undefined,flush => []}}.

handle_call({put,Key,Value},_,S) -> {reply,ok,put_value(Key,Value,S)};
handle_call({update,Key,Fun,Default},_,S) ->
    Value=Fun(get(Key,Default)),{reply,Value,put_value(Key,Value,S)};
handle_call({configure,Key,V},_,S) ->
    {Scope,New}=case Key of
        _ when ?LIVE(Key) -> {plain,V};
        _ -> {runtime,case ets:lookup(swarm_device_scope:table(?TABLE),runtime) of [{_,M}] when is_map(M) -> M#{(runtime_key(Key,M)) => V};_ -> #{Key => V} end}
    end,
    Stored=case Scope of plain -> Key;runtime -> runtime end,
    {reply,{ok,#{key => Key,value => V,scope => Scope,restart_required => Scope=:=runtime}},put_value(Stored,New,S)};
handle_call(flush,From,#{revision := Revision,flush := Waiters}=S) ->
    {noreply,start_write(cancel_write(S#{flush := [{Revision,From}|Waiters]}))};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({timeout,Timer,write},#{timer := Timer}=S) -> {noreply,start_write(S#{timer := undefined})};
handle_info({'DOWN',Ref,process,_,Result},#{writer := {Ref,Written},flush := Waiters}=S) ->
    Reply=case Result of {written,Outcome} -> Outcome;_ -> {error,settings_not_saved} end,
    {Done,Pending}=lists:partition(fun({Revision,_}) -> Revision=<Written end,Waiters),
    [gen_server:reply(From,Reply) || {_,From} <- Done],
    Next=S#{writer := undefined,saved := Written,flush := Pending},
    {noreply,case Pending of
        [_|_] -> start_write(Next);
        [] -> later(Next)
    end};
handle_info(_,S) -> {noreply,S}.
terminate(_,S) ->
    Written=case maps:get(writer,S) of
        {Ref,Revision} ->
            receive {'DOWN',Ref,process,_,{written,ok}} -> Revision;
                    {'DOWN',Ref,process,_,_} -> maps:get(saved,S)
            end;
        undefined -> maps:get(saved,S)
    end,
    [write(path(),ets:tab2list(swarm_device_scope:table(?TABLE))) || maps:get(revision,S)>Written],ok.

cancel_write(#{timer := undefined}=S) -> S;
cancel_write(#{timer := Timer}=S) ->
    _=erlang:cancel_timer(Timer),S#{timer := undefined}.
start_write(#{writer := undefined,revision := Revision}=S) ->
    Path=path(),Terms=ets:tab2list(swarm_device_scope:table(?TABLE)),
    {_,Ref}=spawn_opt(fun() -> exit({written,write(Path,Terms)}) end,[link,monitor]),
    S#{writer := {Ref,Revision}};
start_write(S) -> S.

%% A consent event can precede the button's settings write. Notify after
%% the value is visible so the audio Worker cannot miss that last change.
put_value(Key,Value,S) ->
    Old=get(Key,undefined),
    Modified=ets:lookup(swarm_device_scope:table(?TABLE),Key)=/=[{Key,Value}],
    ets:insert(swarm_device_scope:table(?TABLE),{Key,Value}),
    [swarm_published_state:notify(swarm_settings_view) || Value=/=Old,
        lists:member(Key,[mic_live,muted,bridge,reach,saved_sessions])],
    case lists:member(Key,[mic_live,muted,bridge,reach]) andalso Value=/=Old of
        true -> swarm_published_state:notify_all(audio_changed);
        false -> ok
    end,
    case Modified of true -> later(S#{revision := maps:get(revision,S)+1});false -> S end.

later(#{timer := undefined,writer := undefined,revision := Revision,saved := Saved}=S) when Revision>Saved ->
    S#{timer := erlang:start_timer(?DELAY,self(),write)};
later(S) -> S.

%% The master settings file (a plain-text copy of the repository's
%% src/Swarm/base/configuration/system.device.config). Never changed or renamed here.
defaults(false) -> [];
defaults("") -> [];
defaults(Path) ->
    case file:consult(Path) of
        {ok,Terms} -> [T || {K,_}=T <- Terms,is_atom(K)];
        {error,Reason} -> logger:error("Default settings file ~ts is unreadable (~p); ignored",[Path,Reason]),[]
    end.

%% Mac builds copied the whole master into the Device's file. Launch configuration
%% still equal to the master is left out, so later masters reach the Device.
move_earlier(undefined) -> ok;
move_earlier(Path) ->
    Old=earlier(Path),
    case saved_file(filename:dirname(Path)) of
        Old ->
            Own=[T || {K,_}=T <- read(Old),not (lists:member(K,[runtime,environment]) andalso
                                                ets:lookup(swarm_device_scope:table(?DEFAULTS),K)=:=[T])],
            case filelib:is_regular(Old) andalso write(Path,Own) of ok -> _=file:delete(Old),ok;_ -> ok end;
        _ -> ok
    end.

read(undefined) -> [];
read(Path) ->
    case file:consult(Path) of
        {ok,Terms} -> [T || {K,_}=T <- Terms,is_atom(K)];
        {error,enoent} -> [];
        {error,Reason} ->
            %% Keep the unreadable file for the person to fix; start from defaults.
            logger:error("Settings file ~ts is unreadable (~p); kept as .broken",[Path,Reason]),
            _=file:rename(Path,Path++".broken"),[]
    end.

write(undefined,_) -> ok;
write(Path,Unsorted) ->
    Terms=lists:sort(Unsorted),
    Text=[<<"%% BEAM Audio Device settings. Plain Erlang terms; edit with care while the app is closed.\n">>,
          [io_lib:format("~tp.~n",[T]) || T <- Terms]],
    Temp=Path++".tmp",
    try
        ok=filelib:ensure_dir(Path),
        {ok,F}=file:open(Temp,[write,binary,raw]),
        try ok=file:change_mode(Temp,8#600),ok=file:write(F,unicode:characters_to_binary(Text)),ok=file:sync(F)
        after ok=file:close(F) end,
        ok=file:rename(Temp,Path)
    catch Class:Reason ->
        logger:error("Settings not saved to ~ts: ~p:~p",[Path,Class,Reason]),{error,settings_not_saved}
    end.
