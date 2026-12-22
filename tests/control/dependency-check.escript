#!/usr/bin/env escript
%%! -noshell
%% The dependency rule of docs/DESIGN.md "Code structure": a module may call
%% modules in its own part or below, never above. A module's part is its
%% folder under src/ (docs/BUILDING.md); parts are listed here, lowest first.
%% A call upward is a violation; the known ones are in dependency-baseline.txt,
%% which may only shrink: a new violation fails, and so does a module in a
%% folder that is not a part. Fix one, delete its line.
%%
%% Usage: escript tests/control/dependency-check.escript [--list | --update]
%% BA_EBIN overrides the compiled modules to check (default: the control build).
-mode(compile).

%% {Part, its folders under src/}; "." is src/ itself.
parts() -> [
    {base,      ["base"]},
    {time,      ["time"]},
    {network,   ["network"]},
    {session,   ["session"]},
    {streams,   ["streams"]},
    {audio,     ["audio"]},
    {device,    ["device"]},
    {assistant, ["assistant"]},
    {edge,      ["bridge","cli","."]}].

%% Module -> {rank, part}, from where each source file sits.
ranks(Root) ->
    Folder=maps:from_list([{F,{N,P}} || {N,{P,Fs}} <- lists:zip(lists:seq(1,length(parts())),parts()),F <- Fs]),
    Src=filename:join(Root,"src"),
    maps:from_list([{list_to_atom(filename:basename(F,".erl")),R}
                    || F <- filelib:wildcard("**/*.erl",Src),
                       hd(filename:split(F))=/="webapp",
                       {ok,R} <- [maps:find(case filename:split(F) of [_] -> ".";[D|_] -> D end,Folder)]]).

main(Args) ->
    Root=filename:absname(filename:join([filename:dirname(escript:script_name()),"..",".."])),
    Ebin=os:getenv("BA_EBIN",filename:join(Root,"builds/intermediates/control/default/lib/ba_device/ebin")),
    Baseline=filename:join(Root,"tests/control/dependency-baseline.txt"),
    Rank=ranks(Root),
    xref:start(s),xref:set_default(s,[{warnings,false}]),
    {ok,_}=xref:add_directory(s,Ebin),
    {ok,Modules}=xref:q(s,"AM"),
    Missing=[M || M <- Modules,not maps:is_key(M,Rank)],
    {ok,Edges}=xref:q(s,"ME"),
    Up=lists:usort([{From,To} || {From,To} <- Edges,
        {NF,_}<-[maps:get(From,Rank,{0,none})],{NT,_}<-[maps:get(To,Rank,{0,none})],NF>0,NT>NF]),
    Lines=[io_lib:format("~s -> ~s",[F,T]) || {F,T} <- Up],
    Now=lists:sort([lists:flatten(L) || L <- Lines]),
    Known=case file:read_file(Baseline) of
        {ok,B} -> lists:sort([binary_to_list(L) || L <- binary:split(B,<<"\n">>,[global,trim_all])]);
        _ -> []
    end,
    case Args of
        ["--list"] -> [io:format("~s~n",[L]) || L <- Now],halt(0);
        ["--update"] -> file:write_file(Baseline,[[L,"\n"] || L <- Now]),io:format("baseline: ~p violations~n",[length(Now)]),halt(0);
        _ -> ok
    end,
    New=Now--Known,Fixed=Known--Now,
    io:format("~p upward calls between modules (~p known); ~p modules in ~p parts~n",
              [length(Now),length(Known),maps:size(Rank),length(parts())]),
    [io:format("  fixed, remove from the baseline: ~s~n",[L]) || L <- Fixed],
    [io:format("FAIL new upward call: ~s~n",[L]) || L <- New],
    [io:format("FAIL module not in a part's folder: ~s~n",[M]) || M <- Missing],
    case New=:=[] andalso Missing=:=[] of true -> halt(0);false -> halt(1) end.
