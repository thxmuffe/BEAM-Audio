%% Small local checkpoints, owned by the worker writing each record.
%% The identity key pair is in ba_authentication; nothing secret is stored here.
-module(ba_device_store).
-export([load/2, save/2,forget_session/1,write_json/2,replace_json/2]).

load(Name, Default) ->
    case transient(Name) of
        true ->
            try ets:lookup(ba_session_scope:table(ba_session_state),Name) of [{_,Data}] -> Data;[] -> Default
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
        true -> ets:insert(ba_session_scope:table(ba_session_state),{Name,Data}),ok;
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
    case ba_session_scope:current() of
        Session when is_binary(Session) ->
            [case path(Name) of
                 undefined -> ok;
                 Path -> case file:delete(Path) of ok -> ok;{error,enoent} -> ok end
             end || Name <- [session_audio,session_alignment]],ok;
        _ -> ok
    end,
    Saved=load(held_privileges,#{}),
    case maps:is_key(Session,Saved) of
        true -> ok=save(held_privileges,maps:remove(Session,Saved));
        false -> ok
    end,
    case load(session_connection,undefined) of
        #{session := Session} -> save(session_connection,undefined);
        _ -> ok
    end.

path(Name) ->
    case ba_session_scope:state_directory(Name) of
        false -> undefined; % Existing command-line/probe profiles remain ephemeral.
        Directory ->
            %% Never persist membership under an identity that cannot be restored.
            true = ba_settings:env("BA_IDENTITY_SEED") =/= false,
            filename:join(Directory, atom_to_list(Name) ++ ".term")
    end.

%% Live records never read/write device files, including old Session snapshots.
transient(Name) ->
    lists:member(Name,[session_authority,session_member,receptions,session_time_policy,
                      session_time_cache,audio_subscriptions,session_exclusions]).

write_json(Path,Map) ->
    case file:open(Path,[write,binary,exclusive]) of
        {ok,F} -> ok=file:change_mode(Path,8#600),
            try file:write(F,json:encode(Map)) after file:close(F) end;
        Error -> Error
    end.
%% Atomic update of a record this runtime already owns (temporary file + rename).
replace_json(Path,Map) ->
    Suffix=binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    Tmp=Path++"."++Suffix++".tmp",
    case write_json(Tmp,Map) of
        ok -> case file:rename(Tmp,Path) of ok -> ok;E -> _=file:delete(Tmp),E end;
        E -> _=file:delete(Tmp),E
    end.
