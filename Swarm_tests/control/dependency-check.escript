#!/usr/bin/env escript
%%! -noshell
%% Two dependency rules between the core's modules.
%%   - Layers (docs/DESIGN.md "Code structure"): a module may call modules in
%%     its own part or below, never above. A module's part is its folder under
%%     Swarm_src/ or Audio_src/ (docs/BUILDING.md); parts are listed here,
%%     lowest first. A module in a folder that is not a part fails.
%%   - Swarm: Swarm_src must work without audio, so it may not call Audio_src.
%% The known violations of each are in a baseline file beside this one, which
%% may only shrink: a new violation fails. Fix one, delete its line.
%%
%% Usage: escript Swarm_tests/control/dependency-check.escript [--list | --update]
%% BA_EBIN overrides the compiled modules to check (default: the control build).
-mode(compile).

%% {Part, its folders}; "." is Swarm_src/ itself.
parts() -> [
    {base,      ["base"]},
    {time,      ["time"]},
    {network,   ["network"]},
    {session,   ["session"]},
    {streams,   ["streams"]},
    {audio,     ["calibration","diagnostics","engine","io","synth"]},
    {device,    ["device"]},
    {assistant, ["assistant"]},
    {edge,      ["bridge","cli","."]}].

%% Module -> {side, rank}, from where each source file sits.
places(Root) ->
    Ranks=maps:from_list([{F,N} || {N,{_,Fs}} <- lists:enumerate(parts()),F <- Fs]),
    maps:from_list([{list_to_atom(filename:basename(F,".erl")),{Side,Rank}}
                    || Side <- ["Swarm_src","Audio_src"],
                       F <- filelib:wildcard("**/*.erl",filename:join(Root,Side)),
                       {ok,Rank} <- [maps:find(case filename:split(F) of [_] -> ".";[D|_] -> D end,Ranks)]]).

main(Args) ->
    Here=filename:dirname(filename:absname(escript:script_name())),
    Root=filename:dirname(filename:dirname(Here)),
    Ebin=os:getenv("BA_EBIN",filename:join(Root,"builds/intermediates/control/default/lib/ba_device/ebin")),
    Places=places(Root),
    xref:start(s),xref:set_default(s,[{warnings,false}]),
    {ok,_}=xref:add_directory(s,Ebin),
    {ok,Modules}=xref:q(s,"AM"),
    {ok,Edges}=xref:q(s,"ME"),
    Calls=[{From,maps:get(From,Places),To,maps:get(To,Places)} || {From,To} <- Edges,
           is_map_key(From,Places),is_map_key(To,Places)],
    Rules=[{"upward calls","dependency-baseline.txt",[{F,T} || {F,{_,A},T,{_,B}} <- Calls,B>A]},
           {"calls from Swarm to Audio","swarm-audio-baseline.txt",
            [{F,T} || {F,{"Swarm_src",_},T,{"Audio_src",_}} <- Calls]}],
    Passed=[rule(Args,Name,filename:join(Here,File),Found) || {Name,File,Found} <- Rules],
    Missing=[M || M <- Modules,not is_map_key(M,Places)],
    [io:format("FAIL module not in a part's folder: ~s~n",[M]) || M <- Missing],
    io:format("~p modules in ~p parts~n",[map_size(Places),length(parts())]),
    halt(case lists:all(fun(P) -> P end,Passed) andalso Missing=:=[] of true -> 0;false -> 1 end).

%% Whether every violation of one rule is a known one.
rule(Args,Name,Baseline,Found) ->
    Now=lists:usort([lists:flatten(io_lib:format("~s -> ~s",[F,T])) || {F,T} <- Found]),
    case Args of
        ["--list"] -> io:format("~s:~n~s",[Name,[[L,"\n"] || L <- Now]]),true;
        ["--update"] -> ok=file:write_file(Baseline,[[L,"\n"] || L <- Now]),io:format("~p known ~s~n",[length(Now),Name]),true;
        _ ->
            {ok,B}=file:read_file(Baseline),
            Known=[binary_to_list(L) || L <- binary:split(B,<<"\n">>,[global,trim_all])],
            io:format("~p ~s (~p known)~n",[length(Now),Name,length(Known)]),
            [io:format("  fixed, remove from the baseline: ~s~n",[L]) || L <- Known--Now],
            [io:format("FAIL new: ~s~n",[L]) || L <- Now--Known],
            Now--Known=:=[]
    end.
