%% ExICE 0.16.1 logs every udp_error and leaves the active socket running.
%% Delegate its GenServer callbacks in the same process so socket ownership,
%% TURN teardown and the direct path owner's link all stay intact.
-module(swarm_ice_agent).
-behaviour(gen_server).
-export([start_link/1,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-define(ICE,'Elixir.ExICE.ICEAgent').

start_link(Options) ->
    gen_server:start_link(?MODULE,Options++[{controlling_process,self()}],[]).

init(Options) -> ?ICE:init(Options).
handle_call(Request,From,S) -> ?ICE:handle_call(Request,From,S).
handle_cast(Request,S) -> ?ICE:handle_cast(Request,S).

handle_info({udp_error,Socket,enotconn},#{ice_agent := #{sockets := Sockets}}=S) ->
    case lists:member(Socket,Sockets) of
        false -> {noreply,S}; % queued before an ICE restart
        true ->
            _=inet:setopts(Socket,[{active,false}]),
            logger:notice("ICE UDP socket disconnected (enotconn), retiring path"),
            %% The linked path owner handles EXIT and releases the neighbour slot.
            {stop,normal,S}
    end;
handle_info(Message,S) -> ?ICE:handle_info(Message,S).

terminate(Reason,S) -> ?ICE:terminate(Reason,S).
