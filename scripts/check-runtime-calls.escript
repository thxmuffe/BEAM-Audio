#!/usr/bin/env escript
%% Static BEAM import/export validation, and that every packaged
%% application's dependencies are packaged too (a missing one stops
%% application:ensure_all_started/1 at boot). This does not load target NIFs.
main([Root]) ->
    Files = filelib:wildcard(filename:join(Root,"lib/*/ebin/*.beam")),
    Exports = maps:from_list([begin {ok,{M,[{exports,E}]}}=beam_lib:chunks(P,[exports]),{M,E} end || P <- Files]),
    Core = filelib:wildcard(filename:join(Root,"lib/ba_device-*/ebin/*.beam")),
    case Core of [] -> io:format(standard_error,"No core BEAM modules under ~s~n",[Root]),halt(2); _ -> ok end,
    Modules = Core ++ filelib:wildcard(filename:join(Root,"lib/swarm*/ebin/*.beam")),
    Imports = lists:usort(lists:flatmap(fun(P) -> {ok,{_,[{imports,I}]}}=beam_lib:chunks(P,[imports]),I end,Modules)),
    Missing = [{M,F,A} || {M,F,A} <- Imports, not lists:member({F,A},maps:get(M,Exports,[])),
        not (code:which(M) =:= preloaded andalso erlang:function_exported(M,F,A))],
    Apps = [begin {ok,[{application,A,Props}]}=file:consult(P),{A,proplists:get_value(applications,Props,[])} end
        || P <- filelib:wildcard(filename:join(Root,"lib/*/ebin/*.app"))],
    Packaged = [A || {A,_} <- Apps],
    Unpackaged = lists:usort([{A,D} || {A,Deps} <- Apps,D <- Deps,not lists:member(D,Packaged)]),
    io:format("~s: ~B core modules, ~B unique imports, ~B unresolved: ~p~n",[Root,length(Modules),length(Imports),length(Missing),Missing]),
    io:format("~s: ~B applications, ~B dependencies not packaged: ~p~n",[Root,length(Apps),length(Unpackaged),Unpackaged]),
    case Missing=:=[] andalso Unpackaged=:=[] of true -> ok;false -> halt(1) end;
main(_) -> io:format(standard_error,"Usage: escript scripts/check-runtime-calls.escript RUNTIME_ROOT~n",[]),halt(2).
