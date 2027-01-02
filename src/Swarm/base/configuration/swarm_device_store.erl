%% Small local checkpoints, owned by the worker writing each record.
%% A persistent Device keeps its identity seed in a separate owner-only file.
-module(swarm_device_store).
-include_lib("kernel/include/file.hrl").
-export([private_dir/1,identity/1]).
-export([load/2, save/2,forget_session/1,write_json/2,replace_json/2]).
-export([mark_temporary/1,erase_temporary/1,temporary/0]).

load(Name, Default) ->
    case transient(Name) of
        true ->
            try ets:lookup(swarm_session_scope:table(swarm_session_state),Name) of [{_,Data}] -> Data;[] -> Default
            catch error:badarg -> Default end;
        false -> load_file(Name,Default)
    end.
load_file(Name,Default) ->
    case path(Name) of
        undefined -> Default;
        Path ->
            case file:read_file(Path) of
                {error, enoent} -> Default;
                {ok, Bytes} ->
                    %% Only the current format is read; anything else is
                    %% dropped and the record starts empty.
                    case decode(Name, Bytes) of
                        #{version := 2, data := Data} -> Data;
                        _ -> Default
                    end;
                {error, Reason} -> error({device_state_read_failed, Name, Reason})
            end
    end.
%% A record naming atoms this build does not have ([safe] refuses it) is from
%% another format: dropped.
decode(Name, Bytes) ->
    try binary_to_term(Bytes, [safe])
    catch error:badarg ->
        logger:warning("Ignoring an unreadable saved record (~ts).",[Name]),
        stale
    end.

save(Name, Data) ->
    case transient(Name) of
        true -> ets:insert(swarm_session_scope:table(swarm_session_state),{Name,Data}),ok;
        false -> save_file(Name,Data)
    end.
save_file(Name,Data) ->
    case path(Name) of
        undefined -> ok;
        Path ->
            ok = filelib:ensure_dir(Path),
            Temp = Path ++ ".tmp",
            {ok, File} = file:open(Temp, [write, binary, raw]),
            try
                ok = file:change_mode(Temp, 8#600),
                ok = file:write(File, term_to_binary(#{version => 2, data => Data})),
                ok = file:sync(File)
            after
                ok = file:close(File)
            end,
            ok = file:rename(Temp, Path)
    end.

%% Called by the Session owner after stopping its workers, or for a closed
%% scope. Forget clears the stable Session profile even before audio modules load.
forget_session(Session) ->
    case swarm_session_scope:current() of
        Session when is_binary(Session) ->
            [case path(Name) of
                 undefined -> ok;
                 Path -> case file:delete(Path) of ok -> ok;{error,enoent} -> ok end
             end || Name <- [session_audio,session_alignment]],ok;
        _ -> ok
    end,
    [swarm_settings:update(Key,fun(All) -> maps:remove(Session,All) end,#{}) ||
        Key <- [output_delays,avoided_neighbours],is_map_key(Session,swarm_settings:get(Key,#{}))],
    Saved=load(held_privileges,#{}),
    case maps:is_key(Session,Saved) of
        true -> ok=save(held_privileges,maps:remove(Session,Saved));
        false -> ok
    end,
    case load(session_connection,undefined) of
        #{session := Session} -> save(session_connection,undefined);
        _ -> ok
    end.

%% A temporary Session (a job's) keeps everything under its own folder, marked,
%% so that it can be removed whole: when it closes, or at the next start.
-define(MARK,"temporary").
mark_temporary(Session) ->
    case folder(Session) of
        false -> ok;
        Folder -> Mark=filename:join(Folder,?MARK),ok=filelib:ensure_dir(Mark),ok=file:write_file(Mark,<<>>)
    end.
%% Only once nothing of the Session runs, or it would write its files again.
erase_temporary(Session) ->
    [swarm_settings:update(Key,fun(All) -> maps:remove(Session,All) end,#{}) ||
        Key <- [output_delays,avoided_neighbours],is_map_key(Session,swarm_settings:get(Key,#{}))],
    case folder(Session) of
        false -> ok;
        Folder -> case file:del_dir_r(Folder) of ok -> ok;{error,enoent} -> ok end
    end.
%% The temporary Sessions whose folders are still there.
temporary() ->
    case swarm_settings:env("BA_STATE_DIR") of
        false -> [];
        Root -> [list_to_binary(filename:basename(filename:dirname(Mark)))
                 || Mark <- filelib:wildcard(filename:join([Root,"sessions","*",?MARK]))]
    end.
folder(Session) ->
    case swarm_settings:env("BA_STATE_DIR") of
        false -> false;
        Root -> filename:join([Root,"sessions",binary_to_list(Session)])
    end.

path(Name) ->
    case swarm_session_scope:state_directory(Name) of
        false -> undefined; % Existing command-line/probe profiles remain ephemeral.
        Directory ->
            %% Never persist membership under an identity that cannot be restored.
            true = swarm_settings:env("BA_IDENTITY_SEED") =/= false,
            filename:join(Directory, atom_to_list(Name) ++ ".term")
    end.

%% Live records never read/write device files, including old Session snapshots.
transient(Name) ->
    lists:member(Name,[session_authority,session_member,receptions,session_time_policy,
                      session_time_cache,audio_subscriptions,session_exclusions,session_avoid]).

write_json(Path,Map) ->
    case file:open(Path,[write,binary,exclusive]) of
        {ok,F} -> ok=file:change_mode(Path,8#600),
            try file:write(F,json:encode(Map)) after file:close(F) end;
        Error -> Error
    end.
%% Atomic update of a record this runtime already owns (temporary file + rename).
replace_json(Path,Map) ->
    Suffix=binary_to_list(swarm_hex:random(8)),
    Tmp=Path++"."++Suffix++".tmp",
    case write_json(Tmp,Map) of
        ok -> case file:rename(Tmp,Path) of ok -> ok;E -> _=file:delete(Tmp),E end;
        E -> _=file:delete(Tmp),E
    end.

%% POSIX mode bits are the owner-only check on Unix. On Windows the per-user
%% profile directory's ACL protects these files; OTP reports only read-only there.
posix() -> element(1,os:type())=:=unix.
private_dir(D) ->
    ok=filelib:ensure_dir(filename:join(D,"placeholder")),
    case file:read_link_info(D) of
        {ok,#file_info{type=directory}} -> case posix() of true -> ok=file:change_mode(D,8#700);false -> ok end;
        _ -> error(unsafe_state_directory)
    end.
identity(D) ->
    File=filename:join(D,"identity.seed"),
    case file:open(File,[write,binary,exclusive]) of
        {ok,F} -> ok=file:change_mode(File,8#600),Seed=crypto:strong_rand_bytes(32),ok=file:write(F,Seed),ok=file:close(F);
        {error,eexist} -> ok;
        {error,R} -> error({identity_file,R})
    end,
    {ok,#file_info{type=regular,mode=Mode}}=file:read_link_info(File),
    true=not posix() orelse Mode band 8#077=:=0,
    {ok,<<Seed0:32/binary>>}=file:read_file(File),binary:encode_hex(Seed0).
