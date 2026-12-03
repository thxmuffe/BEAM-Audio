%% The Device's settings: one plain-text file a person can read and edit
%% (`device.config`, Erlang terms read with file:consult/1). Every change is
%% written soon after it happens: changes within ?DELAY ms share one write, and a
%% write replaces the file atomically, so after a crash the Device starts from
%% the last saved settings.
%%
%% BA_DEFAULT_SETTINGS names a master file of the same form (the builds copy the
%% repository's device.config) whose entries apply to every Device that has
%% not set them itself.
%%
%% It is also the single read path for launch configuration: environment
%% variables and ba_device application settings are read through env/1 and app/2,
%% and the file may override either ({environment,#{}} and {runtime,#{}}).
%% Secrets never pass through here.
-module(ba_settings).
-behaviour(gen_server).
-export([start_link/0,get/2,put/2,update/3,flush/0]).
-export([env/1,env/2,app/1,app/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-define(TABLE,?MODULE).
-define(DEFAULTS,ba_settings_defaults).
-define(DELAY,200).
%% Read from the process environment only; never from or into the file.
-define(SECRETS,["BA_IDENTITY_SEED"]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).

%% A Device's own settings win; the master defaults (BA_DEFAULT_SETTINGS) fill in
%% what it has not set. Defaults are never written into the Device's file.
get(Key,Default) ->
    try ets:lookup(?TABLE,Key) of
        [{_,V}] -> V;
        [] -> try ets:lookup(?DEFAULTS,Key) of [{_,V}] -> V;[] -> Default catch error:badarg -> Default end
    catch error:badarg -> Default end.
%% Without a running settings owner (unit tests of single processes) a change
%% stays in the caller and is not saved.
put(Key,Value) -> case whereis(?MODULE) of undefined -> ok;_ -> gen_server:call(?MODULE,{put,Key,Value}) end.
%% Atomic read-modify-write for values shared by several writers.
update(Key,Fun,Default) ->
    case whereis(?MODULE) of undefined -> Fun(Default);_ -> gen_server:call(?MODULE,{update,Key,Fun,Default}) end.
%% Write now (for tests and orderly shutdown).
flush() -> gen_server:call(?MODULE,flush).

%% An environment variable, unless the file overrides it. Same return values as os:getenv/1,2.
env(Name) -> env(Name,false).
env(Name,Default) ->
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
    case maps:find(Key,get(runtime,#{})) of
        {ok,V} -> {ok,V};
        error -> application:get_env(ba_device,Key)
    end.
app(Key,Default) -> case app(Key) of {ok,V} -> V;undefined -> Default end.

%% Device-wide, beside identity and other private state; none when the runtime is ephemeral.
path() ->
    case os:getenv("BA_STATE_DIR") of
        false -> undefined;
        "" -> undefined;
        Dir -> filename:join(Dir,"device.config")
    end.

init([]) ->
    process_flag(trap_exit,true),
    ets:new(?TABLE,[named_table,protected,set,{read_concurrency,true}]),
    ets:new(?DEFAULTS,[named_table,protected,set,{read_concurrency,true}]),
    ets:insert(?DEFAULTS,defaults(os:getenv("BA_DEFAULT_SETTINGS"))),
    ets:insert(?TABLE,read(path())),
    {ok,#{timer => undefined,dirty => false}}.

handle_call({put,Key,Value},_,S) -> {reply,ok,put_value(Key,Value,S)};
handle_call({update,Key,Fun,Default},_,S) ->
    Value=Fun(get(Key,Default)),{reply,Value,put_value(Key,Value,S)};
handle_call(flush,_,S) -> {reply,write(path()),S#{dirty := false}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(write,S) -> _=write(path()),{noreply,S#{timer := undefined,dirty := false}};
handle_info(_,S) -> {noreply,S}.
terminate(_,#{dirty := true}) -> _=write(path()),ok;
terminate(_,_) -> ok.

%% A consent event can precede the button's settings write. Notify after
%% the value is visible so the audio Worker cannot miss that last change.
put_value(Key,Value,S) ->
    Old=get(Key,undefined),
    ets:insert(?TABLE,{Key,Value}),
    case (Key=:=mic_live orelse Key=:=muted) andalso Value=/=Old of
        true -> [gen_server:cast(P,audio_changed) || P <- [ba_session_device_handler|ba_session_scope:all(ba_session_device_handler)]];
        false -> ok
    end,
    later(S).

later(#{timer := undefined}=S) -> S#{timer := erlang:send_after(?DELAY,self(),write),dirty := true};
later(S) -> S#{dirty := true}.

%% The master settings file (a plain-text copy of the repository's
%% src/device/configuration/device.config). Never changed or renamed here.
defaults(false) -> [];
defaults("") -> [];
defaults(Path) ->
    case file:consult(Path) of
        {ok,Terms} -> [T || {K,_}=T <- Terms,is_atom(K)];
        {error,Reason} -> logger:error("Default settings file ~ts is unreadable (~p); ignored",[Path,Reason]),[]
    end.

%% The file was called settings.config until 2026-12-03: a Device that has the old
%% one and no device.config keeps its settings under the new name.
migrate(Path) ->
    Old=filename:join(filename:dirname(Path),"settings.config"),
    case filelib:is_regular(Path) orelse not filelib:is_regular(Old) of
        true -> ok;
        false -> ok=file:rename(Old,Path)
    end.

read(undefined) -> [];
read(Path) ->
    migrate(Path),
    case file:consult(Path) of
        {ok,Terms} -> [T || {K,_}=T <- Terms,is_atom(K)];
        {error,enoent} -> [];
        {error,Reason} ->
            %% Keep the unreadable file for the person to fix; start from defaults.
            logger:error("Settings file ~ts is unreadable (~p); kept as .broken",[Path,Reason]),
            _=file:rename(Path,Path++".broken"),[]
    end.

write(undefined) -> ok;
write(Path) ->
    Terms=lists:sort(ets:tab2list(?TABLE)),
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
