%% Route accepted records to the processes that own their meaning.
-module(ba_gossip_events).
-export([deliver/2,stored/1,path_closed/1,handled/1,consider/2]).

handled(#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Asked}) ->
    ba_privileges:valid([Wire]) andalso ba_privileges:wish_answered(Device,Wire,Asked);
handled(_) -> false.

consider(#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Rev},From) ->
    session({privilege_wish,From,Device,Wire,Rev}).

stored(#{subject := Peer,topic := <<"kept:publication:",Source/binary>>}) ->
    audio_event({publication_observed,Peer,Source});
%% Every Device acts on a ban, its own included: the Session leaves it out.
stored(#{subject := Device,topic := <<"ban">>}) -> session({ban_changed,Device});
stored(_) -> ok.

path_closed(Peer) -> ba_response_time:forget_playback(Peer),ba_response_time:forget_peer(Peer),ba_watch:forget_peer(Peer).

%% Only a current neighbour search can accept an addressed callback.
deliver(#{author := A,topic := <<"path">>,value := V},Via) -> ba_direct_path:setup(A,V,Via);
deliver(#{author := A,topic := <<"neighbour_callback:",Search/binary>>,value := V},_) ->
    session({neighbour_callback,A,Search,V});
deliver(Record,_) -> deliver(Record).

%% The module that decides what a newer record means.
deliver(#{author := A,topic := <<"device">>,value := #{<<"name">> := Name}}) ->
    gen_server:cast(ba_session_scope:ref(ba_join),{peer_name,A,Name});
deliver(#{author := A,topic := <<"playback">>,value := V,revision := R}) ->
    ba_response_time:remote_playback(A,V#{<<"revision">> => R});
deliver(#{topic := <<"publication:",_/binary>>}=R) -> audio_event(publication_event(R));
%% A Watch is answered up the neighbour it first came from (ba_watch).
deliver(#{author := A,topic := <<"watch_delay">>,from := Parent}) ->
    ba_watch:watched_delays(A,Parent);
deliver(#{author := A,topic := <<"response">>,value := V,revision := R}) ->
    ba_response_time:reported(A,V#{<<"revision">> => R});
%% An orderly departure ends the neighbour relationship; no online heartbeat.
deliver(#{author := A,topic := <<"here">>,value := false}) ->
    case ba_session_scope:whereis(ba_session) of undefined -> ok;P -> P ! {departed,A} end;
deliver(#{topic := T}) when T=:= <<"privileges">>;T=:= <<"session_name">>;T=:= <<"response_setting">> ->
    gen_server:cast(ba_session_scope:ref(ba_session),gossip_changed);
deliver(#{author := A,topic := <<"wish:",What/binary>>,value := V}) -> session({wish,A,What,V});
deliver(#{topic := <<"privilege:",Wire/binary>>}) -> session({answered,Wire});
deliver(#{topic := <<"ban">>}) -> ok;
%% Read on demand (ba_gossip:values/1); nothing reacts to a rating.
deliver(#{topic := <<"rating">>}) -> ok;
deliver(#{topic := <<"delays">>}) -> ok;
deliver(#{author := A,topic := <<"playback_",Kind/binary>>,value := V,revision := R}) ->
    ba_playback_control:execute(A,V#{<<"kind">> => <<"playback_",Kind/binary>>},R);
deliver(#{author := A,topic := <<"calibrate:",Id/binary>>,value := V}) ->
    gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration,A,Id,V});
deliver(#{author := A,topic := <<"chat:",Id/binary>>,
          value := #{<<"text">> := Text,<<"level">> := <<"trace">>,<<"trace">> := Trace},revision := R}) ->
    trace_line(A,Id,Text,R,Trace);
deliver(#{author := A,topic := <<"chat:",Id/binary>>,value := #{<<"text">> := Text},revision := R}) ->
    case ba_session_scope:whereis(ba_chat) of
        undefined -> ok;
        Chat -> Chat ! {chat_line,A,Id,Text,R div 1000},ok
    end;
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
deliver(#{topic := <<"kept:",Promise/binary>>,value := #{<<"kept">> := false,<<"revision">> := Seen}}) ->
    keeper(Promise,Seen);
deliver(#{topic := <<"kept:",_/binary>>}) -> ok;
deliver(#{author := A,topic := <<"answer:",Block/binary>>,value := V}) ->
    <<ReadId:32/binary,":",N/binary>> = Block,
    ba_reads:answered(A,ReadId,binary_to_integer(N),V);
deliver(#{author := A,topic := <<"listen:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{listen,Source,V});
deliver(#{author := A,topic := <<"stream:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{stream,Source,V});
deliver(#{author := A,topic := <<"flow:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{flow,Source,V});
deliver(#{author := A,topic := <<"observation:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{observation,Source,V});
deliver(#{author := A,topic := <<"seek:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{seek,Source,V});
deliver(#{author := A,topic := <<"feed:",Source/binary>>,value := V,revision := R}) -> stream_setup(A,R,{feed,Source,V}).
trace_line(A,Id,Text,R,Trace) ->
    case ba_session_scope:whereis(ba_chat) of
        undefined -> ok;
        Chat -> Chat ! {trace_line,A,Id,Text,R div 1000,Trace},ok
    end.

stream_setup(Author,Revision,Setup) -> audio_event({stream_setup,Author,Revision,Setup}).

publication_event(#{author := A,topic := <<"publication:",Source/binary>>,value := V,revision := R}) ->
    {publication,A,V#{<<"source">> => Source,<<"revision">> => R}}.

%% The part of this Device that keeps each kind of promise answers "not kept".
keeper(<<"publication:",Source/binary>>,Seen) -> audio_event({not_kept,Source,Seen});
keeper(_,_) -> ok.

audio_event(Message) ->
    case ba_session_scope:whereis(ba_audio_receiver) of
        undefined -> ok;
        Pid -> Pid ! Message,ok
    end.

session(Event) -> gen_server:cast(ba_session_scope:ref(ba_session),Event).
