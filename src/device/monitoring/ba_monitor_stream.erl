%% Public monitoring: one interest announcement, then each Device puts its
%% report on the river when its connections change, at most once a second
%% (?GAP_MS). Every Device keeps every Device's last report, so a Monitor
%% starts from them. Local terminal refreshes renew only a local lease.
-module(ba_monitor_stream).
-behaviour(gen_server).
-export([start_link/0,follow/0,interest_changed/0,block/4,valid_interest/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([comparable/1,send_changes/2]).
-endif.
-define(LEASE_MS,15000).
-define(BLOCK,720).
-define(GAP_MS,1000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
follow() ->
    gen_server:cast(ba_session_scope:ref(?MODULE),follow),
    case ba_published_state:read(ba_monitor_state) of
        {ok,#{value := Reports}} -> Reports;
        unknown -> #{}
    end.
interest_changed() -> gen_server:cast(ba_session_scope:ref(?MODULE),interest_changed).
block(Author,Revision,N,Value) ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{block,Author,Revision,N,Value}).
valid_interest(#{<<"watch">> := Watch,<<"enabled">> := Enabled}=V) when map_size(V)=:=2,is_boolean(Enabled) ->
    true=ba_hex:valid(Watch,32),ok.

init([]) ->
    process_flag(trap_exit,true),
    _=ba_published_state:open(ba_monitor_state),
    [ba_published_state:subscribe(K) || K <-
        [ba_membership_state,ba_direct_path_state,ba_audio_handler_state,ba_audio_receiver_state,ba_media_topology]],
    self() ! interests,
    {ok,#{watch => undefined,watchers => #{},reports => #{},versions => #{},blocks => #{},scheduled => false,revision => 0}}.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(follow,#{watch := undefined}=S) ->
    Watch=binary:encode_hex(crypto:strong_rand_bytes(16)),
    ba_gossip:promise(<<"monitor_interest">>,#{<<"watch">> => Watch,<<"enabled">> => true}),
    erlang:send_after(?LEASE_MS,self(),lease),
    {noreply,schedule(stored(S#{watch := Watch,lease => now_ms()+?LEASE_MS}))};
handle_cast(follow,S) -> {noreply,S#{lease => now_ms()+?LEASE_MS}};
handle_cast(interest_changed,S) -> {noreply,interests(S)};
handle_cast({block,Author,Revision,N,Value},S) -> {noreply,add_block(Author,Revision,N,Value,S)};
handle_cast(_,S) -> {noreply,S}.

handle_info(interests,S) -> {noreply,interests(S)};
handle_info(lease,#{watch := Watch,lease := Until}=S) when is_binary(Watch) ->
    case Until-now_ms() of
        Left when Left>0 -> erlang:send_after(Left,self(),lease),{noreply,S};
        _ ->
            ba_gossip:promise(<<"monitor_interest">>,#{<<"watch">> => Watch,<<"enabled">> => false}),
            {noreply,publish(S#{watch := undefined,reports := #{},versions => #{},blocks := #{}})}
    end;
handle_info(lease,S) -> {noreply,S};
handle_info({published_state,_,_,_},S) -> {noreply,schedule(S)};
handle_info(sample,#{job := _}=S) -> {noreply,S#{scheduled := false,again => true}};
handle_info(sample,S) ->
    {_,Ref}=ba_session_scope:spawn_monitor(fun() -> exit({report,local_report()}) end),
    {noreply,S#{scheduled := false,job => Ref}};
handle_info({'DOWN',Ref,process,_,{report,Report}},#{job := Ref}=S) ->
    Next=send_changes(Report,maps:remove(job,S)),
    {noreply,case maps:get(again,Next,false) of true -> schedule(maps:remove(again,Next));false -> Next end};
handle_info({'DOWN',Ref,process,_,_},#{job := Ref}=S) ->
    {noreply,maps:remove(job,S)};
handle_info(_,S) -> {noreply,S}.

terminate(_,#{watch := Watch,revision := Last}=S) ->
    Revision=max(Last+1,erlang:system_time(microsecond)),
    [try ba_gossip:observe_now(self,<<"monitor_report:0">>,#{<<"report">> => Revision,
        <<"data">> => ba_cose:encode(#{<<"departed">> => true}),<<"more">> => false}) catch exit:_ -> ok end
     || is_map_key(published,S)],
    case Watch of
        undefined -> ok;
        _ -> try ba_gossip:observe_now(self,<<"monitor_interest">>,#{<<"watch">> => Watch,<<"enabled">> => false})
             catch exit:_ -> ok end
    end.

interests(S) ->
    {Public,_}=ba_authentication:identity(),Self=binary:encode_hex(Public),
    Watchers=maps:from_list([{Peer,Watch} || {Peer,#{<<"enabled">> := true,<<"watch">> := Watch}} <-
        maps:to_list(ba_gossip:values(<<"monitor_interest">>)),Peer=/=Self]),
    schedule(S#{watchers := Watchers}).

schedule(#{scheduled := true}=S) -> S;
schedule(#{watch := undefined,watchers := Watchers}=S) when map_size(Watchers)=:=0 -> S;
schedule(S) ->
    Wait=case maps:find(sent_at,S) of {ok,At} -> At+?GAP_MS-now_ms();error -> 0 end,
    erlang:send_after(max(100,Wait),self(),sample),S#{scheduled := true}.

local_report() ->
    {ok,#{value := #{capabilities := Caps,audio := Audio}}}=ba_published_state:read(ba_audio_handler_state),
    Snapshot=ba_connection_map:report(),
    #{capabilities => Caps,snapshot => Snapshot,levels => public_levels(Audio)}.

%% Meters are meaningful only for active signals and when public inspection
%% is already permitted. No silence heartbeat or per-report sampling timestamp.
public_levels(Audio) ->
    case ba_device_permission:allowed(inspect) andalso ba_device_config:policy(inspect)=:=always of
        false -> #{};
        true ->
            maps:from_list([{atom_to_binary(Key),Meter#{<<"meter_age_ms">> => 0}} ||
                {Key,#{state := running,meter := #{<<"meter_age_ms">> := Age}=M}} <- maps:to_list(Audio),Age=<1000,
                Meter <- [maps:map(fun(_,V) -> round(V) end,maps:with([<<"peak_db">>,<<"rms_db">>],M))]])
    end.

%% Connections only: timestamps, counters, measurements and meters change
%% all the time and would make reports frequent. A path that starts
%% sending audio is a change.
comparable(#{capabilities := Caps,snapshot := Snapshot}) ->
    Media=lists:sort([E#{<<"native">> := [maps:get(<<"audio_sent">>,N,0)>0 || N <- maps:get(<<"native">>,E)]}
        || E <- maps:get(<<"media">>,Snapshot)]),
    {maps:remove(<<"revision">>,Caps),
     maps:without([<<"at_us">>,<<"audio">>,<<"audio_measurements">>],Snapshot#{<<"media">> := Media})}.

send_changes(#{snapshot := #{<<"device">> := Self}}=Report,#{watchers := Watchers,revision := Last}=S) ->
    Comparable=comparable(Report),Revision=max(Last+1,erlang:system_time(microsecond)),
    Next=case map_size(Watchers)>0 andalso maps:get(published,S,undefined)=/=Comparable of
        true -> publish_report(Revision,Report),S#{published => Comparable,sent_at => now_ms(),revision := Revision};
        false -> S#{revision := Revision}
    end,
    case maps:get(watch,S) of
        undefined -> Next;
        _ ->
            Reports=maps:get(reports,Next),
            case maps:find(Self,Reports) of
                {ok,Previous} ->
                    case comparable(Previous)=:=Comparable of
                        true -> Next;
                        false -> publish(Next#{reports := Reports#{Self => Report#{revision => Revision,
                            received_at_ms => erlang:system_time(millisecond)}}})
                    end;
                error -> publish(Next#{reports := Reports#{Self => Report#{revision => Revision,
                    received_at_ms => erlang:system_time(millisecond)}}})
            end
    end.

%% Meters travel in their own levels gossip; the report carries none.
publish_report(Revision,#{capabilities := Caps,snapshot := Snapshot}) ->
    Body=ba_cose:encode(#{<<"capabilities">> => Caps,<<"snapshot">> => ba_connection_map:encode_report(Snapshot),
        <<"levels">> => #{}}),
    Blocks=split(Body),
    case length(Blocks)=<32 of
        true ->
            Last=length(Blocks)-1,
            [ba_gossip:observe(self,<<"monitor_report:",(integer_to_binary(N))/binary>>,
                #{<<"report">> => Revision,<<"data">> => Data,<<"more">> => N<Last}) || {N,Data} <- lists:zip(lists:seq(0,Last),Blocks)];
        false -> logger:warning("Monitor report exceeds the block limit")
    end.

%% Every Device's last report is already kept here; start from those.
stored(S) ->
    lists:foldl(fun(N,Acc) ->
        maps:fold(fun(Author,#{<<"report">> := Revision}=Value,In) -> add_block(Author,Revision,N,Value,In) end,
                  Acc,ba_gossip:values(<<"monitor_report:",(integer_to_binary(N))/binary>>))
    end,S,lists:seq(0,31)).

add_block(Author,Revision,N,#{<<"data">> := Data,<<"more">> := More},#{watch := Watch,reports := Reports,blocks := Pending}=S)
        when is_binary(Watch) ->
    Versions=maps:get(versions,S,#{}),
    Previous=maps:get(Author,Versions,maps:get(revision,maps:get(Author,Reports,#{}),0)),
    {R,Parts}=maps:get(Author,Pending,{Revision,#{}}),
    case Revision>Previous andalso Revision>=R of
        false -> S;
        true ->
            Blocks=(case Revision=:=R of true -> Parts;false -> #{} end)#{N => {Data,More}},
            case complete(Author,Blocks) of
                {ok,departed} ->
                    publish(S#{reports := maps:remove(Author,Reports),versions => Versions#{Author => Revision},
                        blocks := maps:remove(Author,Pending)});
                {ok,Report} ->
                    publish(S#{reports := Reports#{Author => Report#{revision => Revision,
                            received_at_ms => erlang:system_time(millisecond)}},versions => Versions#{Author => Revision},
                        blocks := maps:remove(Author,Pending)});
                _ -> S#{blocks := Pending#{Author => {Revision,Blocks}}}
            end
    end;
add_block(_,_,_,_,S) -> S.

split(Bin) when byte_size(Bin)=< ?BLOCK -> [Bin];
split(<<Block:?BLOCK/binary,Rest/binary>>) -> [Block|split(Rest)].

complete(Author,Parts) ->
    case [N || {N,{_,false}} <- maps:to_list(Parts)] of
        [Last] when map_size(Parts)=:=Last+1 ->
            try
                Data=iolist_to_binary([element(1,maps:get(N,Parts)) || N <- lists:seq(0,Last)]),
                decode(Author,ba_cose:decode(Data))
            catch error:_ -> error end;
        _ -> incomplete
    end.

decode(_,#{<<"departed">> := true}=V) when map_size(V)=:=1 -> {ok,departed};
decode(Author,#{<<"capabilities">> := Caps,<<"snapshot">> := Encoded,<<"levels">> := Levels}=V) ->
    true=map_size(V)=:=3,ok=ba_reads:validate_public_capabilities(Caps),
    #{check := Check}=ba_gossip_record:topic(<<"levels">>),
    true=is_map(Levels),
    [ok=Check(#{<<"sampled_at_ms">> => erlang:system_time(millisecond),<<"levels">> => Levels}) || map_size(Levels)>0],
    #{session := Session}=ba_session:published_status(),
    {ok,Snapshot}=ba_connection_map:decode_report(Encoded,Author,Session),
    {ok,#{capabilities => Caps,snapshot => Snapshot,levels => Levels}}.
publish(#{reports := Reports}=S) -> ok=ba_published_state:publish(ba_monitor_state,Reports),S.
now_ms() -> erlang:monotonic_time(millisecond).
