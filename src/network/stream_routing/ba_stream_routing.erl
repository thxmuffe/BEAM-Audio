%% Route selection and addressed stream control. The subscription owner
%% executes these transitions so there is one decision at a time for a feed.
-module(ba_stream_routing).
-export([inputs/4,observe/2,probe/1,reset/1,received_flow/4,send/3]).

observe(Rows,S) -> update_feeds(fun(F,At) -> ba_audio_feed:observe(Rows,At,F) end,S).
probe(S) -> schedule_feed_probe(update_feeds(fun ba_audio_feed:probe/2,maps:remove(feed_probe,S))).
reset(S) -> maps:remove(feeds,S).

received_flow(Peer,Key,#{<<"attempt">> := Attempt,<<"held">> := Held},Providers) ->
    case maps:get({Peer,Key},Providers,undefined) of
        #{attempt := Attempt,media := Media} -> gen_server:cast(Media,{flow,Held});
        _ -> ok
    end.

%% ---- Incoming feed selection ------------------------------------------------------
inputs({Origin,Key,Inc}=Publication,Ssrc,Inputs,S)
        when is_integer(Ssrc),Ssrc>=0,Ssrc=<16#ffffffff,is_map(Inputs),map_size(Inputs)=<32 ->
    Feeds=maps:get(feeds,S,#{}),
    Targets=[{Peer,Source} || {Peer,Source,_} <- maps:values(Inputs)],
    Valid=ba_hex:valid(Origin,64) andalso ba_hex:valid(Inc,32) andalso valid_source_key(Key)
        andalso (is_map_key(Publication,Feeds) orelse map_size(Feeds)<16)
        andalso length(lists:usort(Targets))=:=map_size(Inputs)
        andalso lists:all(fun valid_input/1,maps:to_list(Inputs)),
    case Valid of
        false -> error;
        true when map_size(Inputs)=:=0 -> {ok,S#{feeds => maps:remove(Publication,Feeds)}};
        true ->
            Feed=case maps:get(Publication,Feeds,undefined) of
                #{ssrc := Ssrc}=Existing -> Existing;
                _ -> ba_audio_feed:new(Ssrc)
            end,
            {Next,Actions}=ba_audio_feed:inputs(Inputs,erlang:monotonic_time(millisecond),Feed),
            send_feed_actions(Actions),
            {ok,schedule_feed_probe(S#{feeds => Feeds#{Publication => Next}})}
    end;
inputs(_,_,_,_) -> error.

valid_input({Conn,{Peer,Key,Attempt}}) when is_integer(Conn),Conn>0,Conn=<16#ffffffff ->
    ba_hex:valid(Peer,64) andalso valid_source_key(Key) andalso ba_hex:valid(Attempt,32);
valid_input(_) -> false.
valid_source_key(Key) -> is_binary(Key) andalso byte_size(Key)>0 andalso byte_size(Key)=<128.

schedule_feed_probe(#{feeds := Feeds}=S) when map_size(Feeds)>0,not is_map_key(feed_probe,S) ->
    erlang:send_after(1000,self(),probe_feeds),S#{feed_probe => true};
schedule_feed_probe(S) -> S.

update_feeds(Update,#{feeds := Feeds}=S) ->
    Now=erlang:monotonic_time(millisecond),
    S#{feeds := maps:map(fun(_,Feed) ->
        {Next,Actions}=Update(Feed,Now),
        send_feed_actions(Actions),Next
    end,Feeds)};
update_feeds(_,S) -> S.

send_feed_actions(Actions) ->
    lists:foreach(fun({Action,{Peer,Key,Attempt}}) ->
        send(Peer,<<"flow:",Key/binary>>,fun() -> ba_stream_format:flow(Attempt,Action=:=hold) end)
    end,Actions).

%% A stream setup message to one Device: the value sent, or undefined when it
%% cannot be built (an endpoint without usable candidates): logged, and the
%% attempt times out.
send(Peer,Topic,Value) ->
    try V=Value(),ba_gossip:direct(Peer,Topic,V),V
    catch _:Why -> logger:warning("Stream setup ~ts not sent: ~p",[Topic,Why]),undefined end.

