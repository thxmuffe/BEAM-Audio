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

path_closed(Peer) -> ba_watch:forget_peer(Peer),ba_gossip_owners:event({path_closed,Peer}).

%% Only a current neighbour search can accept an addressed callback.
deliver(#{author := A,topic := <<"path">>,value := V},Via) -> ba_direct_path:setup(A,V,Via);
deliver(#{author := A,topic := <<"neighbour_callback:",Search/binary>>,value := V},_) ->
    session({neighbour_callback,A,Search,V});
deliver(Record,_) -> deliver(Record).

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    gen_server:cast(ba_session_scope:ref(ba_join),{peer_name,A,Name});
%% A Watch is answered up the neighbour it first came from (ba_watch).
deliver(#{author := A,topic := <<"watch_delay">>,from := Parent}) ->
    ba_watch:watched_delays(A,Parent);
%% An orderly departure ends the neighbour relationship; no online heartbeat.
deliver(#{author := A,topic := <<"here">>,value := false}) ->
    case ba_session_scope:whereis(ba_session) of undefined -> ok;P -> P ! {departed,A} end;
deliver(#{topic := T}) when T=:= <<"privileges">>;T=:= <<"session_name">>;T=:= <<"response_setting">> ->
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed);
deliver(#{author := A,topic := <<"wish:",What/binary>>,value := V}) -> session({wish,A,What,V});
deliver(#{topic := <<"privilege:",Wire/binary>>}) -> session({answered,Wire});
deliver(#{author := Author,topic := <<"silence:",Target/binary>>}) -> session({silence,Author,Target});
deliver(#{topic := <<"ban">>}) -> ok;
deliver(#{author := A,topic := <<"chat:",Id/binary>>,
          value := #{<<"text">> := Text,<<"level">> := <<"trace">>,<<"trace">> := Trace},revision := R}) ->
    trace_line(A,Id,Text,R,Trace);
deliver(#{author := A,topic := <<"chat:",Id:32/binary,":",N/binary>>,value := #{<<"text">> := Text,<<"of">> := Of}=V,revision := R}) ->
    chat({chat_part,A,Id,binary_to_integer(N),Of,Text,level(V),R div 1000});
deliver(#{author := A,topic := <<"chat:",Id/binary>>,value := #{<<"text">> := Text}=V,revision := R}) ->
    chat({chat_line,A,Id,Text,level(V),R div 1000});
deliver(#{author := A,topic := <<"collect_request:",Id/binary>>,
          value := #{<<"kind">> := Kind,<<"expires_ms">> := Until}}) ->
    ba_quiescence:request(A,Id,ba_quiescence:decode_kind(Kind),Until);
deliver(#{author := A,topic := <<"collect_answer:",Id/binary>>,value := #{<<"name">> := _}=V}) ->
    ba_quiescence:answer(A,Id,V);
%% Whichever asked for the graph takes its blocks; the other ignores them.
deliver(#{author := A,topic := <<"collect_answer:",Id:32/binary,":",N/binary>>,value := V}) ->
    Block=binary_to_integer(N),
    ba_watch:answer(A,Id,Block,V),
    ba_quiescence:graph_block(A,Id,Block,V);
deliver(#{author := A,topic := <<"watch_graph:",Id/binary>>,value := V}) -> ba_watch:watched(A,Id,V);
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
%% Every other topic belongs to a part above the session (ba_gossip_owners).
deliver(Record) -> ba_gossip_owners:deliver(Record).
level(#{<<"level">> := <<"debug">>}) -> debug;
level(_) -> message.
chat(Event) ->
    case ba_session_scope:whereis(ba_chat) of
        undefined -> ok;
        Chat -> Chat ! Event,ok
    end.
trace_line(A,Id,Text,R,Trace) ->
    case ba_session_scope:whereis(ba_chat) of
        undefined -> ok;
        Chat -> Chat ! {trace_line,A,Id,Text,R div 1000,Trace},ok
    end.

session(Event) -> gen_server:cast(ba_session_scope:ref(ba_session),Event).
