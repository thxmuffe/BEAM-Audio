%% Signed record format and topic rules. No process or transport state.
-module(ba_gossip_record).
-export([sign/5,check/3,topic/1,priority/1,alive/3,alive/4,valid_time/2,delivery/1,forwarding/1,retained/1]).
-export([decision/1,new/5,live/4]).
-export_type([decision/0,kind/0,subject/0,delivery/0,forwarding/0,definition/0,gossip_record/0]).
-type gossip_record() :: #{author := binary(),subject := binary(),topic := binary(),
                    value := term(),revision := integer()}.

%% Only literal wire patterns select atoms. IDs stay binary.
-type kind() :: here | playback | publication | watch_delay | delays
              | response | privileges | session_name | response_setting | wish
              | privilege | ban | rating | playback_step | playback_result
              | calibration | chat | path | neighbour_search | neighbour_callback | neighbour
              | listen | stream | flow | observation | seek
              | feed | kept | collect_request | watch_graph | collect_answer
              | request | answer.
-type decision() :: request | accepted | full.
-type subject() :: self | session | device.
-type delivery() :: gossip | neighbour | setup | introduction | addressed.
-type forwarding() :: always | until_handled.
-type definition() :: #{kind := kind(), subject := subject(),
                        lifetime := pos_integer() | infinity, check := fun((term()) -> ok),
                        delivery => delivery(), forwarding => forwarding(),
                        retain => boolean(), remember => boolean(), news => boolean(),
                        now_only => boolean(), route => true}.

-define(SKEW_MS,300000).
%% Every record fits one datagram (PLAN 4c step 2): a signed record of at most
%% this many bytes, sealed alone in a records message, stays under the limit.
%% Nothing is split, by gossip or by IP; each topic keeps its values within it.
-define(RECORD_MAX,1090).
%% Within it: a chat line's text, and a path promise's candidates in all.
-define(CHAT_MAX,800).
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
%% Session-wide requests and answers carry their signed absolute deadline.
-spec alive(binary(),term(),integer(),integer()) -> boolean().
alive(Topic,Value,Rev,Now) -> live(topic(Topic),Value,Rev,Now).
-spec live(definition(),term(),integer(),integer()) -> boolean().
live(#{kind := Kind}=Definition,#{<<"expires_ms">> := End},Rev,Now) ->
    live(Definition,Rev,Now) andalso (not deadline(Kind) orelse End>Now andalso End>=Rev andalso End-Rev=<ba_quiescence:max_ms());
live(Definition,_,Rev,Now) -> live(Definition,Rev,Now).
-spec deadline(kind()) -> boolean().
deadline(collect_request) -> true;
deadline(collect_answer) -> true;
deadline(watch_graph) -> true;
deadline(_) -> false.
%% ---- Records (pure) ----------------------------------------------------------------
%% Locally signed and verified records have the same internal fields.
-spec new(binary(),binary(),binary(),term(),integer()) -> gossip_record().
new(Author,Subject,Topic,Value,Rev) ->
    #{author => Author,subject => Subject,topic => Topic,value => Value,revision => Rev}.

%% A COSE_Sign1 (ba_cose) in CBOR. The subject is sent only for records
%% addressed to one Device; otherwise the topic says whose it is (the
%% author's own, or the Session's).
-spec sign(#{session := binary(),join := binary()},binary(),binary(),
           {binary(),binary(),term()},integer()) -> binary().
sign(#{session := Session,join := Join},Author,Private,{Subject,Topic,Value},Rev) ->
    #{subject := Kind}=Definition=definition(Topic),
    ok=valid(Author,Subject,Definition,Value,Session),
    Base=#{<<"author">> => Author,<<"join">> => Join,<<"topic">> => Topic,<<"value">> => Value,<<"revision">> => Rev},
    Body=case Kind of device -> Base#{<<"subject">> => Subject};_ -> Base end,
    Packet=ba_cose:sign1(<<?DOMAIN/binary,Session/binary>>,ba_cose:fields(to_wire,Body,wire_hex(Kind)),Private),
    true=byte_size(Packet)=<?RECORD_MAX,Packet.

%% {ok, Record} for a valid, signed, live record of this Session; else error.
-spec check(binary(),#{session := binary(),invitation := binary()},integer()) -> {ok,gossip_record()} | error.
check(Packet,#{session := Session,invitation := Invitation},Now) ->
    try
        true=is_binary(Packet) andalso byte_size(Packet)=<?RECORD_MAX,
        #{<<"author">> := Claimed}=ba_cose:peek(Packet),
        true=is_binary(Claimed) andalso byte_size(Claimed)=:=32,
        Wire=ba_cose:verify1(<<?DOMAIN/binary,Session/binary>>,Packet,Claimed),
        #{<<"topic">> := Topic}=Wire,
        #{subject := Kind}=Definition=definition(Topic),
        Addressed=[<<"subject">> || Kind=:=device],
        ba_json:exact(Wire,[<<"author">>,<<"join">>,<<"topic">>,<<"value">>,<<"revision">>|Addressed]),
        #{<<"author">> := Author,<<"join">> := Join,
          <<"value">> := Value,<<"revision">> := Rev}=Body=ba_cose:fields(from_wire,Wire,wire_hex(Kind)),
        Subject=subject(Kind,Author,Session,Body),
        true=ba_authentication:joined(Session,Author,Join,Invitation),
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

valid(Author,Subject,#{subject := Kind,check := Check},Value,Session) ->
    true=case Kind of self -> Subject=:=Author;session -> Subject=:=Session;
                      device -> ba_hex:valid(Subject,64) andalso Subject=/=Author end,
    ok=Check(Value).

%% ---- Topics ----------------------------------------------------------------------
%% Subject, lifetime, validation, delivery and retention live with each topic.
%% Most topics flow through the river and retain their newest revision.
%% Local forwarding policy. Never trust a priority supplied on the wire.
-spec priority(definition()) -> immediate | staggered.
priority(#{kind := chat}) -> staggered;
priority(_) -> immediate.

-spec delivery(definition()) -> delivery().
delivery(Definition) -> maps:get(delivery,Definition,gossip).
-spec forwarding(definition()) -> forwarding().
forwarding(#{forwarding := Rule}) -> Rule;
forwarding(Definition) ->
    case delivery(Definition) of gossip -> always;_ -> until_handled end.
-spec retained(definition()) -> boolean().
retained(Definition) -> maps:get(retain,Definition,true).

-spec topic(binary()) -> definition().
%% One-shot orderly departure. Connected paths establish presence.
topic(<<"here">>) -> #{kind => here,subject => self,lifetime => 10000,delivery => neighbour,retain => false,now_only => true,
    check => fun(false) -> ok end};
topic(<<"playback">>) -> #{kind => playback,subject => self,lifetime => infinity,delivery => neighbour,check => fun playback/1};
topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    #{kind => publication,subject => self,lifetime => infinity,check => fun(V) -> publication(Source,V) end};
%% Each request for fresh meters names when it was made, so each is news.
%% The Automatic writer asks for delay summaries (ba_response_time): each renewal is news.
topic(<<"watch_delay">>) -> #{kind => watch_delay,subject => self,lifetime => 60000,news => true,check => fun(true) -> ok end};
%% What the listeners add up to, as the Automatic writer sees them: a figure for the screen and the ratings.
topic(<<"delays">>) -> #{kind => delays,subject => session,lifetime => 60000,news => true,check => fun delays/1};
topic(<<"response">>) -> #{kind => response,subject => session,lifetime => 160000,news => true,check => fun response/1};
%% The privileges this Device holds (PLAN 4d): a promise nobody checks.
topic(<<"privileges">>) -> #{kind => privileges,subject => self,lifetime => infinity,check => fun privileges/1};
%% Session settings a grant holder sets: the newest revision from any author stands.
topic(<<"session_name">>) -> #{kind => session_name,subject => session,lifetime => infinity,check => fun session_name/1};
%% Selecting Automatic again is a fresh calibration, even at the same budget.
topic(<<"response_setting">>) -> #{kind => response_setting,subject => session,lifetime => infinity,news => true,check => fun response_setting/1};
%% This Device would like a privilege, or a Session setting a grant holder
%% writes. A grant holder answers; the wish stands until answered or asked again.
topic(<<"wish:",What/binary>>) ->
    #{kind => wish,subject => self,lifetime => infinity,news => true,forwarding => wish_forwarding(What),check => wish(What)};
%% A grant holder's answer about one Device: held (given) or not (declined or
%% taken back). The Device follows the newest answer from any author.
topic(<<"privilege:",Wire/binary>>) ->
    true=ba_privileges:valid([Wire]),
    #{kind => privilege,subject => device,lifetime => infinity,news => true,check => fun privilege_answer/1};
%% A ban holder's word about one Device: banned or not. The newest record from
%% any author stands for the Session; every Device refuses a banned Device's
%% records. Its author keeps it across restarts (remember).
topic(<<"ban">>) -> #{kind => ban,subject => device,lifetime => infinity,remember => true,check => fun ban/1};
%% Playback control of a Device's own system-audio publication, and its result.
%% How a Device is doing (ba_rating), told to its neighbours only.
topic(<<"rating">>) -> #{kind => rating,subject => self,lifetime => infinity,delivery => neighbour,check => fun rating/1};
topic(<<"playback_step">>) ->
    #{kind => playback_step,subject => device,lifetime => 30000,news => true,now_only => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_step">>}) end};
topic(<<"playback_result">>) ->
    #{kind => playback_result,subject => device,lifetime => 60000,news => true,check => fun(V) -> ba_playback_control:validate(V#{<<"kind">> => <<"playback_result">>}) end};
%% Short-lived control records, independent of replayable Chat history. One
%% hop: a calibration round belongs to one neighbour group (ba_session_calibration).
topic(<<"calibrate:",Id/binary>>) ->
    true=ba_hex:valid(Id,32),
    #{kind => calibration,subject => self,lifetime => 6000,now_only => true,delivery => neighbour,check => fun calibration/1};
%% A chat line, for an hour: a Device that joins later sees the last hour.
topic(<<"chat:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{kind => chat,subject => session,lifetime => 3600000,check => fun chat/1};
%% A Device's direct path to one neighbour: its ICE credentials and candidates,
%% and the neighbour's agent they answer (ba_direct_path). The newest one stands.
topic(<<"path">>) -> #{kind => path,subject => device,lifetime => 60000,delivery => setup,check => fun path/1};
topic(<<"neighbour_search:",Search:32/binary>>) ->
    true=ba_hex:valid(Search,32),
    #{kind => neighbour_search,subject => self,lifetime => ?SEARCH_MS,delivery => introduction,retain => false,check => fun(true) -> ok end};
topic(<<"neighbour_callback:",Search:32/binary>>) ->
    true=ba_hex:valid(Search,32),
    #{kind => neighbour_callback,subject => device,lifetime => ?SEARCH_MS,delivery => setup,retain => false,check => fun path/1};
topic(<<"neighbour">>) -> #{kind => neighbour,subject => device,lifetime => ?NEIGHBOUR_REQUEST_MS,delivery => neighbour,retain => false,check => fun neighbour_value/1};
%% Stream setup, direct between the two Devices (ba_stream_format): a
%% listener's endpoint for one attempt at a publisher's source, and the
%% publisher's answer; null means the listener stopped.
topic(<<"listen:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => listen,subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_listen/1};
topic(<<"stream:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => stream,subject => device,lifetime => infinity,delivery => addressed,retain => false,check => fun ba_stream_format:check_stream/1};
topic(<<"flow:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => flow,subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_flow/1};
topic(<<"observation:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => observation,subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_observation/1};
topic(<<"seek:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => seek,subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_seek/1};
topic(<<"feed:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<161 ->
    #{kind => feed,subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun ba_stream_format:check_feed/1};
%% Whether a Device's promise on Promise, at the revision named, was kept,
%% addressed to that Device. Bound to a revision, it never misleads later.
topic(<<"kept:",Promise/binary>>) ->
    #{subject := self,lifetime := infinity}=topic(Promise),
    #{kind => kept,subject => device,lifetime => infinity,check => fun kept/1};
%% Bounded session-wide requests and their signed, per-author answers.
topic(<<"collect_request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{kind => collect_request,subject => session,lifetime => ba_quiescence:max_ms(),now_only => true,route => true,check => fun ba_quiescence:valid_request/1};
%% A standing request for graph reports (ba_watch); each renewal is a new revision, so it picks the route again.
topic(<<"watch_graph:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{kind => watch_graph,subject => self,lifetime => ba_quiescence:max_ms(),news => true,route => true,check => fun ba_watch:valid/1};
topic(<<"collect_answer:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{kind => collect_answer,subject => device,lifetime => ba_quiescence:max_ms(),delivery => addressed,retain => false,now_only => true,check => fun ba_quiescence:valid_answer/1};
topic(<<"collect_answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),Block=binary_to_integer(N),
    true=Block>=0 andalso Block<32 andalso N=:=integer_to_binary(Block),
    #{kind => collect_answer,subject => device,lifetime => ba_quiescence:max_ms(),delivery => addressed,retain => false,now_only => true,check => fun ba_quiescence:valid_graph_block/1};
%% A read of one Device's private state (ba_reads), addressed to it.
topic(<<"request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    #{kind => request,subject => device,lifetime => 60000,delivery => addressed,now_only => true,check => fun ba_requests:valid/1};
%% One block of an answer to a read (ba_reads): never kept, so its lifetime
%% only bounds how late it may arrive.
topic(<<"answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),true=binary_to_integer(N)<32,
    #{kind => answer,subject => device,lifetime => 60000,delivery => addressed,retain => false,check => fun answer/1}.

ban(#{<<"banned">> := Banned}=V) when map_size(V)=:=1,is_boolean(Banned) -> ok.
neighbour_value(#{<<"join">> := Join,<<"decision">> := Decision}=V) when map_size(V)=:=2 ->
    true=ba_hex:valid(Join,32),
    _=decision(Decision),ok.

-spec decision(binary()) -> decision().
decision(<<"request">>) -> request;
decision(<<"accepted">>) -> accepted;
decision(<<"full">>) -> full.

answer(#{<<"data">> := Data,<<"more">> := More}=V) when map_size(V)=:=2,is_binary(Data),byte_size(Data)=<760,is_boolean(More) -> ok.
path(#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs,<<"to">> := To}=V) when map_size(V)=:=4 ->
    [true=is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256 || X <- [U,P]],
    true=To=:=null orelse (is_binary(To) andalso byte_size(To)>0 andalso byte_size(To)=<256),
    true=is_map(Cs) andalso map_size(Cs)=<8,
    maps:foreach(fun(N,C) -> true=byte_size(N)=<2 andalso is_binary(C) andalso byte_size(C)=<256 end,Cs),
    true=lists:sum([byte_size(C) || C <- maps:values(Cs)])=<?PATH_CANDIDATES,ok.

kept(#{<<"kept">> := Kept,<<"revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Kept),is_integer(Rev),Rev>0,Rev=<9007199254740991 -> ok.
rating(V) -> true=ba_rating:valid(V),ok.
delays(#{<<"listeners">> := N,<<"mean">> := Mean,<<"slowest">> := Slowest}=V) when map_size(V)=:=3,
    is_integer(N),N>0,N=<1000000,is_integer(Mean),Mean>=0,Mean=<3600000,is_integer(Slowest),Slowest>=0,Slowest=<3600000 -> ok.
playback(#{<<"playing">> := Playing,<<"failed">> := Failed,<<"started">> := Started}=V)
        when map_size(V)=:=3,is_boolean(Playing),is_boolean(Failed),is_boolean(Started),(not Started orelse Playing) -> ok.
publication(Source,#{<<"offer">> := Offer,<<"refresh_levels">> := Refresh}=V) when map_size(V)=:=2,is_boolean(Refresh) ->
    case Offer of
        null when not Refresh -> ok;
        #{<<"source">> := Source,<<"kind">> := <<"catalog.offer">>} -> ba_stream_format:validate(Offer)
    end.
privileges(#{<<"held">> := Held}=V) when map_size(V)=:=1 -> true=ba_privileges:valid(Held),ok.
privilege_answer(#{<<"held">> := Held}=V) when map_size(V)=:=1,is_boolean(Held) -> ok;
privilege_answer(#{<<"held">> := Held,<<"wish_revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Held),is_integer(Rev),Rev>0,Rev=<9007199254740991 -> ok.
session_name(#{<<"name">> := Name}=V) when map_size(V)=:=1,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<128 ->
    true=is_list(unicode:characters_to_list(Name)),ok.
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto}=V) when map_size(V)=:=2,is_boolean(Auto) ->
    ok=ba_response_time:valid(Ms);
response_setting(#{<<"response_ms">> := Ms,<<"automatic">> := Auto,<<"margin">> := Margin}=V) when map_size(V)=:=3,is_boolean(Auto) ->
    ok=ba_response_time:valid(Ms),
    ok=ba_response_time:valid_margin(Margin).
empty(V) when V=:=#{} -> ok.
response_wish(#{<<"selection">> := Choice}=V) when map_size(V)=:=1 -> ok=ba_response_time:valid_selection(Choice);
response_wish(#{<<"response_ms">> := Ms}=V) when map_size(V)=:=1 -> ok=ba_response_time:valid(Ms).
%% What a wish may name: a privilege, or a Session setting and its value.
wish(<<"session_name">>) -> fun session_name/1;
wish(<<"response_setting">>) -> fun response_wish/1;
wish(Wire) -> true=ba_privileges:valid([Wire]),fun empty/1.
wish_forwarding(<<"session_name">>) -> always;
wish_forwarding(<<"response_setting">>) -> always;
wish_forwarding(_) -> until_handled.
chat(#{<<"text">> := Text,<<"level">> := <<"trace">>,<<"trace">> := Trace}=V) when map_size(V)=:=3 ->
    ok=chat(#{<<"text">> => Text}),ok=ba_audio_trace:validate(Trace);
chat(#{<<"text">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)>0,byte_size(Text)=<?CHAT_MAX ->
    true=is_list(unicode:characters_to_list(Text)),ok.
response(#{<<"count">> := N,<<"sum_ns">> := Sum}=V) when map_size(V)=:=2,
    is_integer(N),N>0,N=<1000000,is_integer(Sum),Sum>=0,Sum=<9007199254740991 -> ok.

calibration(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals">> := Arrivals}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_list(Arrivals),length(Arrivals)=:=Good ->
    %% Slots count silent switch slots too, so a slot may exceed Total.
    true=lists:all(fun([Slot,Us,SNR]) -> is_integer(Slot) andalso Slot>=1 andalso Slot=<128 andalso
                       is_integer(Us) andalso abs(Us)<1200000 andalso is_integer(SNR) andalso SNR>=0 andalso SNR=<200;
                      (_) -> false end,Arrivals),ok;
calibration(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals_bin">> := Bin}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_binary(Bin),byte_size(Bin) rem 6=:=0,
             byte_size(Bin) div 6=<Good,byte_size(Bin)=<768 ->
    true=lists:all(fun({Slot,Us,SNR}) -> Slot>=1 andalso Slot=<128 andalso abs(Us)<1200000 andalso SNR=<200 end,
                  [{Slot,Us,SNR} || <<Slot:8,Us:32/signed,SNR:8>> <= Bin]),ok;
calibration(#{<<"failed">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)=<640 -> ok;
calibration(#{<<"members">> := Members}=V) when map_size(V)=:=1,is_list(Members),Members=/=[],length(Members)=<8 ->
    true=lists:all(fun(Id) -> ba_hex:valid(Id,64) end,Members),ok;
%% Bluetooth: a bit per output; absent from Devices before 2026-12-21.
calibration(#{<<"ready_ms">> := T,<<"outputs">> := N,<<"onboard">> := M,<<"switch">> := W,<<"reach_mm">> := R}=V)
        when map_size(V)=:=5 orelse map_size(V)=:=6,is_integer(T),T>0,is_integer(N),N>=0,N=<16,is_integer(M),M>=0,M<(1 bsl N),
             is_integer(W),W>=0,(W=:=0 orelse W<N),is_integer(R),R>=10,R=<1000 ->
    true=case maps:find(<<"bluetooth">>,V) of
        error -> map_size(V)=:=5;
        {ok,B} -> is_integer(B) andalso B>=0 andalso B<(1 bsl N)
    end,ok;
calibration(#{<<"start_ms">> := Start,<<"stack">> := Stack}=V)
        when map_size(V)=:=2,is_integer(Start),Start>0,is_list(Stack),Stack=/=[],length(Stack)=<8 ->
    true=lists:all(fun([Id,N,M,W,R|B]) -> ba_hex:valid(Id,64) andalso is_integer(N) andalso N>=1 andalso N=<16
                                         andalso is_integer(M) andalso M>=0 andalso M<(1 bsl N)
                                         andalso is_integer(W) andalso W>=0 andalso (W=:=0 orelse W<N)
                                         andalso is_integer(R) andalso R>=10 andalso R=<1000
                                         andalso case B of [] -> true; [X] -> is_integer(X) andalso X>=0 andalso X<(1 bsl N); _ -> false end;
                      (_) -> false end,Stack),
    %% A switching Device's silent slot counts too.
    true=lists:sum([N+min(W,1) || [_,N,_,W|_] <- Stack])=<128,ok.
