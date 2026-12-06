%% Local CLI process records, persistent identity and last monitor selection.
-module(ba_cli_store).
-include_lib("kernel/include/file.hrl").
-export([identity/1,read/1,write/2,replace/2,remove/1,names/0,valid_name/1,reserve/3,
         remove_records/1,last_session/0,remember_session/1,has_state/1,monitor_snapshot_path/1]).
%% POSIX mode bits are the owner-only check on Unix. On Windows the per-user
%% profile directory's ACL protects these files; OTP reports only read-only there.
posix() -> element(1,os:type())=:=unix.
home() -> case ba_settings:env("BA_CLI_HOME") of false -> filename:join(filename:basedir(user_data,"beam-audio"),"devices");P -> filename:absname(P) end.
%% Monitor selection is private CLI state, independent of any Device's consent.
last_session() ->
    case file:read_file(filename:join(home(),"monitor.json")) of
        {ok,B} -> try json:decode(B) of
            #{<<"invitation">> := Link} when is_binary(Link) -> {ok,Link};
            _ -> {error,invalid_session}
        catch _:_ -> {error,invalid_session} end;
        Error -> Error
    end.
remember_session(Link) ->
    ok=private_dir(home()),replace(filename:join(home(),"monitor.json"),#{invitation => Link}).
monitor_snapshot_path(N) -> filename:join(dir(N),"monitor-snapshot.json").
has_state(N) -> filelib:is_regular(filename:join(dir(N),"device.config")).
valid_name(N) -> re:run(N,"^[A-Za-z0-9][A-Za-z0-9_-]{0,47}$",[{capture,none}])=:=match.
dir(N) -> case valid_name(N) of true -> filename:join(home(),N);false -> error(invalid_device_name) end.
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
read(N) ->
    case file:read_file(filename:join(dir(N),"running.json")) of
        {ok,B} -> try {ok,json:decode(B)} catch _:_ -> {error,invalid_process_record} end;
        {error,enoent} -> {error,not_running};
        {error,R} -> {error,R}
    end.
write(Path,Map) ->
    case file:open(Path,[write,binary,exclusive]) of
        {ok,F} -> ok=file:change_mode(Path,8#600),
            try file:write(F,json:encode(Map)) after file:close(F) end;
        Error -> Error
    end.
%% Atomic update of a record this runtime already owns (temporary file + rename).
replace(Path,Map) ->
    Suffix=binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    Tmp=Path++"."++Suffix++".tmp",
    case write(Tmp,Map) of
        ok -> case file:rename(Tmp,Path) of ok -> ok;E -> _=remove(Tmp),E end;
        E -> _=remove(Tmp),E
    end.
remove(Path) -> case file:delete(Path) of ok -> ok;{error,enoent} -> ok;E -> E end.
%% A killed runtime's process and launch records; its identity and settings stay.
remove_records(N) -> lists:foldl(fun(F,ok) -> remove(filename:join(dir(N),F));(_,E) -> E end,ok,["running.json","launch.json"]).
names() -> case file:list_dir(home()) of {ok,Ns} -> lists:sort([N || N <- Ns,valid_name(N),filelib:is_file(filename:join(dir(N),"running.json"))]);_ -> [] end.

%% Atomic local runtime allocation. An existing (even stale) record is never
%% overwritten; explicit names retain their original single-runtime semantics.
reserve(Base,Next,Record) -> reserve(Base,Next,Record,1).
reserve(_,_,_,N) when N>100 -> {error,no_free_instance};
reserve(Base,Next,Record,N) ->
    Name=case N of 1 -> Base;_ -> lists:sublist(Base,40)++"-"++integer_to_list(N) end,
    D=dir(Name),ok=private_dir(home()),ok=private_dir(D),
    Path=filename:join(D,"running.json"),
    case write(Path,Record#{name => list_to_binary(Name)}) of
        ok -> {ok,Name,D};
        {error,eexist} when Next -> reserve(Base,Next,Record,N+1);
        {error,eexist} -> {error,already_running};
        Error -> Error
    end.
