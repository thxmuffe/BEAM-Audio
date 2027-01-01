%% Signed record format and topic rules. No process or transport state.
-module(swarm_gossip_record).
-export([sign/5,check/3,topic/1,priority/1,alive/3,alive/4,valid_time/2,delivery/1,forwarding/1,retained/1,stands/1]).
-export([decision/1,new/5,live/4]).
-export_type([decision/0,kind/0,subject/0,delivery/0,forwarding/0,definition/0,gossip_record/0]).
-type gossip_record() :: #{author := binary(),subject := binary(),topic := binary(),
                    value := term(),revision := integer()}.

%% Only literal wire patterns select atoms. IDs stay binary.
%% The Device lane's own topics; other parts name theirs (swarm_gossip_owners).
-type kind() :: here | ban | path | neighbour_search | neighbour_callback | neighbour
              | kept | atom().
-type decision() :: request | accepted | full.
-type subject() :: self | session | device.
%% How a record travels (its topic decides):
%%   river        through every node of the Session, kept and repaired
%%   neighbours   one hop, to every neighbour
%%   group        among a named group's members only, who pass it on
%%   path         to one Device: directly, or relayed along a route
%%   setup        a direct path's setup: through Reception until it works
%%   introduction a neighbour search spread a few hops
%% Who a record is about is its subject; who may read it, its seal
%% (swarm_gossip_seal).
-type delivery() :: river | neighbours | group | path | setup | introduction.
-type forwarding() :: always | until_handled.
-type definition() :: #{kind := kind(), subject := subject(),
                        lifetime := pos_integer() | infinity, check := fun((term()) -> ok),
                        delivery => delivery(), forwarding => forwarding(),
                        priority => immediate | staggered, tracked => true,
                        observed => true, retain => boolean(), remember => boolean(), copied => true, news => boolean(),
                        now_only => boolean(), route => true,
                        deadline => true, back => [binary()]}.

-define(SKEW_MS,300000).
%% Every record fits one datagram (PLAN 4c step 2): a signed record of at most
%% this many bytes, sealed alone in a records message, stays under the limit.
%% Gossip and IP split nothing; a longer value is several records. Each topic keeps its values within it.
-define(RECORD_MAX,1090).
%% Within it: a path promise's candidates in all.
-define(PATH_CANDIDATES,640).
-define(SEARCH_MS,20000).
-define(NEIGHBOUR_REQUEST_MS,8000).
%% Signed with the Session ID as COSE external AAD.
-define(DOMAIN,<<"beamaudio-gossip-record/v4:">>).
-define(WIRE_HEX,[{<<"author">>,64},{<<"join">>,128}]).

-spec alive(binary(),integer(),integer()) -> boolean().
alive(Topic,Rev,Now) ->
    live(topic(Topic),Rev,Now).
live(#{lifetime := Lifetime},Rev,Now) ->
    case Lifetime of infinity -> true;Life -> Rev+Life>Now end.
%% A topic with a deadline carries it, signed, in its value: at most its lifetime away.
-spec alive(binary(),term(),integer(),integer()) -> boolean().
alive(Topic,Value,Rev,Now) -> live(topic(Topic),Value,Rev,Now).
-spec live(definition(),term(),integer(),integer()) -> boolean().
live(#{deadline := true,lifetime := Max}=Definition,#{<<"expires_ms">> := End},Rev,Now) ->
    live(Definition,Rev,Now) andalso End>Now andalso End>=Rev andalso End-Rev=<Max;
live(Definition,_,Rev,Now) -> live(Definition,Rev,Now).
%% ---- Records (pure) ----------------------------------------------------------------
%% Locally signed and verified records have the same internal fields.
-spec new(binary(),binary(),binary(),term(),integer()) -> gossip_record().
new(Author,Subject,Topic,Value,Rev) ->
    #{author => Author,subject => Subject,topic => Topic,value => Value,revision => Rev}.

%% A COSE_Sign1 (swarm_cose) in CBOR. The subject is sent only for records
%% addressed to one Device; otherwise the topic says whose it is (the
%% author's own, or the Session's).
-spec sign(#{session := binary(),join := binary()},binary(),binary(),
           {binary(),binary(),term()},integer()) -> binary().
sign(#{session := Session,join := Join},Author,Private,{Subject,Topic,Value},Rev) ->
    #{subject := Kind}=Definition=definition(Topic),
    ok=valid(Author,Subject,Definition,Value,Session),
    Base=#{<<"author">> => Author,<<"join">> => Join,<<"topic">> => Topic,<<"value">> => Value,<<"revision">> => Rev},
    Body=case Kind of device -> Base#{<<"subject">> => Subject};_ -> Base end,
    Packet=swarm_cose:sign1(<<?DOMAIN/binary,Session/binary>>,swarm_cose:fields(to_wire,Body,wire_hex(Kind)),Private),
    true=byte_size(Packet)=<?RECORD_MAX,Packet.

%% {ok, Record} for a valid, signed, live record of this Session; else error.
-spec check(binary(),#{session := binary(),invitation := binary()},integer()) -> {ok,gossip_record()} | error.
check(Packet,#{session := Session,invitation := Invitation},Now) ->
    try
        true=is_binary(Packet) andalso byte_size(Packet)=<?RECORD_MAX,
        #{<<"author">> := Claimed}=swarm_cose:peek(Packet),
        true=is_binary(Claimed) andalso byte_size(Claimed)=:=32,
        Wire=swarm_cose:verify1(<<?DOMAIN/binary,Session/binary>>,Packet,Claimed),
        #{<<"topic">> := Topic}=Wire,
        #{subject := Kind}=Definition=definition(Topic),
        Addressed=[<<"subject">> || Kind=:=device],
        swarm_json:exact(Wire,[<<"author">>,<<"join">>,<<"topic">>,<<"value">>,<<"revision">>|Addressed]),
        #{<<"author">> := Author,<<"join">> := Join,
          <<"value">> := Value,<<"revision">> := Rev}=Body=swarm_cose:fields(from_wire,Wire,wire_hex(Kind)),
        Subject=subject(Kind,Author,Session,Body),
        true=swarm_authentication:joined(Session,Author,Join,Invitation),
        ok=valid(Author,Subject,Definition,Value,Session),
        true=valid_time(Definition,Value,Rev,Now),
        {ok,new(Author,Subject,Topic,Value,Rev)}
    catch _:_ -> error end.

-spec valid_time(#{topic := binary(),value := term(),revision := integer()},integer()) -> boolean().
valid_time(#{topic := Topic,value := Value,revision := Rev},Now) ->
    valid_time(topic(Topic),Value,Rev,Now).
valid_time(Definition,Value,Rev,Now) ->
    is_integer(Rev) andalso Rev>0 andalso Rev=<Now+?SKEW_MS andalso live(Definition,Value,Rev,Now).

-spec definition(binary()) -> definition().
definition(Topic) when is_binary(Topic),byte_size(Topic)=<160 -> topic(Topic).

subject(self,Author,_,_) -> Author;
subject(session,_,Session,_) -> Session;
subject(device,_,_,#{<<"subject">> := Subject}) -> Subject.

wire_hex(device) -> [{<<"subject">>,64}|?WIRE_HEX];
wire_hex(_) -> ?WIRE_HEX.

valid(Author,Subject,#{subject := Kind,check := Check}=Definition,Value,Session) ->
    %% A group record names its group.
    true=delivery(Definition)=/=group orelse swarm_hex:valid(maps:get(<<"group">>,Value),32),
    true=case Kind of self -> Subject=:=Author;session -> Subject=:=Session;
                      device -> swarm_hex:valid(Subject,64) andalso Subject=/=Author end,
    ok=Check(Value).

%% ---- Topics ----------------------------------------------------------------------
%% Subject, lifetime, validation, delivery and retention live with each topic.
%% Most topics flow through the river and retain their newest revision.
%% Local forwarding policy. Never trust a priority supplied on the wire.
-spec priority(definition()) -> immediate | staggered.
priority(Definition) -> maps:get(priority,Definition,immediate).

-spec delivery(definition()) -> delivery().
delivery(Definition) -> maps:get(delivery,Definition,river).
-spec forwarding(definition()) -> forwarding().
forwarding(#{forwarding := Rule}) -> Rule;
forwarding(Definition) ->
    case delivery(Definition) of river -> always;_ -> until_handled end.
-spec retained(definition()) -> boolean().
retained(Definition) -> maps:get(retain,Definition,true).
%% Whether the newest revision alone tells everything: then an older one that
%% still waits for its reader is not worth reading.
-spec stands(definition()) -> boolean().
stands(Definition) ->
    retained(Definition) andalso not maps:get(news,Definition,false) andalso not maps:get(now_only,Definition,false).

-spec topic(binary()) -> definition().
%% One-shot orderly departure. Connected paths establish presence.
topic(<<"here">>) -> #{kind => here,subject => self,lifetime => 10000,delivery => neighbours,retain => false,now_only => true,
    check => fun(false) -> ok end};
%% A ban holder's word about one Device: banned or not. The newest record from
%% any author stands for the Session; every Device refuses a banned Device's
%% records. Its author keeps it across restarts (remember).
topic(<<"ban">>) -> #{kind => ban,subject => device,lifetime => infinity,remember => true,check => fun ban/1};
%% A Device's direct path to one neighbour: its ICE credentials and candidates,
%% and the neighbour's agent they answer (swarm_direct_path). The newest one stands.
topic(<<"path">>) -> #{kind => path,subject => device,lifetime => 60000,delivery => setup,check => fun path/1};
topic(<<"neighbour_search:",Search:32/binary>>) ->
    true=swarm_hex:valid(Search,32),
    #{kind => neighbour_search,subject => self,lifetime => ?SEARCH_MS,delivery => introduction,retain => false,check => fun(true) -> ok end};
topic(<<"neighbour_callback:",Search:32/binary>>) ->
    true=swarm_hex:valid(Search,32),
    #{kind => neighbour_callback,subject => device,lifetime => ?SEARCH_MS,delivery => setup,retain => false,check => fun path/1};
topic(<<"spares">>) -> #{kind => spares,subject => device,lifetime => 5000,delivery => neighbours,retain => false,check => fun swarm_spares:valid/1};
topic(<<"protocol">>) -> #{kind => protocol,subject => device,lifetime => 5000,delivery => neighbours,retain => false,check => fun swarm_protocol:valid/1};
topic(<<"neighbour">>) -> #{kind => neighbour,subject => device,lifetime => ?NEIGHBOUR_REQUEST_MS,delivery => neighbours,retain => false,check => fun neighbour_value/1};
%% Whether a Device's promise on Promise, at the revision named, was kept,
%% addressed to that Device. Bound to a revision, it never misleads later.
topic(<<"kept:",Promise/binary>>) ->
    #{subject := self,lifetime := infinity}=topic(Promise),
    #{kind => kept,subject => device,lifetime => infinity,check => fun kept/1};
%% Every other topic is on a lane of its own (swarm_gossip_owners). An unknown topic fails here and is rejected.
topic(Topic) -> swarm_gossip_owners:definition(Topic).

ban(#{<<"banned">> := Banned}=V) when map_size(V)=:=1,is_boolean(Banned) -> ok.
neighbour_value(#{<<"join">> := Join,<<"decision">> := Decision}=V) when map_size(V)=:=2 ->
    true=swarm_hex:valid(Join,32),
    _=decision(Decision),ok.

-spec decision(binary()) -> decision().
decision(<<"request">>) -> request;
decision(<<"accepted">>) -> accepted;
decision(<<"full">>) -> full.

path(#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs,<<"to">> := To}=V) when map_size(V)=:=4 ->
    [true=is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256 || X <- [U,P]],
    true=To=:=null orelse (is_binary(To) andalso byte_size(To)>0 andalso byte_size(To)=<256),
    true=is_map(Cs) andalso map_size(Cs)=<8,
    maps:foreach(fun(N,C) -> true=byte_size(N)=<2 andalso is_binary(C) andalso byte_size(C)=<256 end,Cs),
    true=lists:sum([byte_size(C) || C <- maps:values(Cs)])=<?PATH_CANDIDATES,ok.

kept(#{<<"kept">> := Kept,<<"revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Kept) -> true=swarm_json:count(Rev) andalso Rev>0,ok.
