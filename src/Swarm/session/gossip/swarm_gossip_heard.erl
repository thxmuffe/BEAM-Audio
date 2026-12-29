%% What this Device has heard through gossip, and how much: when each
%% neighbour last sent anything, how recently each author was active, the
%% last few topics, and counters per topic family and per network direction.
%% swarm_gossip writes these as it receives and sends; readers never wait on it.
%% Everything lives in the Session gossip's table, so it ends with the Session.
-module(swarm_gossip_heard).
-export([heard/0,authored/0,connections/0,view_expiry/0,device_activity/0,recent_trace/0,trace_stats/0,
         transport_stats/0,kind_stats/0]).
-export([remember_message/2,remember_river_activity/2,trace_received/2,transport_count/3,
         count_send_error/0,count_rejected/0,measure_received/4,measure_gossip/5,kind_count/4]).
-export([learn_way/2,indirect/1,way/1,alternate/1,forget_way/1]).
-ifdef(TEST).
-export([connection/2]).
-endif.
-define(TRACE_SEEN_LIMIT,512).

table() -> swarm_session_scope:table(swarm_gossip).
utc() -> erlang:system_time(millisecond).
mono() -> erlang:monotonic_time(millisecond).

count_rejected() -> ets:update_counter(table(),trace_rejected,1,{trace_rejected,0}),ok.
count_send_error() -> ets:update_counter(table(),{transport,send_errors},1,{{transport,send_errors},0}),ok.

%% When gossip last came from each neighbour: #{Peer => age in ms}.
heard() -> ages(heard).
%% How old the newest record signed by each Device is, whoever forwarded it.
authored() -> ages(river_activity).
ages(Kind) ->
    Now=mono(),
    try ets:select(table(),[{{{Kind,'$1'},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{P,Now-At} || {P,At} <- Rows])
    catch error:badarg -> #{} end.
%% Local evidence of gossip delivery, independent of ICE liveness and audio.
%% Keep it after a path closes; silence says when we last heard, not "offline".
connections() ->
    Now=mono(),
    try ets:select(table(),[{{{message,'$1'},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows -> maps:from_list([{P,connection_at(Now-At,Route)} || {P,{At,Route}} <- Rows])
    catch error:badarg -> #{} end.
connection(Age,Route) when Age=<25000,(Route=:=direct orelse Route=:=server) ->
    #{state => connected,route => Route};
connection(Age,_) -> #{state => last_message,age_seconds => max(0,Age div 1000)}.
connection_at(Age,Route) ->
    case connection(Age,Route) of
        #{state := last_message}=Value ->
            At=erlang:system_time(millisecond)-Age,
            Value#{last_at_ms => (At div 60000)*60000};
        Value -> Value
    end.

%% Wake a subscribed view only when the interpretation of a reading changes.
view_expiry() ->
    Now=mono(),
    try ets:select(table(),[
        {{{message,'_'},{'$1','_'}},[],['$1']},
        {{{heard,'_'},'$1'},[],['$1']},
        {{{river_activity,'_'},'$1'},[],['$1']}]) of
        Rows -> lists:foldl(fun(At,Next) ->
            lists:foldl(fun(Ms,Earlier) ->
                Due=At+Ms,
                case Due>Now of true -> min(Earlier,Due);false -> Earlier end
            end,Next,[10000,25001,60000,60001,3601000])
        end,infinity,Rows)
    catch error:badarg -> infinity end.

%% Gossip receipt proves contact with the sending peer. A forwarded record
%% is evidence of its author's activity at the signed revision time.
device_activity() ->
    Now=mono(),
    try ets:select(table(),[
            {{{message,'$1'},{'$2','_'}},[],[{{'$1','$2'}}]},
            {{{river_activity,'$1'},'$2'},[],[{{'$1','$2'}}]}]) of
        Rows ->
            Latest=lists:foldl(fun({Id,At},Acc) ->
                maps:update_with(Id,fun(Previous) -> max(At,Previous) end,At,Acc)
            end,#{},Rows),
            maps:map(fun(_,At) -> activity(Now-At) end,Latest)
    catch error:badarg -> #{} end.

activity(Age) when Age<10000 -> recent;
activity(Age) when Age=<60000 -> aging;
activity(_) -> stale.

recent_trace() ->
    try ets:lookup(table(),recent_trace) of
        [{_,Lines}] -> lists:reverse(Lines);
        [] -> []
    catch error:badarg -> [] end.

trace_stats() ->
    Table=table(),Now=mono(),
    try
        Recent=ets:select(Table,[{{{trace_ms,'_'},'$1','$2'},[{'>','$1',Now-1000},{'=<','$1',Now}],['$2']}]),
        #{received => trace_counter(Table,trace_index),last_second => lists:sum(Recent),
          rejected => trace_counter(Table,trace_rejected)}
    catch error:badarg -> null end.

trace_counter(Table,Key) ->
    case ets:lookup(Table,Key) of [{_,N}] -> N;[] -> 0 end.

trace_received(#{author := Id},#{id := Id}) -> ok;
trace_received(#{author := Author,subject := Subject,topic := Topic,revision := Rev,value := Value},#{records := Records}) ->
    case maps:find({Author,Subject,Topic},Records) of
        {ok,#{revision := Previous}} when Previous>=Rev -> ok;
        _ -> trace_once({trace_seen,Author,Subject,Topic,Rev},Topic,Value)
    end.

%% Retained records use the river's revision check. The bounded ring also
%% remembers ephemeral records and revisions discarded on path closure.
trace_once(Key,Topic,Value) ->
    Table=table(),
    case ets:insert_new(Table,{Key,true}) of
        true ->
            Index=ets:update_counter(Table,trace_index,1,{trace_index,0}),
            Slot={trace_slot,(Index-1) rem ?TRACE_SEEN_LIMIT},
            [ets:delete(Table,Expired) || {_,Expired} <- ets:lookup(Table,Slot)],
            ets:insert(Table,{Slot,Key}),
            count_recent(Table,mono()),
            append_trace(Table,Topic,Value);
        false -> ok
    end.

%% Reuse one slot per millisecond for an exact trailing second with bounded storage.
count_recent(Table,Now) ->
    Slot={trace_ms,((Now rem 1000)+1000) rem 1000},
    case ets:lookup(Table,Slot) of
        [{_,Now,_}] -> ets:update_counter(Table,Slot,{3,1});
        _ -> ets:insert(Table,{Slot,Now,1})
    end.

append_trace(Table,Topic,Value) ->
    %% "! " marks an error; the monitor paints it red.
    Text=case {Topic,Value} of
        {<<"calibrate:",_/binary>>,#{<<"failed">> := Why}} -> <<"! Calibration failed. ",Why/binary>>;
        _ -> swarm_gossip_owners:text(Topic,Value)
    end,
    Previous=case ets:lookup(Table,recent_trace) of [{_,Lines}] -> Lines;[] -> [] end,
    ets:insert(Table,{recent_trace,lists:sublist([Text|Previous],4)}).

remember_message(Peer,Route) ->
    Table=table(),Key={message,Peer},Now=mono(),
    Previous=ets:lookup(Table,Key),
    ets:insert(Table,{Key,{Now,Route}}),
    case Previous of
        [{_,{At,Route}}] when Now-At<10000 -> ok;
        _ -> swarm_published_state:notify(swarm_gossip_view)
    end.
remember_river_activity(Author,Rev) ->
    Table=table(),Key={river_activity,Author},
    Now=mono(),At=Now+min(0,Rev-utc()),
    case ets:lookup(Table,Key) of
        [{_,Previous}] when Previous>=At -> ok;
        [{_,Previous}] ->
            ets:insert(Table,{Key,At}),
            [swarm_published_state:notify(swarm_gossip_view) || activity(Now-Previous)=/=activity(Now-At)],ok;
        [] ->
            ets:insert(Table,{Key,At}),swarm_published_state:notify(swarm_gossip_view)
    end.

%% Counts are gossip-envelope handoffs, including forwards and duplicates;
%% they exclude ICE/STUN and native media. Missing owners are not zero traffic.
transport_stats() ->
    Table=table(),
    try
        _=ets:lookup(Table,transport_started_ms),
        (maps:from_list([{K,trace_counter(Table,{transport,K})} || K <-
            [sent,received,sent_bytes,received_bytes,send_errors]]))#{started_at_ms => trace_counter(Table,transport_started_ms)}
    catch error:badarg -> null end.
transport_count(Direction,Packet,Peer) ->
    Table=table(),
    ets:update_counter(Table,{transport,Direction},1,{{transport,Direction},0}),
    Bytes=case Direction of sent -> sent_bytes;received -> received_bytes end,
    ets:update_counter(Table,{transport,Bytes},byte_size(Packet),{{transport,Bytes},0}),
    Name=case Direction of sent -> <<"network.send">>;received -> <<"network.receive">> end,
    swarm_measurements:record(Name,#{peer => Peer,bytes => byte_size(Packet)}),ok.
%% The recorder counts signed records separately from network envelope bytes.
measure_received(Channel,#{author := A,subject := B,topic := T,revision := Rev},Packet,#{records := Records})
        when Channel=:=river;Channel=:=neighbour ->
    Action=case maps:find({A,B,T},Records) of
        {ok,#{revision := Rev}} -> duplicate;
        {ok,#{revision := Old}} when Old>Rev -> stale;
        _ -> received
    end,
    measure_gossip(Action,atom_to_binary(Channel),T,Packet,1);
measure_received(_,_,_,_) -> ok.

measure_gossip(Action,Scope,Topic,Packet,Copies) ->
    [Family|_]=binary:split(Topic,<<":">>),
    kind_count(Family,atom_to_binary(Action),Copies,byte_size(Packet)*Copies),
    case swarm_measurements:enabled() of
        false -> ok;
        true ->
            Row=#{action => Action,scope => Scope,topic => Family,
                  copies => Copies,bytes => byte_size(Packet)*Copies},
            %% Match the same signed record across Inspect-approved recorders.
            Value=case swarm_gossip_record:topic(Topic) of
                #{tracked := true} -> Row#{fingerprint => binary:encode_hex(swarm_gossip_river:fingerprint(Packet))};
                _ -> Row
            end,
            swarm_measurements:record(<<"gossip.record">>,Value)
    end.

%% The neighbour a Device's newest river record, or answer to a read, came from:
%% the way to it for a read (swarm_gossip_send). Shared by every gossip lane of the Session.
%% Take a bounded sample without materialising a Session-wide graph.
indirect(Limit) ->
    case swarm_direct_path:connected() of
        [] -> [];
        Peers ->
            Direct={const,maps:from_keys(Peers,true)},
            Guards=[{is_map_key,'$2',Direct},{'not',{is_map_key,'$1',Direct}}],
            case ets:select(table(),[{{{way,'$1'},'$2'},Guards,['$1']}],Limit) of
                '$end_of_table' -> [];
                {Ids,_} -> Ids
            end
    end.

%% Retain one previously observed next hop for a short detour. No new
%% network searches, and the original reverse path for replies is untouched.
learn_way(Device,Peer) ->
    case way(Device) of
        {ok,Other} when Other=/=Peer ->
            ets:insert(table(),{slot(Device),Device,Other,mono()+60000});
        _ -> ok
    end,
    ets:insert(table(),{{way,Device},Peer}),ok.
%% Bound extra state independently of Swarm size. A collision loses a
%% fallback, never the main route or the identity of the destination.
slot(Device) -> {alternate,erlang:phash2(Device,256)}.
alternate(Device) ->
    Now=mono(),
    case ets:lookup(table(),slot(Device)) of
        [{_,Device,Peer,Until}] when Until>Now -> {ok,Peer};
        _ -> none
    end.
way(Device) ->
    case ets:lookup(table(),{way,Device}) of [{_,Peer}] -> {ok,Peer};[] -> none end.
forget_way(Device) ->
    ets:delete(table(),{way,Device}),
    case ets:lookup(table(),slot(Device)) of
        [{_,Device,_,_}=Entry] -> ets:delete_object(table(),Entry);
        _ -> ok
    end,ok.

%% Always on, like the transport counters: per topic family and action, how
%% many records and bytes. Repair messages are the family <<"repair">>.
kind_count(Family,Action,Count,Bytes) ->
    Key={kind,Family,Action},
    ets:update_counter(table(),Key,[{2,Count},{3,Bytes}],{Key,0,0}),ok.
%% The 16 families with the most bytes: #{Family => #{Action => [Count,Bytes]}}.
kind_stats() ->
    try ets:match(table(),{{kind,'$1','$2'},'$3','$4'}) of
        Rows ->
            By=lists:foldl(fun([F,A,N,B],Acc) -> maps:update_with(F,fun(M) -> M#{A => [N,B]} end,#{A => [N,B]},Acc) end,#{},Rows),
            Size=fun({_,M}) -> lists:sum([B || [_,B] <- maps:values(M)]) end,
            maps:from_list(lists:sublist(lists:reverse(lists:sort(fun(X,Y) -> Size(X)=<Size(Y) end,maps:to_list(By))),16))
    catch error:badarg -> #{} end.

