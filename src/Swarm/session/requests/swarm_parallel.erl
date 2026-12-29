%% Bounded fan-out within the calling Device and Session. If the collector
%% dies, its linked workers die too and monitored reads are discarded.
-module(swarm_parallel).
-export([map/2]).
-define(PARALLEL,16).

map(Ask,Items) -> parallel(Ask,Items,#{},[]).
parallel(_,[],Running,Done) when map_size(Running)=:=0 -> lists:reverse(Done);
parallel(Ask,[D|Rest],Running,Done) when map_size(Running)<?PARALLEL ->
    Parent=self(),
    {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() ->
        Answer=try Ask(D) catch _:_ -> {error,unavailable} end,
        Parent!{swarm_parallel_answer,self(),Answer}
    end),
    parallel(Ask,Rest,Running#{Ref => {D,Pid}},Done);
parallel(Ask,Waiting,Running,Done) ->
    receive
        {swarm_parallel_answer,Pid,Answer} ->
            case [{Ref,D} || {Ref,{D,P}} <- maps:to_list(Running),P=:=Pid] of
                [{Ref,D}] ->
                    unlink(Pid),erlang:demonitor(Ref,[flush]),
                    parallel(Ask,Waiting,maps:remove(Ref,Running),[{D,Answer}|Done]);
                [] -> parallel(Ask,Waiting,Running,Done)
            end;
        {'DOWN',Ref,process,_,_} when is_map_key(Ref,Running) ->
            {D,_}=maps:get(Ref,Running),
            parallel(Ask,Waiting,maps:remove(Ref,Running),[{D,{error,unavailable}}|Done])
    end.
