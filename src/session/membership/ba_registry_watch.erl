%% Registry partitions own registrations. A partition restart invalidates its
%% users even when the Registry supervisor itself survives. Fail this ordered
%% child so rest_for_one also rebuilds those users.
-module(ba_registry_watch).
-behaviour(gen_server).
-export([start_link/0,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
init([]) ->
    process_flag(trap_exit,true),
    Registry=whereis(ba_registry),
    Children=[Pid || {_,Pid,_,_} <- supervisor:which_children(Registry),is_pid(Pid)],
    [monitor(process,Pid) || Pid <- Children],
    {ok,#{registry => Registry,children => Children}}.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({'DOWN',_,process,_,Reason},S) -> {stop,{registry_partition_down,Reason},S};
handle_info(_,S) -> {noreply,S}.
terminate(_,#{registry := Registry,children := Children}) ->
    case is_process_alive(Registry) of
        true -> ok;
        false ->
            %% A hard-killed supervisor cannot wait for its own children. This
            %% barrier runs after users stop and before the root restarts it,
            %% preventing still-registered old partitions from colliding.
            [try gen_server:stop(Pid,shutdown,infinity) catch exit:_ -> ok end || Pid <- Children],ok
    end.
