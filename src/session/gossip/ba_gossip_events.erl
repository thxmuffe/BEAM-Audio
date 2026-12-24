%% Route accepted records to the processes that own their meaning.
-module(ba_gossip_events).
-export([deliver/2,stored/1,path_closed/1,handled/1,consider/2]).

handled(#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Asked}) ->
    ba_privileges:valid([Wire]) andalso ba_privileges:wish_answered(Device,Wire,Asked);
handled(_) -> false.

consider(#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Rev},From) ->
    session({privilege_wish,From,Device,Wire,Rev}).

%% Every Device acts on a ban, its own included: the Session leaves it out.
stored(#{subject := Device,topic := <<"ban">>}) -> session({ban_changed,Device});
%% The published open wishes come from these records, this Device's own included.
stored(#{topic := <<"wish:",_/binary>>}) -> session(wishes_changed);
stored(#{topic := <<"privilege:",_/binary>>}) -> session(wishes_changed);
%% Whether another part's promise was kept goes to that part.
stored(#{topic := <<"kept:",_/binary>>}=Record) -> ba_gossip_owners:event({stored,Record});
stored(_) -> ok.

path_closed(Peer) -> ba_gossip_owners:event({path_closed,Peer}).

%% Only a current neighbour search can accept an addressed callback.
deliver(#{author := A,topic := <<"path">>,value := V},Via) -> ba_direct_path:setup(A,V,Via);
deliver(#{author := A,topic := <<"neighbour_callback:",Search/binary>>,value := V},_) ->
    session({neighbour_callback,A,Search,V});
deliver(Record,_) -> deliver(Record).

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    gen_server:cast(ba_session_scope:ref(ba_join),{peer_name,A,Name});
%% An orderly departure ends the neighbour relationship; no online heartbeat.
deliver(#{author := A,topic := <<"here">>,value := false}) ->
    case ba_session_scope:whereis(ba_session) of undefined -> ok;P -> P ! {departed,A} end;
deliver(#{topic := <<"privileges">>}) ->
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed);
deliver(#{author := A,topic := <<"wish:",What/binary>>,value := V}) -> session({wish,A,What,V});
deliver(#{topic := <<"privilege:",Wire/binary>>}) -> session({answered,Wire});
deliver(#{topic := <<"ban">>}) -> ok;
deliver(#{author := A,topic := <<"request:",_/binary>>,value := V,revision := R}) ->
    ba_requests:deliver(A,V,R);
deliver(#{author := A,topic := <<"neighbour">>,value := #{<<"join">> := Join,<<"decision">> := Decision}}) ->
    session({neighbour,A,Join,ba_gossip_record:decision(Decision)});
%% The part that keeps the promise answers "not kept".
deliver(#{topic := <<"kept:",_/binary>>,value := #{<<"kept">> := false}}=Record) ->
    ba_gossip_owners:event({delivered,Record});
deliver(#{topic := <<"kept:",_/binary>>}) -> ok;
deliver(#{author := A,topic := <<"answer:",Block/binary>>,value := V}) ->
    <<ReadId:32/binary,":",N/binary>> = Block,
    ba_reads:answered(A,ReadId,binary_to_integer(N),V);
%% Every other topic goes to its lane (ba_gossip_owners).
deliver(Record) -> ba_gossip_owners:deliver(Record).

session(Event) -> gen_server:cast(ba_session_scope:ref(ba_session),Event).
