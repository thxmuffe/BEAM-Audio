%% Broadcasts between this Device's Sessions. A Device in several Sessions
%% listens to each Broadcast once, and as a Bridge offers it on in its other
%% Sessions. Only the stream crosses: no gossip, chat, volume or rights.
%%
%% To listeners a Bridge is an ordinary publisher. Its offer's source key says
%% whose Broadcast it is, how many crossings it made and how many it still may
%% make (the broadcaster's Reach). A Broadcast is known by the Device it comes
%% from. A Bridge offers only what it receives with fewer crossings, so a chain
%% of Bridges can never feed itself.
%%
%% Every Session's audio Worker decides for its own Session from the same
%% published views (copies/1), without a process that owns them all.
-module(ba_stream_bridge).
-export([enabled/0,reach/0,bridged/1,on_air/1,heard/1,origin/2,plan/1,plan/4,gossip_topic/1,gossip_event/1]).
-define(LIMIT,8).

enabled() -> swarm_settings:get(bridge,false)=:=true.
reach() -> case swarm_settings:get(reach,0) of N when is_integer(N),N>=0,N=<?LIMIT -> N;_ -> 0 end.

%% The broadcaster's promise; a Session without one lets nothing cross.
gossip_topic(<<"reach">>) -> {reach,promise,infinity,fun(N) -> true=is_integer(N) andalso N>=0 andalso N=<?LIMIT,ok end};
gossip_topic(_) -> undefined.
gossip_event({delivered,_}) -> swarm_published_state:notify_all(audio_input_changed),ok;
gossip_event(_) -> ok.

key(Origin,Crossings,Left) ->
    <<"bridge:",Origin/binary,$:,(integer_to_binary(Crossings))/binary,$:,(integer_to_binary(Left))/binary>>.
bridged(<<"bridge:",Origin:64/binary,$:,Crossings,$:,Left>>)
        when Crossings>=$1,Crossings=<$0+?LIMIT,Left>=$0,Left=<$0+?LIMIT ->
    case swarm_hex:valid(Origin,64) of true -> {Origin,Crossings-$0,Left-$0};false -> false end;
bridged(_) -> false.
%% Whose sound an offer carries.
origin(Device,Key) -> case bridged(Key) of {Origin,_,_} -> Origin;false -> Device end.
%% The Devices whose Broadcasts reach this Session, directly or over a Bridge.
%% Who sends sound to this Session: a Device, or {Bridge,broadcaster,its name}.
heard(Offers) -> lists:usort([case bridged(K) of false -> D;{Origin,_,_} -> {D,Origin,N} end ||
    #{device := D,source_key := K,name := N} <- Offers]).
on_air(Audio) ->
    lists:usort(ba_stream_host:on_air_offers(Audio)++
        [Origin || #{source_key := K,paused := false} <- maps:get(offers,Audio,[]),{Origin,_,_} <- [bridged(K)]]).

%% For the current Session: offers of others to leave alone, because this Device
%% hears that Broadcast better elsewhere, and what it offers here as a Bridge.
plan(Current) ->
    Copies=[C || #{id := Id,session := Session} <- swarm_sessions:tabs(),is_binary(Session),
        C <- swarm_session_scope:run(Id,fun() -> copies(Id) end)],
    plan(swarm_authentication:device_id(),Current,Copies,enabled()).

copies(Id) ->
    View=ba_stream_host:published_snapshot(),
    Reach=try swarm_gossip:values(<<"reach">>) catch error:badarg -> #{} end,
    Media=ba_stream_host:published_carriers(),
    %% Elsewhere nobody knows the broadcaster, so the offer carries its name.
    Names=swarm_device_facts:get([D || #{device := D,source_key := K} <- maps:get(offers,View,[]),bridged(K)=:=false]),
    [begin
        {Origin,Crossings,Left}=case bridged(Key) of
            false -> {Device,0,maps:get(Device,Reach,0)};
            Named -> Named
        end,
        {Pid,Fresh}=maps:get({Device,Key},Media,{undefined,false}),
        #{session => Id,device => Device,key => Key,origin => Origin,crossings => Crossings,left => Left,
          media => Pid,fresh => Fresh,offer => named(maps:get(Device,Names,#{}),maps:with([name,incarnation,paused,profiles],O))}
    end || #{device := Device,source_key := Key}=O <- maps:get(offers,View,[]),
           Key=:=ba_stream_payload:broadcast_source() orelse bridged(Key)=/=false,
           not swarm_exclusions:blocked(Device)].

named(#{<<"name">> := <<_,_/binary>>=Name},Offer) when byte_size(Name)=<128 -> Offer#{name := Name};
named(_,Offer) -> Offer.

plan(Self,Current,Copies,Bridge) ->
    lists:foldl(fun(Of,{Skip,Carry}) ->
        Here=[C || #{session := S}=C <- Of,S=:=Current],
        #{session := From,crossings := N,left := Left,origin := Origin}=Best=best(Of),
        Skipped=[{D,K} || #{device := D,key := K}=C <- Here,Origin=:=Self orelse C=/=Best],
        %% Equal Bridges both offer: listeners choose one and keep the other.
        Wanted=Bridge andalso Origin=/=Self andalso From=/=Current andalso Left>0
            andalso not lists:any(fun(#{crossings := C}) -> C=<N end,Here),
        {Skipped++Skip,case Wanted of
            true -> Carry#{key(Origin,N+1,Left-1) => maps:with([media,fresh,offer,origin],Best)};
            false -> Carry
        end}
    end,{[],#{}},maps:values(maps:groups_from_list(fun(#{origin := O}) -> O end,Copies))).

%% The fewest crossings; between equals, the one already playing.
best(Copies) ->
    element(2,lists:min([{{N,not is_pid(Pid),S,D,K},C} || #{crossings := N,media := Pid,session := S,device := D,key := K}=C <- Copies])).
