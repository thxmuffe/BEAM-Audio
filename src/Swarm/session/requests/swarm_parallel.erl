%% Bounded fan-out within the calling Device and Session. If the collector
%% dies, its linked workers die too and monitored reads are discarded.
-module(swarm_parallel).
-export([map/2,map/3]).
-define(PARALLEL,16).

map(Ask,Items) -> map(Ask,Items,?PARALLEL).
%% At most Width asks at once.
map(Ask,Items,Width) -> parallel(Ask,Items,Width,#{},[]).
parallel(_,[],_,Running,Done) when map_size(Running)=:=0 -> lists:reverse(Done);
parallel(Ask,[D|Rest],Width,Running,Done) when map_size(Running)<Width ->
    Parent=self(),
    {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() ->
        Answer=try Ask(D) catch _:_ -> {error,unavailable} end,
        Parent!{swarm_parallel_answer,self(),Answer}
    end),
    parallel(Ask,Rest,Width,Running#{Ref => {D,Pid}},Done);
parallel(Ask,Waiting,Width,Running,Done) ->
    receive
        {swarm_parallel_answer,Pid,Answer} ->
            case [{Ref,D} || {Ref,{D,P}} <- maps:to_list(Running),P=:=Pid] of
                [{Ref,D}] ->
                    unlink(Pid),erlang:demonitor(Ref,[flush]),
                    parallel(Ask,Waiting,Width,maps:remove(Ref,Running),[{D,Answer}|Done]);
                [] -> parallel(Ask,Waiting,Width,Running,Done)
            end;
        {'DOWN',Ref,process,_,_} when is_map_key(Ref,Running) ->
            {D,_}=maps:get(Ref,Running),
            parallel(Ask,Waiting,Width,maps:remove(Ref,Running),[{D,{error,unavailable}}|Done])
    end.
