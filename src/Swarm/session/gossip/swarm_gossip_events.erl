%% Route accepted records to the processes that own their meaning.
-module(swarm_gossip_events).
-export([deliver/2,stored/2,path_closed/1]).
%% The Device lane's own topics are met here; the rest go to their lanes.

%% Every Device acts on a ban, its own included: the Session leaves it out.
stored(#{subject := Device,topic := <<"ban">>},_) -> session({ban_changed,Device});
%% Whether another part's promise was kept goes to that part.
stored(#{topic := <<"kept:",_/binary>>}=Record,_) -> swarm_gossip_owners:event({stored,Record});
stored(Record,Definition) -> swarm_gossip_owners:stored(Record,Definition).

path_closed(Peer) -> swarm_gossip_owners:event({path_closed,Peer}).

%% Only a current neighbour search can accept an addressed callback.
deliver(#{author := A,topic := <<"path">>,value := V},_) ->
    case swarm_exclusions:neighbour_blocked(A) of
        true -> ok;
        false -> swarm_direct_path:setup(A,V)
    end;
deliver(#{author := A,topic := <<"neighbour_callback:",Search/binary>>,value := V},_) ->
    session({neighbour_callback,A,Search,V});
deliver(Record,_) -> deliver(Record).

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    gen_server:cast(swarm_session_scope:ref(swarm_join),{peer_name,A,Name});
%% An orderly departure ends the neighbour relationship; no online heartbeat.
deliver(#{author := A,topic := <<"here">>,value := false}) ->
    case swarm_session_scope:whereis(swarm_session) of undefined -> ok;P -> P ! {departed,A} end;
deliver(#{topic := <<"ban">>}) -> ok;
deliver(#{author := A,topic := <<"spares">>,value := Ids}) -> session({spares,A,Ids});
deliver(#{author := A,topic := <<"neighbour">>,value := #{<<"join">> := Join,<<"decision">> := Decision}}) ->
    session({neighbour,A,Join,swarm_gossip_record:decision(Decision)});
%% The part that keeps the promise answers "not kept".
deliver(#{topic := <<"kept:",_/binary>>,value := #{<<"kept">> := false}}=Record) ->
    swarm_gossip_owners:event({delivered,Record});
deliver(#{topic := <<"kept:",_/binary>>}) -> ok;
%% Every other topic goes to its lane (swarm_gossip_owners).
deliver(Record) -> swarm_gossip_owners:deliver(Record).

session(Event) -> gen_server:cast(swarm_session_scope:ref(swarm_session),Event).
